import AppKit
import Foundation
import SwiftUI

// Изолированный прогон проверок этапов 1–2 HUB_INTEGRATION.md:
// - реестр, приоритет маршрутов, Микшер/Магазин/отдельное окно;
// - координаты 1× и 2×, зум/панорамирование, undo/redo, экспорт PNG и необратимое скрытие;
// - автомат локальных клавиш ⌃↩ и ⌘↩;
// - два репорта Микшера, перезапуск, заполнение диска, потеря ответа PUT + повтор после очистки файлов, конфликт 409 и идемпотентность actions.

private var failures = 0

private func check(_ condition: Bool, _ message: String, file: String = #fileID, line: Int = #line) {
    if condition {
        print("  ok: \(message)")
    } else {
        failures += 1
        fputs("  ПРОВАЛ (\(file):\(line)): \(message)\n", stderr)
    }
}

private func checkApprox(_ a: Double, _ b: Double, eps: Double = 1e-6, _ message: String, file: String = #fileID, line: Int = #line) {
    check(abs(a - b) <= eps, "\(message) (\(a) ≈ \(b))", file: file, line: line)
}

private func expectAPIError(_ status: Int, _ code: String, _ body: () throws -> Void) {
    do {
        try body()
        check(false, "Ожидалась ошибка \(status) \(code)")
    } catch let error as ReportAPIError {
        check(error.statusCode == status && error.code == code, "Имитатор вернул \(status) \(code)")
    } catch {
        check(false, "Неожиданная ошибка проверки пакета: \(error)")
    }
}

@MainActor
private func checkEditorWindow(in root: URL, preview: String) throws {
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    let window = NSWindow(contentRect: NSRect(x: -10000, y: 0, width: 1080, height: 680),
                          styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.alphaValue = 0
    window.orderBack(nil)
    defer { window.close() }
    var opens = 0
    var submits = 0
    let monitor = ReportHotkeyMonitor(
        // NSEvent без доставки WindowServer не разрешает windowNumber в NSWindow.
        isEditorOpen: { opens > 0 }, isSubmitting: { false }, acceptsWindow: { $0 == nil || $0 === window },
        onOpenEditor: { opens += 1 }, onSubmitReport: { submits += 1 }
    )
    func event(_ flags: NSEvent.ModifierFlags, _ code: UInt16, repeatKey: Bool = false) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                         windowNumber: window.windowNumber, context: nil, characters: "\r",
                         charactersIgnoringModifiers: "\r", isARepeat: repeatKey, keyCode: code)!
    }
    _ = monitor.handleKeyDown(event(.command, 36))
    _ = monitor.handleKeyDown(event(.command, 36, repeatKey: true))
    check(opens == 1 && submits == 0, "Удержание Cmd+Return не отправляет репорт")
    _ = monitor.handleKeyDown(event(.command, 36))
    check(submits == 1, "Новое Cmd+Return работает при потерянном keyUp")
    let service = try ReportService(baseURL: root.appendingPathComponent("window"))
    let context = ReportRegistry.resolveStandaloneContext(module: .mixer, utilityVersion: "0", installedLauncherVersion: nil)
    let synthetic = ReportCapture.makeSyntheticPNG(widthPx: 960, heightPx: 540, backingScale: 1)
    let source = NSHostingView(rootView: ZStack {
        Color(red: 0.13, green: 0.14, blue: 0.19)
        VStack(alignment: .leading, spacing: 24) {
            Text("Микшер").font(.title2.bold())
            ForEach(["Системный звук", "Проигрыватель", "Браузер"], id: \.self) { title in
                HStack {
                    Text(title).frame(width: 160, alignment: .leading)
                    Capsule().fill(Color.blue.opacity(0.7)).frame(width: 320, height: 8)
                    Text("70%").monospacedDigit()
                }
            }
        }.foregroundStyle(.white)
    })
    window.contentView = source
    window.orderBack(nil)
    window.displayIfNeeded()
    let captured = ReportCapture.captureWindow(window)
    check(captured?.pngData.isEmpty == false && captured?.widthPt == 1080, "AppKit снимает тестовое окно до показа редактора")
    var draft = service.openNewDraft(context: context, captured: captured ?? synthetic)
    _ = try service.addScreenshot(to: &draft, imageData: synthetic.pngData, backingScale: 1)
    draft.description = "Проверить цвета и толщину линий по пометкам."
    draft.annotations = [
        ReportAnnotation(id: "sample-1", number: 1, type: .point, attachmentId: draft.screenshots[0].id,
                         points: [[0.40, 0.49]], comment: "Сделать линию зелёной"),
        ReportAnnotation(id: "sample-2", number: 2, type: .point, attachmentId: draft.screenshots[0].id,
                         points: [[0.67, 0.56]], comment: "Увеличить толщину линии")
    ]
    service.updateDraft(draft)
    window.contentView = NSHostingView(rootView: ReportEditorView(service: service, draft: draft, onClose: {}).dsThemed())
    window.displayIfNeeded()
    RunLoop.main.run(until: Date().addingTimeInterval(0.15))
    guard let rendered = ReportCapture.captureWindow(window) else {
        check(false, "Рендер редактора на двух снимках")
        return
    }
    try rendered.pngData.write(to: URL(fileURLWithPath: preview))
    check(true, "AppKit отрисовал редактор на двух синтетических снимках с двумя пометками")
    func textViews(in view: NSView) -> [NSTextView] {
        (view as? NSTextView).map { [$0] } ?? view.subviews.flatMap(textViews)
    }
    let fields = textViews(in: window.contentView!)
    for value in [draft.description, draft.annotations[0].comment] {
        guard let text = fields.first(where: { $0.string == value }) else {
            check(false, "Найден NSTextView многострочного поля")
            continue
        }
        window.makeFirstResponder(text)
        text.setSelectedRange(NSRange(location: (text.string as NSString).length, length: 0))
        let enter = event([], 36)
        if let passed = monitor.handleKeyDown(enter) { text.keyDown(with: passed) }
        check(text.string == value + "\n", "Return дошёл до NSTextView и вставил перенос строки")
    }
    let currentEditorMonitor = ReportHotkeyMonitor(
        isEditorOpen: { service.isEditorPresented }, isSubmitting: { service.isSubmitting },
        acceptsWindow: { _ in true }, onOpenEditor: {},
        onSubmitReport: { NotificationCenter.default.post(name: .submitActiveReport, object: nil) }
    )
    _ = currentEditorMonitor.handleKeyDown(event(.command, 36))
    _ = currentEditorMonitor.handleKeyDown(event(.command, 36, repeatKey: true))
    let packaged = try service.store.loadOutbox(reportId: draft.reportId)
    let manifest = try packaged.map { try JSONDecoder().decode(ReportManifest.self, from: $0.manifestBytes) }
    check(manifest?.description == draft.description + "\n" &&
          manifest?.annotations.first?.comment == draft.annotations[0].comment + "\n" &&
          service.totalHistoryCount == 1, "Cmd+Return отправляет свежий текст обоих AppKit-полей один раз")

}

@MainActor
private func runAllChecks() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("utilitumus-report-59-check-\(UUID().uuidString.lowercased())", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    print("== 1. Реестр направлений и приоритет маршрутов")
    do {
        let mixer = ReportRegistry.target(module: .mixer)
        check(mixer.targetId == "utility.mixer", "Микшер: targetId == utility.mixer")
        check(mixer.utilityId == "mixer", "Микшер: utilityId == mixer")
        check(mixer.bundleID == KitLink.bundleID("mixer"), "Микшер: bundleID == \(KitLink.bundleID("mixer"))")

        let storeTarget = ReportRegistry.target(id: "app.store")
        check(storeTarget?.targetId == "app.store" && storeTarget?.utilityId == nil, "Магазин: встроенное направление без utilityId")
        check(ReportRegistry.target(id: "dashboard")?.targetId == "app.home", "Legacy key dashboard -> app.home")

        // Приоритет: модальный экран (Настройки) перекрывает страницу Микшера
        let modalCtx = ReportRegistry.resolveLauncherContext(
            modal: .settings,
            page: .module(.mixer),
            launcherVersion: "0.9.6",
            installedUtilityVersion: { _ in "1.2.3" }
        )
        check(modalCtx.targetId == "app.settings" && modalCtx.route == "settings" && modalCtx.utilityVersion == nil,
              "Модальный экран Настройки имеет приоритет над страницей Микшера")

        let settingsPageCtx = ReportRegistry.resolveLauncherContext(
            modal: nil,
            page: .settings,
            launcherVersion: "0.9.6",
            installedUtilityVersion: { _ in "1.2.3" }
        )
        check(settingsPageCtx.targetId == "app.settings" && settingsPageCtx.route == "settings" && settingsPageCtx.utilityVersion == nil,
              "Страница Настройки в центре привязывается к app.settings")

        let modalOverSettingsCtx = ReportRegistry.resolveLauncherContext(
            modal: .updates,
            page: .settings,
            launcherVersion: "0.9.6",
            installedUtilityVersion: { _ in "1.2.3" }
        )
        check(modalOverSettingsCtx.targetId == "app.updates" && modalOverSettingsCtx.route == "updates" && modalOverSettingsCtx.utilityVersion == nil,
              "Модальный экран Обновления перекрывает страницу Настройки")

        let mixerCtx = ReportRegistry.resolveLauncherContext(
            modal: nil,
            page: .module(.mixer),
            launcherVersion: "0.9.6",
            installedUtilityVersion: { $0 == .mixer ? "1.2.3" : nil }
        )
        check(mixerCtx.targetId == "utility.mixer" && mixerCtx.route == "mixer" && mixerCtx.surface == .launcher && mixerCtx.utilityVersion == "1.2.3",
              "Страница Микшера в центре определяется с версией 1.2.3")

        let standaloneCtx = ReportRegistry.resolveStandaloneContext(
            module: .mixer,
            utilityVersion: "1.2.3",
            installedLauncherVersion: "0.9.6"
        )
        check(standaloneCtx.targetId == "utility.mixer" && standaloneCtx.surface == .standalone && standaloneCtx.route == "mixer/standalone",
              "Отдельное окно Микшера определяется как standalone")
    }

    print("== 2. Координаты на 1× и 2×, зум, панорамирование, undo/redo и экспорт PNG")
    do {
        // Пример из контракта: 1920×1080, (0.42, 0.35) -> x=806.4, y=378.0
        let px = ReportGeometry.pixelCoordinate(normalized: [0.42, 0.35], widthPx: 1920, heightPx: 1080)
        checkApprox(px.x, 806.4, "Контракт 1920x1080: x = 806.4")
        checkApprox(px.y, 378.0, "Контракт 1920x1080: y = 378.0")
        let idx = ReportGeometry.pixelIndex(normalized: [0.42, 0.35], widthPx: 1920, heightPx: 1080)
        check(idx.x == 806 && idx.y == 378, "Индекс пикселя floor + clamp: (806, 378)")
        let edge = ReportGeometry.pixelIndex(normalized: [1.0, 1.0], widthPx: 1920, heightPx: 1080)
        check(edge.x == 1919 && edge.y == 1079, "Граница [1, 1] ограничивается до (width-1, height-1)")

        // Обратимость view <-> normalized на 1× (960×540) и 2× (1920×1080) с зумом и смещением
        let viewport = CGSize(width: 820, height: 540)
        for (label, imgSize, zoom, pan) in [
            ("1x zoom=1.0", CGSize(width: 960, height: 540), CGFloat(1.0), CGSize.zero),
            ("1x zoom=1.75 pan", CGSize(width: 960, height: 540), CGFloat(1.75), CGSize(width: 42, height: -31)),
            ("2x zoom=2.5 pan", CGSize(width: 1920, height: 1080), CGFloat(2.5), CGSize(width: -65, height: 28))
        ] {
            let sample = [0.42, 0.35]
            let viewPt = ReportGeometry.normalizedToView(normalized: sample, imageSize: imgSize, viewportSize: viewport, zoom: zoom, pan: pan, padding: 40)
            let back = ReportGeometry.viewToNormalized(viewPoint: viewPt, imageSize: imgSize, viewportSize: viewport, zoom: zoom, pan: pan, padding: 40)
            checkApprox(back[0], sample[0], eps: 1e-6, "\(label): round-trip x")
            checkApprox(back[1], sample[1], eps: 1e-6, "\(label): round-trip y")
        }

        // Проверка Undo/Redo, сохранения номеров при удалении и экспорта PNG на 1× и 2×
        let svcDir = root.appendingPathComponent("editor-test", isDirectory: true)
        let svc = try ReportService(baseURL: svcDir)
        let shot2x = ReportCapture.makeSyntheticPNG(widthPx: 1920, heightPx: 1080, backingScale: 2.0)
        let shot1x = ReportCapture.makeSyntheticPNG(widthPx: 960, heightPx: 540, backingScale: 1.0)
        let ctx = ReportRegistry.resolveLauncherContext(modal: nil, page: .module(.mixer), launcherVersion: "0.9.6", installedUtilityVersion: { _ in "1.2.3" })
        var draft = svc.openNewDraft(context: ctx, captured: shot2x)
        let extraShot = try svc.addScreenshot(to: &draft, imageData: shot1x.pngData, displayName: "Снимок 1x", backingScale: 1.0)

        var undo = ReportUndoStack()
        // Ставим 2 точки, стрелку и перо
        let n1 = draft.allocateAnnotationNumber()
        draft.annotations.append(ReportAnnotation(id: "a1", number: n1, type: .point, attachmentId: "original", points: [[0.42, 0.35]], comment: "Сделать зелёной"))
        let n2 = draft.allocateAnnotationNumber()
        draft.annotations.append(ReportAnnotation(id: "a2", number: n2, type: .arrow, attachmentId: "original", points: [[0.2, 0.3], [0.5, 0.6]], comment: "Стрелка"))
        let n3 = draft.allocateAnnotationNumber()
        draft.annotations.append(ReportAnnotation(id: "a3", number: n3, type: .freehand, attachmentId: extraShot.id, points: [[0.1, 0.1], [0.2, 0.25], [0.35, 0.2]], comment: "Перо на 1x"))

        // Удаляем #1 -> #2 и #3 сохраняют номера, следующая точка получает #4
        undo.record(ReportEditorSnapshot(from: draft))
        draft.annotations.removeAll { $0.id == "a1" }
        let n4 = draft.allocateAnnotationNumber()
        check(n4 == 4 && draft.annotations.map(\.number) == [2, 3], "При удалении #1 соседние номера [2, 3] сохраняются, следующий — #4")

        // Отмена возвращает #1
        if let restored = undo.undo(current: ReportEditorSnapshot(from: draft)) {
            restored.apply(to: &draft)
        }
        check(draft.annotations.count == 3 && draft.annotations.first?.number == 1, "Undo восстанавливает удалённую пометку #1")

        // Удаление миниатюры вместе с её пометками и отмена
        undo.record(ReportEditorSnapshot(from: draft))
        draft.screenshots.removeAll { $0.id == extraShot.id }
        draft.annotations.removeAll { $0.attachmentId == extraShot.id }
        check(draft.screenshots.count == 1 && draft.annotations.count == 2, "Удаление миниатюры удаляет её пометки")
        if let restored = undo.undo(current: ReportEditorSnapshot(from: draft)) {
            restored.apply(to: &draft)
        }
        check(draft.screenshots.count == 2 && draft.annotations.count == 3, "Undo возвращает удалённую миниатюру вместе с её пометками")

        _ = try svc.addAttachmentFile(to: &draft, data: Data("Описание".utf8), proposedName: "sample.txt")
        undo.record(ReportEditorSnapshot(from: draft))
        draft.extraFiles.removeAll()
        if let previous = undo.undo(current: ReportEditorSnapshot(from: draft)) { previous.apply(to: &draft) }
        check(draft.extraFiles.count == 1, "Undo восстанавливает удалённое вложение")
        if let next = undo.redo(current: ReportEditorSnapshot(from: draft)) { next.apply(to: &draft) }
        check(draft.extraFiles.isEmpty, "Redo снова удаляет вложение")

        // Необратимое скрытие + экспорт PNG в исходном разрешении 2× и 1×
        draft.redactions.append(ReportRedaction(id: "r1", attachmentId: "original", minX: 0.1, minY: 0.1, maxX: 0.3, maxY: 0.3))
        svc.updateDraft(draft)
        let exported2x = try svc.exportAnnotatedPNG(for: draft, screenshotId: "original")
        let exported1x = try svc.exportAnnotatedPNG(for: draft, screenshotId: extraShot.id)
        let dim2x = ReportRenderer.imagePixelSize(from: exported2x)
        let dim1x = ReportRenderer.imagePixelSize(from: exported1x)
        check(dim2x?.width == 1920 && dim2x?.height == 1080, "Экспорт 2× сохраняет исходное разрешение 1920×1080")
        check(dim1x?.width == 960 && dim1x?.height == 540, "Экспорт 1× сохраняет исходное разрешение 960×540")
        check(exported2x != shot2x.pngData, "Экспортированный PNG содержит разметку и скрытие")

        // Переназначение получателя сохраняет sourceTargetId и route
        let storeTarget = ReportRegistry.target(id: "app.store")!
        svc.reassignDestination(draft: &draft, to: storeTarget)
        check(draft.targetId == "app.store" && draft.sourceTargetId == "utility.mixer" && draft.route == "mixer" && draft.utilityId == nil,
              "Смена получателя сохраняет исходный sourceTargetId и route")

        // Сообщить о редакторе без рекурсивного открытия
        svc.switchToReportAboutEditor(draft: &draft)
        check(draft.targetId == "app.reports" && draft.sourceTargetId == "utility.mixer",
              "Действие «Сообщить о редакторе» переключает направление на app.reports")
        svc.store.close()
        svc.mockAPI.close()
    }

    print("== 3. Автомат локальных клавиш ⌃↩ и ⌘↩")
    do {
        let gate = ReportShortcutGate()
        for key: UInt16 in [36, 76] {
            for flags: NSEvent.ModifierFlags in [.command, .control] {
                check(gate.handleKeyDown(keyCode: key, modifiers: flags, isRepeat: false, editorOpen: false, isSubmitting: false, systemDialogActive: false) == .openEditor,
                      "Обе комбинации открытия работают с Return и Enter")
            }
        }
        // Обычный Enter проходит в поле ввода
        check(gate.handleKeyDown(keyCode: 36, modifiers: [], isRepeat: false, editorOpen: true, isSubmitting: false, systemDialogActive: false) == .passThrough,
              "Обычный Return проходит в многострочное поле")
        // Системный диалог перехватывает клавиши
        check(gate.handleKeyDown(keyCode: 36, modifiers: .command, isRepeat: false, editorOpen: false, isSubmitting: false, systemDialogActive: true) == .passThrough,
              "При системном диалоге ⌘↩ не перехватывается")
        // Открытие по ⌘↩ (цифровой Enter = 76)
        check(gate.handleKeyDown(keyCode: 76, modifiers: .command, isRepeat: false, editorOpen: false, isSubmitting: false, systemDialogActive: false) == .openEditor,
              "⌘↩ (numpad) открывает редактор")
        // Удержание ⌘↩ не отправляет репорт
        check(gate.handleKeyDown(keyCode: 76, modifiers: .command, isRepeat: true, editorOpen: true, isSubmitting: false, systemDialogActive: false) == .consumeIgnore,
              "Удержание ⌘↩ (автоповтор) не отправляет репорт")
        check(gate.handleKeyDown(keyCode: 76, modifiers: .command, isRepeat: false, editorOpen: true, isSubmitting: false, systemDialogActive: false) == .submitReport,
              "Новое физическое нажатие отправляет даже без keyUp")
        // В редакторе ⌃↩ не открывает второй экземпляр и не отправляет
        check(gate.handleKeyDown(keyCode: 36, modifiers: .control, isRepeat: false, editorOpen: true, isSubmitting: false, systemDialogActive: false) == .consumeIgnore,
              "⌃↩ в редакторе игнорируется без дубля и отправки")
        // После отпускания клавиши новое нажатие ⌘↩ отправляет репорт
        check(gate.handleKeyDown(keyCode: 36, modifiers: .command, isRepeat: false, editorOpen: true, isSubmitting: false, systemDialogActive: false) == .submitReport,
              "Новое ⌘↩ после отпускания отправляет репорт")
        check(gate.handleKeyDown(keyCode: 36, modifiers: .command, isRepeat: true, editorOpen: false, isSubmitting: false, systemDialogActive: false) == .consumeIgnore &&
              gate.handleKeyDown(keyCode: 36, modifiers: .command, isRepeat: false, editorOpen: false, isSubmitting: false, systemDialogActive: false) == .openEditor,
              "После закрытия удержание подавлено, новое нажатие открывает редактор")
        // Повтор во время сохранения не создаёт дубль
        check(gate.handleKeyDown(keyCode: 36, modifiers: .command, isRepeat: false, editorOpen: true, isSubmitting: true, systemDialogActive: false) == .consumeIgnore,
              "⌘↩ во время сохранения не создаёт дубль")
    }

    print("== 4. Лимиты и MIME REPORTS_V1")
    do {
        let api = try ReportMockAPI(baseURL: root.appendingPathComponent("limits"))
        let caps = try api.getCapabilities()
        check(caps.maxFiles == 8 && caps.maxFileBytes == 8 * 1024 * 1024 && caps.maxTotalBytes == 24 * 1024 * 1024 &&
              caps.maxPixels == 20_000_000 && caps.maxManifestBytes == 256 * 1024 &&
              caps.supportedMimeTypes == ["image/png", "text/plain"], "Capabilities совпадают с лимитами и MIME v1")
        let service = try ReportService(baseURL: root.appendingPathComponent("limits-draft"))
        let context = ReportRegistry.resolveStandaloneContext(module: .mixer, utilityVersion: "0", installedLauncherVersion: nil)
        var draft = service.openNewDraft(context: context, captured: nil)
        _ = try service.addAttachmentFile(to: &draft, data: Data("Локальный тест".utf8), proposedName: "test.txt")
        for (name, bytes) in [("test.pdf", Data("%PDF-".utf8)), ("test.json", Data("{}".utf8)), ("test.jpeg", Data([255, 216, 255]))] {
            do {
                _ = try service.addAttachmentFile(to: &draft, data: bytes, proposedName: name)
                check(false, "\(name) должен отклоняться")
            } catch {
                check(true, "\(name) отклонён")
            }
        }
        let id = draft.reportId
        expectAPIError(413, "manifest_too_large") {
            _ = try api.putReport(reportId: id, idempotencyKey: id,
                                  manifestBytes: Data(repeating: 32, count: caps.maxManifestBytes + 1), attachments: [:])
        }
        let accepted = try service.submitDraft(draft)
        let sent = try service.store.loadOutbox(reportId: id)!
        check(accepted.localState == .delivered && sent.attachments.count == 1, "Текстовое вложение доставлено без снимка")
        try service.store.saveDraft(draft)
        check(try service.store.loadDraft(draftId: draft.draftId) == nil, "Уже отправленный черновик не восстанавливается старым сохранением")
        var manifest = try JSONDecoder().decode(ReportManifest.self, from: sent.manifestBytes)
        check(manifest.verifiedOwner, "Репорт владельца подписан")
        var guest = manifest
        guest.title = "Подмена содержимого"
        check(!guest.verifiedOwner, "Чужой текст не проходит проверку подписи")
        guest.ownerSignature = nil
        let intake = try ReportMockAPI(baseURL: root.appendingPathComponent("intake"))
        let guestBytes = try guest.canonicalJSONData()
        let partsForGuest = [guest.attachments[0].id: Data("Локальный тест".utf8)]
        _ = try intake.putReport(reportId: id, idempotencyKey: id, manifestBytes: guestBytes, attachments: partsForGuest)
        let waiting = try intake.getReport(reportId: id)
        check(waiting.status == "intake" && waiting.taskBotId == nil && waiting.position == nil &&
              waiting.sessionId == nil && waiting.allowedActions == ["accept_intake"], "Гость остаётся на приёмке без карточки и запуска")
        expectAPIError(422, "action_not_allowed") {
            _ = try intake.postAction(reportId: id, idempotencyKey: ReportCrypto.newReportID(),
                                      request: ReportActionRequest(action: "resume", expectedRevision: 1))
        }
        let approvalKey = ReportCrypto.newReportID()
        for _ in 0..<2 {
            _ = try intake.postAction(reportId: id, idempotencyKey: approvalKey,
                                      request: ReportActionRequest(action: "accept_intake", expectedRevision: 1))
        }
        let approved = try intake.getReport(reportId: id)
        check(approved.status == "held" && approved.taskBotId != nil && approved.revision == 2,
              "Повтор приёмки создаёт одну тестовую карточку и учитывает выключенную очередь")
        let entry = manifest.attachments[0]
        func upload(_ files: [String: Data]) throws {
            _ = try api.putReport(reportId: id, idempotencyKey: id, manifestBytes: manifest.canonicalJSONData(), attachments: files)
        }
        manifest.attachments = Array(repeating: entry, count: 9)
        expectAPIError(413, "too_many_files") { try upload([:]) }
        let big = Data(repeating: 65, count: caps.maxFileBytes + 1)
        manifest.attachments = [entry]
        manifest.attachments[0].bytes = big.count
        expectAPIError(413, "file_too_large") { try upload([entry.id: big]) }
        let member = Data(repeating: 65, count: caps.maxFileBytes)
        let hash = ReportCrypto.sha256Hex(member)
        manifest.attachments = (0..<4).map { index in
            var attachment = entry
            attachment.id = "part-\(index)"
            attachment.bytes = member.count
            attachment.sha256 = hash
            return attachment
        }
        let parts = Dictionary(uniqueKeysWithValues: manifest.attachments.map { ($0.id, member) })
        expectAPIError(413, "payload_too_large") { try upload(parts) }
        manifest.attachments = [entry]
        manifest.attachments[0].id = "../malformed"
        expectAPIError(422, "invalid_attachment_id") { try upload(["../malformed": Data()]) }
    }

    print("== 5. Два репорта Микшера, перезапуск, заполнение диска и потеря ответа PUT")
    do {
        let dir = root.appendingPathComponent("delivery-test", isDirectory: true)
        var service: ReportService? = try ReportService(baseURL: dir)
        let mixerCtx = ReportRegistry.resolveLauncherContext(
            modal: nil, page: .module(.mixer), launcherVersion: "0.9.6", installedUtilityVersion: { _ in "1.2.3" }
        )
        let img = ReportCapture.makeSyntheticPNG(widthPx: 640, heightPx: 400, backingScale: 2.0)

        // Проверка прав каталога 0700
        let dirAttrs = try FileManager.default.attributesOfItem(atPath: dir.path)
        let dirPerm = (dirAttrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        check((dirPerm & 0o777) == 0o700, "Каталог хранения имеет права 0700")

        // Проверка отклонения опасных вложений
        var badDraft = service!.openNewDraft(context: mixerCtx, captured: img)
        do {
            _ = try service!.addAttachmentFile(to: &badDraft, data: Data("#!/bin/sh\necho hi\n".utf8), proposedName: "run.sh")
            check(false, "Исполняемый .sh должен отклоняться")
        } catch {
            check(true, "Исполняемый .sh отклонён")
        }
        do {
            _ = try service!.addAttachmentFile(to: &badDraft, data: Data("hello".utf8), proposedName: "../secret.txt")
            check(false, "Путь ../ в имени файла должен отклоняться")
        } catch {
            check(true, "Путь ../ в имени файла отклонён")
        }
        service!.deleteDraft(badDraft)

        // Репорт Микшера #1: нормальная отправка
        var d1 = service!.openNewDraft(context: mixerCtx, captured: img)
        d1.title = "Микшер: зелёная линия громкости"
        d1.description = "Первый репорт Микшера"
        let n1 = d1.allocateAnnotationNumber()
        d1.annotations.append(ReportAnnotation(id: "m1", number: n1, type: .point, attachmentId: "original", points: [[0.5, 0.5]], comment: "Линия"))
        service!.updateDraft(d1)
        let h1 = try service!.submitDraft(d1)
        check(h1.localState == .delivered && h1.isMockDelivery == true && h1.targetId == "utility.mixer",
              "Первый репорт Микшера доставлен в локальный имитатор с явной отметкой тестовой доставки")
        check(h1.taskBotId != nil && h1.sessionId == nil && h1.revision == 1, "Первый репорт принят с тестовой карточкой и без сессии")
        let h1Proj = try service!.mockAPI.getReport(reportId: d1.reportId)
        check(h1Proj.status == "held" && h1Proj.position == nil && h1.blocker?.code == "queue_disabled",
              "Очередь выключена: held/queue_disabled без позиции")
        check(h1.detailsPath == "/?development=1&report=\(d1.reportId)" &&
              ReportDetails.url(path: h1.detailsPath, reportId: d1.reportId)?.port == 4186,
              "detailsPath привязан к UUID репорта и локальной панели")
        for path in ["//example.org", "/?task=100", ReportDetails.path(for: ReportCrypto.newReportID())] {
            check(ReportDetails.url(path: path, reportId: d1.reportId) == nil, "Чужой или устаревший путь отвергается")
        }
        let receiptJSON: [String: Any] = [
            "reportId": d1.reportId, "acceptedAt": h1Proj.acceptedAt, "manifestSha256": h1Proj.manifestSha256,
            "revision": 1, "status": "held", "futureField": [1, 2]
        ]
        let receipt = try JSONDecoder().decode(ReportReceipt.self, from: JSONSerialization.data(withJSONObject: receiptJSON))
        check(receipt.reportId == d1.reportId && receipt.manifestSha256 == h1.manifestSha256,
              "Краткая квитанция декодируется с дополнительным полем")
        let firstSnapshot = try service!.mockAPI.listChanges(limit: 1)
        check(!firstSnapshot.hasMore, "Снимок с одним репортом возвращает курсор изменений")

        // Имитация заполнения диска (ENOSPC) при попытке отправить черновик #2
        let standalone = ReportRegistry.resolveStandaloneContext(module: .mixer, utilityVersion: "1.2.3", installedLauncherVersion: "0.9.6")
        var d2 = service!.openNewDraft(context: standalone, captured: img)
        d2.title = "Микшер: толщина регулятора"
        d2.description = "Второй репорт Микшера"
        service!.updateDraft(d2)
        service!.store.simulateDiskFull = true
        do {
            _ = try service!.submitDraft(d2)
            check(false, "При нехватке места submitDraft обязан вернуть ошибку")
        } catch {
            check(true, "При нехватке места возвращена ошибка без ложного «Отправлено»")
        }
        service!.store.simulateDiskFull = false
        check((try service!.store.loadDraft(draftId: d2.draftId)) != nil, "После ошибки нехватки места черновик #2 сохранён")
        check((try service!.store.loadHistory(reportId: d2.reportId)) == nil, "После ошибки нехватки места нет ложной записи в истории")

        // Репорт Микшера #2: потеря ответа PUT после приёма на стороне имитатора!
        service!.mockAPI.dropNextPutResponse = true
        let h2Pending = try service!.submitDraft(d2)
        check(h2Pending.localState == .pending && h2Pending.statusLabel == "Сохранён на Mac · ждёт передачи",
              "При потере ответа PUT клиент оставляет запись в состоянии «Сохранён на Mac · ждёт передачи»")
        check(try service!.mockAPI.acceptedReportCount() == 2,
              "Имитатор принял второй репорт транзакцией до потери ответа (всего 2)")

        // Имитируем очистку принятых файлов на стороне имитатора (квитанция дедупликации и карта хешей сохраняются)
        let savedManifest = service!.mockAPI.acceptedFilesURL.appendingPathComponent(d2.reportId)
            .appendingPathComponent(".manifest.json")
        check(try Data(contentsOf: savedManifest) == service!.store.loadOutbox(reportId: d2.reportId)?.manifestBytes,
              "Обе стороны сохранили одинаковые байты манифеста до очистки файлов")
        try service!.mockAPI.purgeAcceptedFiles(reportId: d2.reportId)

        // Полный перезапуск клиента и имитатора (закрываем SQLite и открываем заново с того же каталога)
        let untouchedDraft = service!.openNewDraft(context: mixerCtx, captured: nil)
        service!.store.close()
        service!.mockAPI.close()
        service = nil

        let child = Process()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        child.arguments = ["--reopen", dir.path, d2.reportId, untouchedDraft.draftId]
        try child.run()
        child.waitUntilExit()
        check(child.terminationStatus == 0, "Новый процесс открыл черновик и подтвердил потерянный PUT без дубля")

        let restarted = try ReportService(baseURL: dir)
        check(restarted.history.count == 2, "После перезапуска восстановлены оба репорта Микшера")
        check(restarted.pendingOutboxCount == 0, "После отдельного процесса подтверждение сохранено в SQLite")

        // Повторная доставка после перезапуска и потери ответа
        restarted.retryPendingOutbox()
        check(restarted.pendingOutboxCount == 0, "После повтора исходящая очередь пуста")
        check(try restarted.mockAPI.acceptedReportCount() == 2, "Повтор после потери ответа не создаёт дубль (ровно 2 принятые записи)")

        let h1After = try restarted.store.loadHistory(reportId: d1.reportId)
        let h2After = try restarted.store.loadHistory(reportId: d2.reportId)
        check(h2After?.localState == .delivered && h2After?.acceptedAt != nil,
              "Второй репорт подтверждён после потери ответа и очистки принятых файлов")
        check(h1After?.targetId == h2After?.targetId && h2After?.surface == .standalone,
              "Центр и отдельное окно направляют два репорта в utility.mixer")
        check(h1After?.taskBotId != h2After?.taskBotId && h2After?.position == nil,
              "Второй репорт получил свою тестовую карточку без позиции в очереди")

        let existingSnapshot = try restarted.mockAPI.listChanges(limit: 1)
        check(existingSnapshot.hasMore && existingSnapshot.items.map(\.reportId) == [d1.reportId],
              "Первый снимок пагинируется с размером страницы 1")

        // Проверка прямого повторного PUT с тем же reportId и другим телом -> 409 id_conflict
        let outbox2 = try restarted.store.loadOutbox(reportId: d2.reportId)!
        var tamperedManifest = try JSONDecoder().decode(ReportManifest.self, from: outbox2.manifestBytes)
        tamperedManifest.title = "Подменённый заголовок"
        let tamperedBytes = try tamperedManifest.canonicalJSONData()
        var attMap2: [String: Data] = [:]
        for a in outbox2.attachments {
            attMap2[a.id] = try restarted.store.readFile(fileName: a.fileName)
        }
        do {
            _ = try restarted.mockAPI.putReport(reportId: d2.reportId, idempotencyKey: d2.reportId, manifestBytes: tamperedBytes, attachments: attMap2)
            check(false, "Другой пакет с тем же reportId обязан вернуть 409 id_conflict")
        } catch let err as ReportAPIError {
            check(err.statusCode == 409 && err.code == "id_conflict", "Другой пакет с тем же reportId вернул 409 id_conflict")
        }

        var binaryConflict = attMap2
        binaryConflict["original"] = Data([0])
        do {
            _ = try restarted.mockAPI.putReport(reportId: d2.reportId, idempotencyKey: d2.reportId,
                                                 manifestBytes: outbox2.manifestBytes, attachments: binaryConflict)
            check(false, "Другие байты с тем же ключом должны дать конфликт")
        } catch let err as ReportAPIError {
            check(err.statusCode == 409, "Повтор сверяет содержимое частей даже после их очистки")
        }

        // Проверка идемпотентности POST /actions и stale_revision
        let actKey = UUID().uuidString.lowercased()
        let actReq = ReportActionRequest(action: "set_priority", priority: .high, expectedRevision: 1)
        restarted.mockAPI.dropNextActionResponse = true
        do {
            _ = try restarted.mockAPI.postAction(reportId: d2.reportId, idempotencyKey: actKey, request: actReq)
            check(false, "Имитатор должен потерять ответ действия")
        } catch ReportAPIError.responseLost {
            check(true, "Ответ действия потерян после записи")
        }
        let actResReplay = try restarted.mockAPI.postAction(reportId: d2.reportId, idempotencyKey: actKey, request: actReq)
        check(actResReplay.revision == 2 && actResReplay.priority == .high,
              "Повтор POST /actions подтверждает сохранённое изменение без скачка revision")
        let secondSnapshot = try restarted.mockAPI.listChanges(after: existingSnapshot.nextCursor, limit: 1)
        check(!secondSnapshot.hasMore && secondSnapshot.items.first?.revision == 1 &&
              secondSnapshot.items.first?.reportId == d2.reportId, "Снимок остаётся согласованным при обновлении между страницами")
        let changes = try restarted.mockAPI.listChanges(after: secondSnapshot.nextCursor, limit: 1)
        check(changes.items.first?.revision == 2 && !changes.hasMore, "Курсор снимка продолжает поток изменений")
        restarted.syncChanges(pageSize: 1)
        check(restarted.history.first(where: { $0.reportId == d2.reportId })?.revision == 2, "Клиент вычитывает все страницы изменений")
        try restarted.store.applyChangesPage(secondSnapshot)
        check(try restarted.store.loadHistory(reportId: d2.reportId)?.revision == 2, "Устаревшая страница не затирает более новую revision")
        try restarted.store.applyChangesPage(ReportChangesPage(items: [], nextCursor: "expired", hasMore: false))
        restarted.syncChanges(pageSize: 1)
        check(try restarted.store.syncState(key: "cursor") == changes.nextCursor && restarted.drafts.contains { $0.draftId == untouchedDraft.draftId },
              "После 410 клиент заново вычитывает снимок и сохраняет локальный черновик")
        // Другой ключ с устаревшей revision -> 409 stale_revision
        do {
            _ = try restarted.mockAPI.postAction(reportId: d2.reportId, idempotencyKey: UUID().uuidString.lowercased(), request: actReq)
            check(false, "Устаревшая revision должна вернуть 409 stale_revision")
        } catch let err as ReportAPIError {
            check(err.statusCode == 409 && err.code == "stale_revision", "Устаревшая revision вернула 409 stale_revision")
        }

        restarted.store.close()
        restarted.mockAPI.close()
    }
    print("== 6. Регрессии ревью")
    do {
        let context = ReportRegistry.resolveStandaloneContext(module: .mixer, utilityVersion: "0", installedLauncherVersion: nil)
        let service = try ReportService(baseURL: root.appendingPathComponent("review"))
        var draft = service.openNewDraft(context: context, captured: nil)
        let annotation = ReportAnnotation(id: "undo", number: 1, type: .point, attachmentId: "original", points: [[0.5, 0.5]], comment: "")
        draft.annotations = [annotation]
        var undo = ReportUndoStack()
        undo.record(ReportEditorSnapshot(from: draft))
        draft.annotations = []
        for index in 0..<90 {
            undo.recordText(ReportEditorSnapshot(from: draft), field: "description", now: Double(index) / 10)
            draft.description += "x"
            service.scheduleDraftSave(draft)
        }
        check(undo.undoStack.count == 2, "90 символов составляют одну операцию Undo")
        check(try service.store.loadDraft(draftId: draft.draftId)?.description.isEmpty == true, "Ввод откладывает запись черновика")
        check(service.flushPendingDraft(), "Закрытие сбрасывает отложенный текст")
        check(try service.store.loadDraft(draftId: draft.draftId)?.description == draft.description, "После закрытия в SQLite есть последний символ")
        var newer = draft
        newer.description = "Правка из другого окна"
        try service.store.saveDraft(newer)
        check(service.flushPendingDraft(), "Повторное закрытие не требует записи")
        check(try service.store.loadDraft(draftId: draft.draftId)?.description == newer.description,
              "Закрытие без несохранённых правок не затирает более свежий черновик")
        if let previous = undo.undo(current: ReportEditorSnapshot(from: draft)) { previous.apply(to: &draft) }
        if let previous = undo.undo(current: ReportEditorSnapshot(from: draft)) { previous.apply(to: &draft) }
        check(draft.annotations == [annotation], "Удаление пометки доступно после отмены ввода")
        check(!ReportGeometry.isCanvasDrag(CGSize(width: 1, height: 1)) &&
              ReportGeometry.isCanvasDrag(CGSize(width: 4, height: 1)), "Точка выбора не запускает протягивание")
        draft.annotations = []
        draft.description = "Тест несовпадения SHA"
        service.mockAPI.mismatchNextGetHash = true
        let conflict = try service.submitDraft(draft)
        check(conflict.localState == .conflict, "Несовпадение SHA в GET после 201 отмечается конфликтом")
        service.syncChanges()
        check(try service.store.loadHistory(reportId: draft.reportId)?.localState == .conflict, "Сверка сохраняет диагностированный конфликт")

        var pending = service.openNewDraft(context: context, captured: nil)
        pending.description = "Повтор при активации"
        service.mockAPI.offlineMode = true
        check(try service.submitDraft(pending).localState == .pending, "Офлайн оставляет запись в локальном outbox")
        service.mockAPI.offlineMode = false
        let center = NotificationCenter()
        service.observeApplicationLifecycle(center: center)
        service.observeApplicationLifecycle(center: center)
        center.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        center.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        let saved = try service.store.loadOutbox(reportId: pending.reportId)
        let acceptedCount = try service.mockAPI.acceptedReportCount()
        check(saved?.state == .delivered && saved?.attempts == 2 && acceptedCount == 2,
              "Активация повторяет pending один раз и сверяет историю")
        var tombstone = try service.mockAPI.getReport(reportId: pending.reportId)
        tombstone.deleted = true
        tombstone.revision += 1
        try service.store.applyChangesPage(ReportChangesPage(items: [tombstone], nextCursor: "fixture", hasMore: false))
        service.reloadAll()
        check(service.totalHistoryCount == 1 && !service.visibleHistory.contains { $0.reportId == pending.reportId },
              "Удалённая запись исключена из истории и счётчика")
    }

    let handoff = try ReportService(baseURL: root.appendingPathComponent("handoff-test"))
    let screenshot = ReportCapture.makeSyntheticPNG(widthPx: 100, heightPx: 100)
    try ReportHandoffPayload.publish(capture: screenshot, base: handoff.store.baseURL)
    let handoffDir = ReportHandoffPayload.directory(base: handoff.store.baseURL)
    let files = try FileManager.default.contentsOfDirectory(at: handoffDir, includingPropertiesForKeys: nil)
    check(files.count == 2 && files.allSatisfy { file in
        (try? FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int) == 0o600
    }, "PNG и манифест handoff имеют права 0600")
    let symlink = handoffDir.appendingPathComponent("test-link")
    try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: files[0])
    check((try? ReportHandoffPayload.readPrivateFile(symlink, limit: 8 * 1024 * 1024)) == nil, "Чтение handoff не следует по симлинку")
    let browser = handoff.consumePendingHandoff(launcherVersion: "0")
    check(browser?.targetId == "utility.browser" && browser?.route == "browser/picker" &&
          browser?.screenshots.count == 1, "Снимок панели браузера передан локально и сохранён в черновике")
    check(handoff.consumePendingHandoff() == nil, "Передача снимка панели не создаёт второй черновик")
    if let preview = ProcessInfo.processInfo.environment["REPORT_EDITOR_PREVIEW"] {
        try checkEditorWindow(in: root, preview: preview)
    }
}

@main
struct ReportIntegrationCheckMain {
    @MainActor
    static func main() {
        do {
            let args = CommandLine.arguments
            if args.count == 5, args[1] == "--reopen" {
                let service = try ReportService(baseURL: URL(fileURLWithPath: args[2]))
                check(service.history.count == 2 && service.pendingOutboxCount == 1 &&
                      service.drafts.contains { $0.draftId == args[4] }, "После перезапуска восстановились история, исходящая запись и черновик")
                _ = service.deliverOutbox(reportId: args[3])
                check(try service.mockAPI.acceptedReportCount() == 2 && service.pendingOutboxCount == 0 &&
                      service.history.first(where: { $0.reportId == args[3] })?.localState == .delivered,
                      "Повтор PUT с исходными байтами после потери ответа возвращает сохранённую запись")
                exit(failures == 0 ? 0 : 1)
            }
            try runAllChecks()
        } catch {
            failures += 1
            fputs("НЕОБРАБОТАННОЕ ИСКЛЮЧЕНИЕ: \(error)\n", stderr)
        }
        if failures > 0 {
            fputs("ПРОВАЛ: ошибок \(failures)\n", stderr)
            exit(1)
        }
        print("ГОТОВО: все проверки этапов 1–2 пройдены без ошибок")
    }
}
