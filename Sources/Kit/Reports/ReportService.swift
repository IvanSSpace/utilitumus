import AppKit
import Combine
import Foundation

extension Notification.Name {
    static let openReportEditor = Notification.Name("Utilitumus.Report.OpenEditor")
    static let submitActiveReport = Notification.Name("Utilitumus.Report.SubmitActive")
}

/// Сервис локальных репортов Utilitumus (этапы 1–2):
/// - устойчивые черновики, исходящая очередь и история в SQLite;
/// - локальный идемпотентный имитатор API по контракту v1 (без сетевой отправки);
/// - явная отметка тестовой доставки на каждой записи.
@MainActor
final class ReportService: ObservableObject {
    static let shared: ReportService = {
        let base = ReportLocalStore.defaultBaseURL()
        do {
            return try ReportService(baseURL: base)
        } catch {
            return ReportService(store: .unavailable(at: base), mockAPI: .unavailable(at: base), storageError: error)
        }
    }()

    let store: ReportLocalStore
    let mockAPI: ReportMockAPI
    private let storageError: Error?
    private var pendingDraft: ReportDraft?
    private var pendingDraftSave: Task<Void, Never>?
    private var foregroundObservers: Set<AnyCancellable> = []

    @Published var isEditorPresented = false
    @Published var isHistoryPresented = false
    @Published var historyFilterTargetId: String? = nil
    @Published var activeDraft: ReportDraft?
    @Published var isSubmitting = false

    @Published private(set) var drafts: [ReportDraft] = []
    @Published private(set) var outbox: [ReportOutboxRecord] = []
    @Published private(set) var history: [ReportHistoryEntry] = []
    @Published private(set) var lastSyncAt: String?
    @Published var lastError: String?
    @Published var lastNotice: String?

    /// Кэш декодированных изображений черновика, чтобы SwiftUI не перечитывал PNG с диска на каждый кадр.
    private let imageCache = NSCache<NSString, NSImage>()

    /// Резолвер установленной версии утилиты при смене получателя.
    var utilityVersionProvider: (String) -> String? = { _ in nil }

    convenience init(baseURL: URL) throws {
        try self.init(store: ReportLocalStore(baseURL: baseURL), mockAPI: ReportMockAPI(baseURL: baseURL))
    }

    private init(store: ReportLocalStore, mockAPI: ReportMockAPI, storageError: Error? = nil) {
        self.store = store
        self.mockAPI = mockAPI
        self.storageError = storageError
        lastError = storageError?.localizedDescription
        imageCache.countLimit = 24
        reloadAll()
    }

    private func requireStorage() throws {
        if let storageError { throw storageError }
    }

    var pendingOutboxCount: Int {
        let hidden = Set(history.filter(\.deleted).map(\.reportId))
        return outbox.filter { !hidden.contains($0.reportId) && ($0.state == .pending || $0.state == .delivering) }.count
    }

    var visibleHistory: [ReportHistoryEntry] {
        history.filter { !$0.deleted }
    }

    var totalHistoryCount: Int { visibleHistory.count }

    /// Подключается один раз на процесс, даже если у приложения несколько окон.
    func observeApplicationLifecycle(center: NotificationCenter = .default) {
        guard foregroundObservers.isEmpty else { return }
        center.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.retryPendingOutbox() } }
            .store(in: &foregroundObservers)
        center.publisher(for: NSApplication.willTerminateNotification)
            .sink { [weak self] _ in MainActor.assumeIsolated { _ = self?.flushPendingDraft() } }
            .store(in: &foregroundObservers)
    }

    func activeCount(for targetId: String) -> Int {
        history.filter {
            $0.targetId == targetId && !$0.deleted &&
            ($0.localState == .pending || $0.localState == .delivering ||
             $0.localState == .delivered && !["published", "stopped", "failed"].contains($0.status))
        }.count
    }

    func reloadAll() {
        drafts = (try? store.listDrafts()) ?? []
        outbox = (try? store.listOutbox()) ?? []
        history = (try? store.listHistory()) ?? []
        lastSyncAt = try? store.syncState(key: "lastSyncAt")
    }

    // MARK: - Создание и редактирование черновиков

    /// Открывает новый черновик из зафиксированного контекста и снимка окна (до показа редактора).
    @discardableResult
    func openNewDraft(context: ReportRouteContext, captured: ReportCapturedImage?, parentReportId: String? = nil) -> ReportDraft {
        if isEditorPresented, let activeDraft, !flushPendingDraft() { return activeDraft }
        let now = ReportCrypto.rfc3339UTC()
        let reportId = ReportCrypto.newReportID()
        let draftId = ReportCrypto.newReportID()
        let target = ReportRegistry.target(id: context.targetId) ?? ReportRegistry.target(id: "app.launcher")!

        var screenshots: [ReportScreenshot] = []
        lastError = nil
        if let captured {
            let shotId = "original"
            let fileName = "\(reportId)_\(shotId).png"
            do {
                try requireStorage()
                _ = try ReportValidator.validateAttachment(data: captured.pngData, proposedName: "capture.png", capabilities: mockAPI.capabilities)
                _ = try store.writeFileAtomically(data: captured.pngData, fileName: fileName)
                screenshots.append(ReportScreenshot(
                    id: shotId,
                    fileName: fileName,
                    widthPx: captured.widthPx,
                    heightPx: captured.heightPx,
                    widthPt: captured.widthPt,
                    heightPt: captured.heightPt,
                    backingScale: captured.backingScale,
                    uiScale: captured.uiScale,
                    isPrimary: true,
                    displayName: "Снимок 1"
                ))
            } catch {
                lastError = "Не удалось сохранить снимок: \(error.localizedDescription)"
            }
        }

        let draft = ReportDraft(
            draftId: draftId,
            reportId: reportId,
            targetId: target.targetId,
            sourceTargetId: target.targetId,
            utilityId: target.utilityId,
            utilityVersion: target.utilityId != nil ? (context.utilityVersion ?? utilityVersionProvider(target.utilityId!)) : nil,
            launcherVersion: context.launcherVersion,
            surface: context.surface,
            route: context.route,
            parentReportId: parentReportId,
            title: "",
            description: "",
            priority: .normal,
            includeDiagnostics: true,
            screenshots: screenshots,
            extraFiles: [],
            annotations: [],
            redactions: [],
            nextAnnotationNumber: 1,
            createdAt: now,
            updatedAt: now
        )

        do {
            try requireStorage()
            try store.saveDraft(draft)
        } catch {
            lastError = "Не удалось сохранить черновик: \(error.localizedDescription)"
        }
        activeDraft = draft
        isEditorPresented = true
        reloadAll()
        return draft
    }

    func openExistingDraft(_ draft: ReportDraft) {
        if isEditorPresented {
            guard activeDraft?.draftId != draft.draftId, flushPendingDraft() else { return }
        }
        activeDraft = draft
        isEditorPresented = true
    }

    /// Создаёт черновик доработки (`parentReportId`), связанный с прежним репортом.
    @discardableResult
    func openFollowUpDraft(from entry: ReportHistoryEntry, launcherVersion: String? = nil, captured: ReportCapturedImage? = nil) -> ReportDraft {
        let target = ReportRegistry.target(id: entry.targetId) ?? ReportRegistry.target(id: "app.launcher")!
        let ctx = ReportRouteContext(
            targetId: target.targetId,
            route: entry.route.isEmpty ? target.targetId : entry.route,
            surface: entry.surface,
            launcherVersion: launcherVersion ?? ReportRegistry.installedLauncherVersionOnDisk(),
            utilityVersion: target.utilityId.flatMap { utilityVersionProvider($0) }
        )
        return openNewDraft(context: ctx, captured: captured, parentReportId: entry.reportId)
    }

    /// Открывает историю репортов (всех или с фильтром по конкретному направлению).
    func openHistory(targetId: String? = nil) {
        historyFilterTargetId = targetId
        isHistoryPresented = true
        reloadAll()
    }

    /// Забирает отложенный снимок, переданный из лёгкого помощника `Utilitumus Links` (окно выбора браузера).
    /// Захват файла атомарен через `rename`, чтобы при нескольких процессах его обработал ровно один.
    @discardableResult
    func consumePendingHandoff(launcherVersion: String? = nil) -> ReportDraft? {
        guard storageError == nil else { return nil }
        let handoffDir = ReportHandoffPayload.directory(base: store.baseURL)
        let fm = FileManager.default
        guard (try? ReportHandoffPayload.validateDirectory(handoffDir)) != nil,
              let entries = try? fm.contentsOfDirectory(at: handoffDir, includingPropertiesForKeys: nil) else { return nil }
        let jsons = entries.filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        for jsonURL in jsons {
            let claimedURL = jsonURL.deletingPathExtension().appendingPathExtension("claiming")
            do {
                try fm.moveItem(at: jsonURL, to: claimedURL)
            } catch {
                continue
            }
            defer { try? fm.removeItem(at: claimedURL) }
            guard let data = try? ReportHandoffPayload.readPrivateFile(claimedURL, limit: 16 * 1024),
                  let payload = try? JSONDecoder().decode(ReportHandoffPayload.self, from: data) else {
                continue
            }
            var captured: ReportCapturedImage?
            let safePngName = payload.pngFileName
            if safePngName == jsonURL.deletingPathExtension().lastPathComponent + ".png" {
                let pngURL = handoffDir.appendingPathComponent(safePngName)
                if let pngData = try? ReportHandoffPayload.readPrivateFile(pngURL, limit: mockAPI.capabilities.maxFileBytes) {
                    captured = ReportCapturedImage(
                        pngData: pngData,
                        widthPx: payload.widthPx,
                        heightPx: payload.heightPx,
                        widthPt: payload.widthPt,
                        heightPt: payload.heightPt,
                        backingScale: max(payload.backingScale, 1.0),
                        uiScale: 1.0
                    )
                }
                try? fm.removeItem(at: pngURL)
            }
            let target = ReportRegistry.target(id: payload.targetId) ?? ReportRegistry.target(module: .browser)
            let context = ReportRouteContext(
                targetId: target.targetId,
                route: payload.route.isEmpty ? "browser/picker" : payload.route,
                surface: payload.surface,
                launcherVersion: launcherVersion ?? ReportRegistry.installedLauncherVersionOnDisk(),
                utilityVersion: target.utilityId.flatMap { utilityVersionProvider($0) }
            )
            return openNewDraft(context: context, captured: captured)
        }
        return nil
    }

    /// Держит набранный текст в памяти сразу, сбрасывает в SQLite после короткой паузы.
    func scheduleDraftSave(_ draft: ReportDraft) {
        pendingDraft = draft
        pendingDraftSave?.cancel()
        pendingDraftSave = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            _ = self?.flushPendingDraft()
        }
    }

    @discardableResult
    func flushPendingDraft() -> Bool {
        pendingDraftSave?.cancel()
        pendingDraftSave = nil
        guard let pendingDraft else { return true }
        return updateDraft(pendingDraft)
    }

    @discardableResult
    func updateDraft(_ draft: ReportDraft) -> Bool {
        pendingDraftSave?.cancel()
        pendingDraftSave = nil
        var copy = draft
        copy.updatedAt = ReportCrypto.rfc3339UTC()
        pendingDraft = copy
        activeDraft = copy
        do {
            try requireStorage()
            try store.saveDraft(copy)
            pendingDraft = nil
            if let index = drafts.firstIndex(where: { $0.draftId == copy.draftId }) {
                drafts[index] = copy
            }
            lastError = nil
            return true
        } catch {
            lastError = "Ошибка сохранения черновика: \(error.localizedDescription)"
            return false
        }
    }

    /// Ручная смена получателя: сохраняет исходный `sourceTargetId`, снимок и `route`,
    /// но обновляет `targetId`, `utilityId` и `utilityVersion` под выбранного получателя.
    func reassignDestination(draft: inout ReportDraft, to target: ReportTarget) {
        draft.targetId = target.targetId
        draft.utilityId = target.utilityId
        if let uid = target.utilityId {
            draft.utilityVersion = utilityVersionProvider(uid)
        } else {
            draft.utilityVersion = nil
        }
        updateDraft(draft)
    }

    /// Действие «Сообщить о редакторе» без рекурсивного открытия второго редактора.
    func switchToReportAboutEditor(draft: inout ReportDraft) {
        if let target = ReportRegistry.target(id: "app.reports") {
            reassignDestination(draft: &draft, to: target)
            lastNotice = "Направление переключено на «Репорты» (без повторного открытия редактора)"
        }
    }

    /// Добавляет дополнительный снимок (захват окна или импорт PNG/JPEG) в текущий черновик.
    @discardableResult
    func addScreenshot(
        to draft: inout ReportDraft,
        imageData: Data,
        displayName: String? = nil,
        backingScale: Double = 2.0
    ) throws -> ReportScreenshot {
        try requireStorage()
        guard imageData.count <= mockAPI.capabilities.maxFileBytes,
              let size = ReportRenderer.imagePixelSize(from: imageData),
              size.width <= mockAPI.capabilities.maxPixels / size.height else {
            throw ReportAPIError.localValidation("Не удалось прочитать размеры изображения")
        }
        let isPrimary = draft.screenshots.isEmpty
        let shotId = isPrimary ? "original" : "shot-\(UUID().uuidString.prefix(8).lowercased())"
        let fileName = "\(draft.reportId)_\(UUID().uuidString.lowercased()).png"

        let pngData: Data
        if ReportValidator.sniffMime(data: imageData, fileExtension: "png") == "image/png" {
            pngData = imageData
        } else if let cg = ReportRenderer.cgImage(from: imageData),
                  let converted = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) {
            pngData = converted
        } else {
            throw ReportAPIError.localValidation("Неподдерживаемый формат изображения")
        }

        _ = try ReportValidator.validateAttachment(data: pngData, proposedName: "capture.png", capabilities: mockAPI.capabilities)
        _ = try store.writeFileAtomically(data: pngData, fileName: fileName)
        let shot = ReportScreenshot(
            id: shotId,
            fileName: fileName,
            widthPx: size.width,
            heightPx: size.height,
            widthPt: Double(size.width) / backingScale,
            heightPt: Double(size.height) / backingScale,
            backingScale: backingScale,
            uiScale: 1.0,
            isPrimary: isPrimary,
            displayName: displayName ?? "Снимок \(draft.screenshots.count + 1)"
        )
        draft.screenshots.append(shot)
        updateDraft(draft)
        return shot
    }

    /// Добавляет произвольное вложение (изображение или файл) с проверкой имени, MIME и лимитов.
    @discardableResult
    func addAttachmentFile(to draft: inout ReportDraft, data: Data, proposedName: String) throws -> ReportExtraFile {
        try requireStorage()
        let validated = try ReportValidator.validateAttachment(data: data, proposedName: proposedName, capabilities: mockAPI.capabilities)
        let attId = "file-\(UUID().uuidString.prefix(8).lowercased())"
        let fileName = "\(draft.reportId)_\(attId)"
        let written = try store.writeFileAtomically(data: data, fileName: fileName)
        let dims = (validated.kind == .image) ? ReportRenderer.imagePixelSize(from: data) : nil

        let extra = ReportExtraFile(
            id: attId,
            fileName: written.fileName,
            kind: validated.kind,
            mime: validated.mime,
            bytes: written.bytes,
            sha256: written.sha256,
            widthPx: dims?.width,
            heightPx: dims?.height,
            displayName: validated.safeName
        )
        draft.extraFiles.append(extra)
        updateDraft(draft)
        return extra
    }

    func loadScreenshotData(_ shot: ReportScreenshot) -> Data? {
        try? store.readFile(fileName: shot.fileName)
    }

    func screenshotImage(for shot: ReportScreenshot) -> NSImage? {
        let key = shot.fileName as NSString
        if let cached = imageCache.object(forKey: key) {
            return cached
        }
        guard let data = loadScreenshotData(shot), let image = NSImage(data: data) else { return nil }
        imageCache.setObject(image, forKey: key)
        return image
    }

    func deleteDraft(_ draft: ReportDraft) {
        try? store.deleteDraft(draftId: draft.draftId)
        if activeDraft?.draftId == draft.draftId {
            pendingDraftSave?.cancel()
            pendingDraftSave = nil
            pendingDraft = nil
            activeDraft = nil
        }
        reloadAll()
    }

    // MARK: - Локальный экспорт размеченного PNG

    func exportAnnotatedPNG(for draft: ReportDraft, screenshotId: String) throws -> Data {
        guard let shot = draft.screenshots.first(where: { $0.id == screenshotId }),
              let raw = try? store.readFile(fileName: shot.fileName) else {
            throw ReportAPIError.localValidation("Снимок не найден для экспорта")
        }
        let anns = draft.annotations.filter { $0.attachmentId == shot.id }
        let masks = draft.redactions.filter { $0.attachmentId == shot.id }
        return try ReportRenderer.renderAnnotatedPNG(imageData: raw, annotations: anns, redactions: masks)
    }

    // MARK: - Сборка неизменяемого пакета и отправка в локальный имитатор

    /// Собирает неизменяемый пакет, фиксирует исходящую запись в SQLite и передаёт в локальный имитатор API.
    /// При нехватке места (disk full) транзакция откатывается и статус «Отправлено» не выставляется.
    @discardableResult
    func submitDraft(_ draft: ReportDraft) throws -> ReportHistoryEntry {
        try requireStorage()
        guard !isSubmitting else {
            throw ReportAPIError.localValidation("Отправка уже выполняется")
        }
        if let previous = try store.loadOutbox(reportId: draft.reportId) {
            guard let entry = try store.loadHistory(reportId: previous.reportId) else {
                throw ReportAPIError.localValidation("Локальная запись доставки недоступна")
            }
            return entry
        }
        guard updateDraft(draft) else {
            throw ReportAPIError.localValidation(lastError ?? "Не удалось сохранить черновик")
        }
        guard !draft.description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
              !draft.annotations.isEmpty || !draft.screenshots.isEmpty || !draft.extraFiles.isEmpty else {
            throw ReportAPIError.localValidation("Добавь описание, снимок или вложение")
        }
        isSubmitting = true
        defer { isSubmitting = false }

        let packagePrefix = "\(draft.reportId)_pkg_\(ReportCrypto.newReportID())"
        var attachmentsMeta: [ReportAttachmentMeta] = []
        var outboxAttachments: [ReportOutboxAttachment] = []
        var binaryMap: [String: Data] = [:]
        var primaryCapture: ReportCaptureMeta?
        let capabilities = mockAPI.capabilities
        let fileCount = draft.screenshots.count + draft.extraFiles.count + draft.screenshots.enumerated().filter { index, shot in
            index == 0 || draft.annotations.contains { $0.attachmentId == shot.id }
        }.count
        guard fileCount <= capabilities.maxFiles else {
            throw ReportAPIError.localValidation("В пакет помещается до 8 файлов вместе с размеченными копиями")
        }

        for (idx, shot) in draft.screenshots.enumerated() {
            let rawData = try store.readFile(fileName: shot.fileName)
            let shotRedactions = draft.redactions.filter { $0.attachmentId == shot.id }
            let shotAnnotations = draft.annotations.filter { $0.attachmentId == shot.id }

            // При наличии скрытия личных областей оригиналом передачи становится очищенный PNG;
            // сырой исходник остаётся только локально.
            let cleanData: Data
            if shotRedactions.isEmpty {
                cleanData = rawData
            } else {
                cleanData = try ReportRenderer.renderRedactedPNG(imageData: rawData, redactions: shotRedactions)
            }

            let outOrigName = "\(packagePrefix)_\(shot.id).png"
            let originalHash = ReportCrypto.sha256Hex(cleanData)
            let kind: ReportAttachmentKind = (idx == 0) ? .original : .image

            attachmentsMeta.append(ReportAttachmentMeta(
                id: shot.id,
                kind: kind,
                mime: "image/png",
                bytes: cleanData.count,
                sha256: originalHash,
                widthPx: shot.widthPx,
                heightPx: shot.heightPx,
                sourceAttachmentId: nil,
                displayName: idx == 0 ? nil : shot.displayName
            ))
            outboxAttachments.append(ReportOutboxAttachment(
                id: shot.id,
                fileName: outOrigName,
                mime: "image/png",
                bytes: cleanData.count,
                sha256: originalHash
            ))
            binaryMap[shot.id] = cleanData

            if idx == 0 {
                primaryCapture = ReportCaptureMeta(
                    widthPx: shot.widthPx,
                    heightPx: shot.heightPx,
                    widthPt: shot.widthPt,
                    heightPt: shot.heightPt,
                    backingScale: shot.backingScale,
                    uiScale: shot.uiScale,
                    redacted: !shotRedactions.isEmpty
                )
            }

            // Размеченная копия в исходном разрешении (для первого снимка id = "marked", для доп. — "marked-<shotId>")
            if !shotAnnotations.isEmpty || idx == 0 {
                let annotatedData = try ReportRenderer.renderAnnotatedPNG(
                    imageData: cleanData,
                    annotations: shotAnnotations,
                    redactions: []
                )
                let markedId = (idx == 0) ? "marked" : "marked-\(shot.id)"
                let outMarkedName = "\(packagePrefix)_\(markedId).png"
                let annotatedHash = ReportCrypto.sha256Hex(annotatedData)

                attachmentsMeta.append(ReportAttachmentMeta(
                    id: markedId,
                    kind: .annotated,
                    mime: "image/png",
                    bytes: annotatedData.count,
                    sha256: annotatedHash,
                    widthPx: shot.widthPx,
                    heightPx: shot.heightPx,
                    sourceAttachmentId: shot.id,
                    displayName: nil
                ))
                outboxAttachments.append(ReportOutboxAttachment(
                    id: markedId,
                    fileName: outMarkedName,
                    mime: "image/png",
                    bytes: annotatedData.count,
                    sha256: annotatedHash
                ))
                binaryMap[markedId] = annotatedData
            }
        }

        // Дополнительные вложения (image / file)
        for extra in draft.extraFiles {
            let raw = try store.readFile(fileName: extra.fileName)
            let outName = "\(packagePrefix)_\(extra.id)"
            guard raw.count == extra.bytes, ReportCrypto.sha256Hex(raw) == extra.sha256 else {
                throw ReportStoreError.integrityCheckFailed(extra.displayName)
            }
            attachmentsMeta.append(ReportAttachmentMeta(
                id: extra.id,
                kind: extra.kind,
                mime: extra.mime,
                bytes: extra.bytes,
                sha256: extra.sha256,
                widthPx: extra.widthPx,
                heightPx: extra.heightPx,
                sourceAttachmentId: nil,
                displayName: extra.displayName
            ))
            outboxAttachments.append(ReportOutboxAttachment(
                id: extra.id,
                fileName: outName,
                mime: extra.mime,
                bytes: extra.bytes,
                sha256: extra.sha256
            ))
            binaryMap[extra.id] = raw
        }

        let resolvedTitle = Self.deriveTitle(from: draft)
        let now = ReportCrypto.rfc3339UTC()

        var manifest = ReportManifest(
            schemaVersion: ReportManifest.currentSchemaVersion,
            reportId: draft.reportId,
            project: ReportManifest.projectID,
            targetId: draft.targetId,
            sourceTargetId: draft.sourceTargetId,
            utilityId: draft.utilityId,
            utilityVersion: draft.utilityVersion,
            launcherVersion: draft.launcherVersion,
            surface: draft.surface,
            route: draft.route,
            createdAt: draft.createdAt,
            parentReportId: draft.parentReportId,
            title: resolvedTitle,
            description: draft.description,
            priority: draft.priority,
            capture: primaryCapture,
            attachments: attachmentsMeta,
            annotations: draft.annotations,
            diagnostics: draft.includeDiagnostics ? ReportDiagnostics.current() : nil
        )

        // Валидируем ссылки и пакет до постановки в исходящую очередь
        try ReportValidator.validateManifest(manifest, attachmentsData: binaryMap, capabilities: mockAPI.capabilities)

        try manifest.signIfOwner()
        let manifestBytes = try manifest.canonicalJSONData()
        try ReportValidator.validateManifestSize(manifestBytes, capabilities: mockAPI.capabilities)
        let manifestSha = ReportCrypto.sha256Hex(manifestBytes)

        let outboxRecord = ReportOutboxRecord(
            reportId: draft.reportId,
            draftId: draft.draftId,
            manifestSha256: manifestSha,
            manifestBytes: manifestBytes,
            attachments: outboxAttachments,
            state: .pending,
            attempts: 0,
            lastError: nil,
            createdAt: now,
            updatedAt: now,
            isMockDelivery: true
        )

        let initialHistory = ReportHistoryEntry(
            reportId: draft.reportId,
            project: ReportManifest.projectID,
            targetId: draft.targetId,
            sourceTargetId: draft.sourceTargetId,
            title: resolvedTitle,
            route: draft.route,
            surface: draft.surface,
            acceptedAt: nil,
            manifestSha256: manifestSha,
            revision: 0,
            status: "pending",
            stage: nil,
            updatedAt: now,
            priority: draft.priority,
            position: nil,
            taskBotId: nil,
            sessionId: nil,
            hubJobIds: [],
            result: nil,
            releases: [],
            blocker: nil,
            allowedActions: [],
            detailsPath: nil,
            deleted: false,
            isMockDelivery: true,
            localState: .pending
        )

        // Имена пакета уникальны для этой попытки, поэтому откат не трогает другое сохранение.
        var writtenFiles: [String] = []
        do {
            for attachment in outboxAttachments {
                guard let bytes = binaryMap[attachment.id] else {
                    throw ReportStoreError.integrityCheckFailed(attachment.id)
                }
                let written = try store.writeFileAtomically(data: bytes, fileName: attachment.fileName)
                writtenFiles.append(written.fileName)
            }
            try store.enqueueOutbox(record: outboxRecord, initialHistory: initialHistory, removeDraftId: draft.draftId)
        } catch {
            for name in writtenFiles { try? FileManager.default.removeItem(at: store.fileURL(fileName: name)) }
            throw error
        }
        activeDraft = nil
        isEditorPresented = false
        reloadAll()

        // Сразу пробуем доставить в локальный имитатор API (при офлайне или потере ответа останется pending)
        let delivered = deliverOutbox(reportId: draft.reportId)
        return delivered ?? initialHistory
    }

    // MARK: - Доставка и повтор (идемпотентно, с восстановлением после потери ответа)

    @discardableResult
    func deliverOutbox(reportId: String) -> ReportHistoryEntry? {
        guard let record = try? store.loadOutbox(reportId: reportId) else { return nil }
        guard (try? store.loadHistory(reportId: reportId))?.deleted != true,
              record.state == .pending || record.state == .delivering else {
            return try? store.loadHistory(reportId: reportId)
        }

        let attempt = record.attempts + 1
        do {
            try store.updateOutboxState(reportId: reportId, state: .delivering, attempts: attempt, lastError: nil)
        } catch {
            lastError = error.localizedDescription
            return try? store.loadHistory(reportId: reportId)
        }

        // Читаем сохранённые неизменяемые байты вложений
        var binaryMap: [String: Data] = [:]
        for att in record.attachments {
            guard let data = try? store.readFile(fileName: att.fileName),
                  data.count == att.bytes, ReportCrypto.sha256Hex(data) == att.sha256 else {
                try? store.updateOutboxState(
                    reportId: reportId,
                    state: .failed,
                    attempts: attempt,
                    lastError: "Отсутствует или повреждён локальный файл вложения \(att.id)"
                )
                reloadAll()
                return try? store.loadHistory(reportId: reportId)
            }
            binaryMap[att.id] = data
        }

        do {
            let outcome = try mockAPI.putReport(
                reportId: record.reportId,
                idempotencyKey: record.reportId,
                manifestBytes: record.manifestBytes,
                attachments: binaryMap
            )
            let projection: ReportProjection
            switch outcome {
            case .created(let receipt):
                guard receipt.reportId == record.reportId, receipt.manifestSha256 == record.manifestSha256 else {
                    return markConflict(record, attempts: attempt, message: "Квитанция 201 не совпала с пакетом")
                }
                projection = try mockAPI.getReport(reportId: record.reportId)
            case .duplicate(let existing):
                projection = existing
            }
            guard projection.reportId == record.reportId, projection.manifestSha256 == record.manifestSha256 else {
                return markConflict(record, attempts: attempt, message: "Проекция репорта не совпала с пакетом")
            }
            return try confirmDelivered(projection)
        } catch let apiError as ReportAPIError {
            switch apiError {
            case .responseLost:
                try? store.updateOutboxState(
                    reportId: reportId,
                    state: .pending,
                    attempts: attempt,
                    lastError: "Ответ потерян — сохранён на Mac, ждёт повторной сверки"
                )
            case .offline(let msg):
                try? store.updateOutboxState(
                    reportId: reportId,
                    state: .pending,
                    attempts: attempt,
                    lastError: msg
                )
            case .http(let status, let body):
                if status == 409 && body.code == "id_conflict" {
                    try? store.updateOutboxState(reportId: reportId, state: .conflict, attempts: attempt, lastError: body.message)
                } else if status == 429 || status >= 500 {
                    try? store.updateOutboxState(reportId: reportId, state: .pending, attempts: attempt, lastError: body.message)
                } else {
                    try? store.updateOutboxState(reportId: reportId, state: .failed, attempts: attempt, lastError: body.message)
                }
            case .localValidation(let msg):
                try? store.updateOutboxState(reportId: reportId, state: .failed, attempts: attempt, lastError: msg)
            }
            reloadAll()
            return try? store.loadHistory(reportId: reportId)
        } catch {
            try? store.updateOutboxState(reportId: reportId, state: .pending, attempts: attempt, lastError: error.localizedDescription)
            reloadAll()
            return try? store.loadHistory(reportId: reportId)
        }
    }

    private func markConflict(_ record: ReportOutboxRecord, attempts: Int, message: String) -> ReportHistoryEntry? {
        try? store.updateOutboxState(reportId: record.reportId, state: .conflict, attempts: attempts, lastError: message)
        reloadAll()
        return try? store.loadHistory(reportId: record.reportId)
    }

    /// Повторяет все ожидающие исходящие записи (при старте приложения или кнопкой в истории).
    func acceptFromIntake(_ item: ReportHistoryEntry) {
        do {
            _ = try mockAPI.postAction(reportId: item.reportId, idempotencyKey: ReportCrypto.newReportID(),
                                       request: ReportActionRequest(action: "accept_intake", expectedRevision: item.revision))
            syncChanges()
        } catch {
            lastError = error.localizedDescription
        }
    }

    func retryPendingOutbox() {
        syncChanges()
        let hidden = Set(history.filter(\.deleted).map(\.reportId))
        let pending = (try? store.listOutbox(states: [.pending, .delivering])) ?? []
        for item in pending where !hidden.contains(item.reportId) {
            _ = deliverOutbox(reportId: item.reportId)
        }
        if !pending.isEmpty { syncChanges() }
    }

    /// Один курсор ведёт через страницы снимка и последующие изменения.
    func syncChanges(pageSize: Int = 50) {
        do {
            let cursor = try store.syncState(key: "cursor")
            do {
                try consumeChanges(after: cursor, pageSize: pageSize)
            } catch let error as ReportAPIError where error.statusCode == 410 && cursor != nil {
                try consumeChanges(after: nil, pageSize: pageSize)
            }
        } catch {
            // Локальная история и последний сохранённый курсор остаются доступны.
        }
        reloadAll()
    }

    private func consumeChanges(after start: String?, pageSize: Int) throws {
        var cursor = start
        while true {
            let page = try mockAPI.listChanges(after: cursor, limit: pageSize)
            guard !page.hasMore || page.nextCursor != cursor else {
                throw ReportAPIError.localValidation("Курсор истории не продвинулся")
            }
            try store.applyChangesPage(page)
            guard page.hasMore else { return }
            cursor = page.nextCursor
        }
    }

    private func confirmDelivered(_ projection: ReportProjection) throws -> ReportHistoryEntry? {
        try store.confirmDelivery(projection)
        lastNotice = "Принято локальным имитатором"
        reloadAll()
        return try store.loadHistory(reportId: projection.reportId)
    }

    private static func deriveTitle(from draft: ReportDraft) -> String {
        let manual = draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !manual.isEmpty { return manual }
        let descLine = draft.description
            .split(whereSeparator: \.isNewline)
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .first(where: { !$0.isEmpty })
        if let descLine { return String(descLine.prefix(80)) }
        if let firstComment = draft.annotations.first(where: { !$0.comment.trimmingCharacters(in: .whitespaces).isEmpty })?.comment {
            return String(firstComment.trimmingCharacters(in: .whitespaces).prefix(80))
        }
        let targetTitle = ReportRegistry.target(id: draft.targetId)?.title ?? draft.targetId
        return "Репорт: \(targetTitle)"
    }
}
