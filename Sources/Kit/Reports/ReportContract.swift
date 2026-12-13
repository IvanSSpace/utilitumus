import CryptoKit
import Foundation

// MARK: - Общие типы контракта v1 (HUB_INTEGRATION.md)

enum ReportPriority: String, Codable, CaseIterable, Hashable, Identifiable {
    case low
    case normal
    case high

    var id: String { rawValue }

    var title: String {
        switch self {
        case .low: return "Низкий"
        case .normal: return "Обычный"
        case .high: return "Высокий"
        }
    }
}

enum ReportAnnotationType: String, Codable, CaseIterable, Hashable, Identifiable {
    case point
    case rect
    case arrow
    case freehand

    var id: String { rawValue }

    var title: String {
        switch self {
        case .point: return "Точка"
        case .rect: return "Рамка"
        case .arrow: return "Стрелка"
        case .freehand: return "От руки"
        }
    }

    var icon: String {
        switch self {
        case .point: return "mappin.and.ellipse"
        case .rect: return "rectangle"
        case .arrow: return "arrow.up.right"
        case .freehand: return "scribble.variable"
        }
    }
}

enum ReportAttachmentKind: String, Codable, Hashable {
    case original
    case annotated
    case image
    case file
}

enum ReportDeliveryState: String, Codable, Hashable {
    case pending
    case delivering
    case delivered
    case conflict
    case failed
}

// MARK: - Вспомогательные функции контракта

enum ReportCrypto {
    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func newReportID() -> String {
        UUID().uuidString.lowercased()
    }

    static func rfc3339UTC(_ date: Date = Date()) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }

    static func parseRFC3339(_ string: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = formatter.date(from: string) { return d }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: string)
    }
}

// MARK: - Неизменяемый манифест PUT /v1/reports/{reportId}

struct ReportCaptureMeta: Codable, Equatable, Hashable {
    var widthPx: Int
    var heightPx: Int
    var widthPt: Double
    var heightPt: Double
    var backingScale: Double
    var uiScale: Double
    var redacted: Bool
}

struct ReportAttachmentMeta: Codable, Equatable, Hashable, Identifiable {
    var id: String
    var kind: ReportAttachmentKind
    var mime: String
    var bytes: Int
    var sha256: String
    var widthPx: Int?
    var heightPx: Int?
    var sourceAttachmentId: String?
    var displayName: String?
}

struct ReportAnnotation: Codable, Equatable, Hashable, Identifiable {
    var id: String
    var number: Int
    var type: ReportAnnotationType
    var attachmentId: String
    var points: [[Double]]
    var comment: String
}

/// Явный безопасный состав диагностики: без путей, буфера обмена, токенов и полных логов.
struct ReportDiagnostics: Codable, Equatable, Hashable {
    var macOSVersion: String
    var architecture: String
    var errorCode: String?

    static func current(errorCode: String? = nil) -> ReportDiagnostics {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        let os = "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
        #if arch(arm64)
        let arch = "arm64"
        #elseif arch(x86_64)
        let arch = "x86_64"
        #else
        let arch = "unknown"
        #endif
        return ReportDiagnostics(macOSVersion: os, architecture: arch, errorCode: errorCode)
    }
}

/// Подпись локального профиля. Проверяем весь манифест, включая ID и хеши вложений.
enum ReportOwner {
    #if KIT_TEST_DEFAULTS
    static let privateKey: Curve25519.Signing.PrivateKey? = .init()
    static let publicKey = privateKey?.publicKey
    #else
    static let publicKey = Data(base64Encoded: "zTNXTwaeipBjRaoSjuOaYUnzS9udHLaUdvR0tFPTChs=")
        .flatMap { try? Curve25519.Signing.PublicKey(rawRepresentation: $0) }

    static var privateKey: Curve25519.Signing.PrivateKey? {
        guard let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
              let bytes = try? Data(contentsOf: root.appendingPathComponent("Utilitumus/ReportIdentity/owner.ed25519")),
              let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: bytes),
              key.publicKey.rawRepresentation == publicKey?.rawRepresentation else { return nil }
        return key
    }
    #endif
}

struct ReportManifest: Codable, Equatable {
    var schemaVersion: Int
    var reportId: String
    var project: String
    var targetId: String
    var sourceTargetId: String
    var utilityId: String?
    var utilityVersion: String?
    var launcherVersion: String?
    var surface: ReportSurface
    var route: String
    var createdAt: String
    var parentReportId: String?
    var title: String
    var description: String
    var priority: ReportPriority
    var capture: ReportCaptureMeta?
    var attachments: [ReportAttachmentMeta]
    var annotations: [ReportAnnotation]
    var diagnostics: ReportDiagnostics?

    var ownerSignature: Data?

    mutating func signIfOwner() throws {
        ownerSignature = nil
        if let key = ReportOwner.privateKey {
            ownerSignature = try key.signature(for: canonicalJSONData())
        }
    }

    var verifiedOwner: Bool {
        guard let signature = ownerSignature, let key = ReportOwner.publicKey else { return false }
        var unsigned = self
        unsigned.ownerSignature = nil
        guard let bytes = try? unsigned.canonicalJSONData() else { return false }
        return key.isValidSignature(signature, for: bytes)
    }

    static let currentSchemaVersion = 1
    static let projectID = "utilitumus"

    func canonicalJSONData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }
}

// MARK: - API ответы (кvитанция, проекция, изменения, действия, ошибки)

struct ReportCapabilities: Codable, Equatable {
    var apiMajors: [Int]
    var schemaVersions: [Int]
    var annotationTypes: [String]
    var maxFiles: Int
    var maxFileBytes: Int
    var maxTotalBytes: Int
    var maxPixels: Int
    var maxManifestBytes: Int
    var supportedMimeTypes: [String]
    var availableActions: [String]
    var isMockSimulator: Bool

    static let `default` = ReportCapabilities(
        apiMajors: [1],
        schemaVersions: [1],
        annotationTypes: ReportAnnotationType.allCases.map(\.rawValue),
        maxFiles: 8,
        maxFileBytes: 8 * 1024 * 1024,
        maxTotalBytes: 24 * 1024 * 1024,
        maxPixels: 20_000_000,
        maxManifestBytes: 256 * 1024,
        supportedMimeTypes: ["image/png", "text/plain"],
        availableActions: ["set_priority", "pause", "resume", "stop", "retry"],
        isMockSimulator: true
    )
}

struct ReportReceipt: Codable, Equatable {
    var reportId: String
    var acceptedAt: String
    var manifestSha256: String
    var revision: Int
    var status: String
    var taskBotId: Int?
    var sessionId: String?
    var hubJobIds: [String]?
    var isMockDelivery: Bool?
}

struct ReportResultSummary: Codable, Equatable, Hashable {
    var summary: String
    var checks: String?
    var review: String?
    var ui: String?
}

struct ReportReleaseRef: Codable, Equatable, Hashable {
    var releaseId: String
    var packageId: String
    var version: String
}

struct ReportBlocker: Codable, Equatable, Hashable {
    var code: String
    var message: String
    var requiredAction: String?
}

struct ReportProjection: Codable, Equatable, Identifiable {
    var reportId: String
    var acceptedAt: String
    var manifestSha256: String
    var targetId: String?
    var revision: Int
    var status: String
    var stage: String?
    var updatedAt: String?
    var priority: ReportPriority?
    var position: Int?
    var taskBotId: Int?
    var sessionId: String?
    var hubJobIds: [String]?
    var result: ReportResultSummary?
    var releases: [ReportReleaseRef]?
    var blocker: ReportBlocker?
    var allowedActions: [String]?
    var detailsPath: String?
    var deleted: Bool?
    var isMockDelivery: Bool?

    var id: String { reportId }
}

enum ReportDetails {
    static func path(for reportId: String) -> String {
        "/?development=1&report=\(reportId)"
    }

    static func url(path: String?, reportId: String) -> URL? {
        guard let uuid = UUID(uuidString: reportId), uuid.uuidString.lowercased() == reportId,
              let path, path == Self.path(for: reportId) else { return nil }
        return URL(string: "http://127.0.0.1:4186" + path)
    }
}

struct ReportChangesPage: Codable, Equatable {
    var items: [ReportProjection]
    var nextCursor: String
    var hasMore: Bool
}

struct ReportActionRequest: Codable, Equatable {
    var action: String
    var priority: ReportPriority?
    var expectedRevision: Int
}

struct ReportActionResponse: Codable, Equatable {
    var reportId: String
    var revision: Int
    var status: String
    var priority: ReportPriority
    var position: Int?
}

struct ReportAPIErrorBody: Codable, Equatable {
    var code: String
    var retryable: Bool
    var currentRevision: Int?
    var message: String
}

struct ReportAPIErrorEnvelope: Codable, Equatable {
    var error: ReportAPIErrorBody
}

enum ReportAPIError: Error, Equatable, LocalizedError {
    case http(status: Int, body: ReportAPIErrorBody)
    case responseLost(reportId: String)
    case offline(String)
    case localValidation(String)

    var statusCode: Int? {
        if case let .http(status, _) = self { return status }
        return nil
    }

    var code: String {
        switch self {
        case let .http(_, body): return body.code
        case .responseLost: return "response_lost"
        case .offline: return "offline"
        case .localValidation: return "local_validation"
        }
    }

    var errorDescription: String? {
        switch self {
        case let .http(status, body): return "HTTP \(status) (\(body.code)): \(body.message)"
        case .responseLost: return "Ответ сервера потерян после отправки"
        case let .offline(msg): return msg
        case let .localValidation(msg): return msg
        }
    }
}

// MARK: - Локальный черновик, исходящая запись и история

struct ReportRedaction: Codable, Equatable, Hashable, Identifiable {
    var id: String
    var attachmentId: String
    /// Нормализованный прямоугольник [minX, minY, maxX, maxY] в [0, 1].
    var minX: Double
    var minY: Double
    var maxX: Double
    var maxY: Double
}

struct ReportScreenshot: Codable, Equatable, Hashable, Identifiable {
    var id: String
    var fileName: String
    var widthPx: Int
    var heightPx: Int
    var widthPt: Double
    var heightPt: Double
    var backingScale: Double
    var uiScale: Double
    var isPrimary: Bool
    var displayName: String?
}

struct ReportExtraFile: Codable, Equatable, Hashable, Identifiable {
    var id: String
    var fileName: String
    var kind: ReportAttachmentKind
    var mime: String
    var bytes: Int
    var sha256: String
    var widthPx: Int?
    var heightPx: Int?
    var displayName: String
}

struct ReportDraft: Codable, Equatable, Identifiable {
    var draftId: String
    var reportId: String
    var targetId: String
    var sourceTargetId: String
    var utilityId: String?
    var utilityVersion: String?
    var launcherVersion: String?
    var surface: ReportSurface
    var route: String
    var parentReportId: String?
    var title: String
    var description: String
    var priority: ReportPriority
    var includeDiagnostics: Bool
    var screenshots: [ReportScreenshot]
    var extraFiles: [ReportExtraFile]
    var annotations: [ReportAnnotation]
    var redactions: [ReportRedaction]
    var nextAnnotationNumber: Int
    var createdAt: String
    var updatedAt: String

    var id: String { draftId }

    mutating func allocateAnnotationNumber() -> Int {
        let maxExisting = annotations.map(\.number).max() ?? 0
        let chosen = max(nextAnnotationNumber, maxExisting + 1)
        nextAnnotationNumber = chosen + 1
        return chosen
    }
}

struct ReportOutboxAttachment: Codable, Equatable, Hashable {
    var id: String
    var fileName: String
    var mime: String
    var bytes: Int
    var sha256: String
}

struct ReportOutboxRecord: Codable, Equatable, Identifiable {
    var reportId: String
    var draftId: String?
    var manifestSha256: String
    var manifestBytes: Data
    var attachments: [ReportOutboxAttachment]
    var state: ReportDeliveryState
    var attempts: Int
    var lastError: String?
    var createdAt: String
    var updatedAt: String
    var isMockDelivery: Bool

    var id: String { reportId }
}

struct ReportHistoryEntry: Codable, Equatable, Identifiable {
    var reportId: String
    var project: String
    var targetId: String
    var sourceTargetId: String
    var title: String
    var route: String
    var surface: ReportSurface
    var acceptedAt: String?
    var manifestSha256: String
    var revision: Int
    var status: String
    var stage: String?
    var updatedAt: String
    var priority: ReportPriority
    var position: Int?
    var taskBotId: Int?
    var sessionId: String?
    var hubJobIds: [String]
    var result: ReportResultSummary?
    var releases: [ReportReleaseRef]
    var blocker: ReportBlocker?
    var allowedActions: [String]
    var detailsPath: String?
    var deleted: Bool
    var isMockDelivery: Bool
    var localState: ReportDeliveryState

    var id: String { reportId }

    var statusLabel: String {
        switch localState {
        case .pending, .delivering:
            return "Сохранён на Mac · ждёт передачи"
        case .conflict:
            return "Конфликт идемпотентности (409)"
        case .failed:
            return "Ошибка доставки"
        case .delivered:
            break
        }
        switch status {
        case "intake": return "На приёмке"
        case "queued": return "В очереди"
        case "held": return blocker?.code == "queue_disabled" ? "Принят · очередь выключена" : "Отложен"
        case "running": return "В работе"
        case "paused": return "На паузе"
        case "blocked": return "Заблокирован"
        case "awaiting_approval": return "Ждёт подтверждения"
        case "prepared": return "Подготовлен"
        case "published": return "Опубликовано"
        case "stopping": return "Останавливается"
        case "stopped": return "Остановлен"
        case "failed": return "Ошибка"
        default: return status
        }
    }
}

// MARK: - Проверка пакета и вложений

enum ReportValidator {
    static let forbiddenExtensions: Set<String> = [
        "app", "command", "sh", "zsh", "bash", "pkg", "dmg", "dylib", "so", "exe", "bat", "scpt", "applescript", "workflow"
    ]

    /// Проверяет displayName и MIME по содержимому (magic bytes), отклоняя пути, ссылки и исполняемые файлы.
    static func validateAttachment(
        data: Data,
        proposedName: String,
        capabilities: ReportCapabilities = .default
    ) throws -> (mime: String, safeName: String, kind: ReportAttachmentKind) {
        let trimmed = proposedName.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.contains("/") || trimmed.contains("\\") || trimmed.contains("..") {
            throw ReportAPIError.localValidation("Недопустимое имя вложения: \(proposedName)")
        }
        let ext = URL(fileURLWithPath: trimmed).pathExtension.lowercased()
        if forbiddenExtensions.contains(ext) {
            throw ReportAPIError.localValidation("Исполняемые вложения запрещены: .\(ext)")
        }
        guard data.count <= capabilities.maxFileBytes else {
            throw ReportAPIError.localValidation("Файл превышает лимит \(capabilities.maxFileBytes) байт")
        }
        guard let mime = sniffMime(data: data, fileExtension: ext) else {
            throw ReportAPIError.localValidation("Неподдерживаемый тип файла: \(trimmed)")
        }
        guard capabilities.supportedMimeTypes.contains(mime) else {
            throw ReportAPIError.localValidation("Тип \(mime) не поддерживается контрактом")
        }
        if mime == "image/png", !validImageSize(data, maxPixels: capabilities.maxPixels) {
            throw ReportAPIError.localValidation("PNG повреждён или превышает лимит пикселей")
        }
        let kind: ReportAttachmentKind = mime == "image/png" ? .image : .file
        return (mime, trimmed, kind)
    }

    static func sniffMime(data: Data, fileExtension: String) -> String? {
        let bytes = [UInt8](data.prefix(12))
        // PNG: 89 50 4E 47 0D 0A 1A 0A
        if bytes.count >= 8,
           bytes[0] == 0x89, bytes[1] == 0x50, bytes[2] == 0x4E, bytes[3] == 0x47,
           bytes[4] == 0x0D, bytes[5] == 0x0A, bytes[6] == 0x1A, bytes[7] == 0x0A {
            return "image/png"
        }
        // JPEG: FF D8 FF
        if bytes.count >= 3, bytes[0] == 0xFF, bytes[1] == 0xD8, bytes[2] == 0xFF {
            return "image/jpeg"
        }
        // PDF: %PDF-
        if bytes.count >= 5, bytes[0] == 0x25, bytes[1] == 0x50, bytes[2] == 0x44, bytes[3] == 0x46, bytes[4] == 0x2D {
            return "application/pdf"
        }
        // Mach-O / ELF / Shebang — явно отклоняем как исполняемые
        if bytes.count >= 4 {
            let magic = (UInt32(bytes[0]) << 24) | (UInt32(bytes[1]) << 16) | (UInt32(bytes[2]) << 8) | UInt32(bytes[3])
            let execMagics: Set<UInt32> = [0xFEEDFACE, 0xFEEDFACF, 0xCEFAEDFE, 0xCFFAEDFE, 0xCAFEBABE, 0x7F454C46]
            if execMagics.contains(magic) { return nil }
        }
        if bytes.count >= 2, bytes[0] == 0x23, bytes[1] == 0x21 { // #!
            return nil
        }
        // JSON / plain text (UTF-8 без нулевых байт)
        if !data.contains(0), String(data: data, encoding: .utf8) != nil {
            if fileExtension == "json" {
                if (try? JSONSerialization.jsonObject(with: data)) != nil {
                    return "application/json"
                }
            }
            return "text/plain"
        }
        return nil
    }

    static func validateManifestSize(_ bytes: Data, capabilities: ReportCapabilities) throws {
        guard bytes.count <= capabilities.maxManifestBytes else {
            throw ReportAPIError.http(status: 413, body: ReportAPIErrorBody(
                code: "manifest_too_large", retryable: false, currentRevision: nil, message: "Манифест превышает лимит 256 КиБ"))
        }
    }

    private static func validImageSize(_ data: Data, maxPixels: Int) -> Bool {
        guard let size = ReportRenderer.imagePixelSize(from: data), size.width > 0, size.height > 0 else { return false }
        return size.width <= maxPixels / size.height && ReportRenderer.cgImage(from: data) != nil
    }

    static func validateManifest(_ manifest: ReportManifest, attachmentsData: [String: Data], capabilities: ReportCapabilities = .default) throws {
        guard UUID(uuidString: manifest.reportId) != nil, manifest.reportId == manifest.reportId.lowercased() else {
            throw ReportAPIError.http(
                status: 422,
                body: ReportAPIErrorBody(code: "invalid_report_id", retryable: false, currentRevision: nil,
                                         message: "reportId должен быть UUID в нижнем регистре: \(manifest.reportId)")
            )
        }
        guard capabilities.schemaVersions.contains(manifest.schemaVersion) else {
            throw ReportAPIError.http(
                status: 422,
                body: ReportAPIErrorBody(code: "invalid_schema", retryable: false, currentRevision: nil,
                                         message: "Неподдерживаемая schemaVersion: \(manifest.schemaVersion)")
            )
        }
        guard manifest.project == ReportManifest.projectID else {
            throw ReportAPIError.http(
                status: 422,
                body: ReportAPIErrorBody(code: "invalid_project", retryable: false, currentRevision: nil,
                                         message: "Неверный проект: \(manifest.project)")
            )
        }
        guard manifest.attachments.count <= capabilities.maxFiles else {
            throw ReportAPIError.http(
                status: 413,
                body: ReportAPIErrorBody(code: "too_many_files", retryable: false, currentRevision: nil,
                                         message: "Превышен лимит файлов (\(capabilities.maxFiles))")
            )
        }
        guard attachmentsData.count == manifest.attachments.count else {
            throw ReportAPIError.http(
                status: 422,
                body: ReportAPIErrorBody(code: "attachment_count_mismatch", retryable: false, currentRevision: nil,
                                         message: "Число бинарных частей (\(attachmentsData.count)) не совпадает с манифестом (\(manifest.attachments.count))")
            )
        }

        var seenIds: Set<String> = []
        var byId: [String: ReportAttachmentMeta] = [:]
        var totalBytes = 0
        for att in manifest.attachments {
            guard att.id.utf8.count <= 128, !att.id.isEmpty,
                  att.id.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95 }) else {
                throw ReportAPIError.http(status: 422, body: ReportAPIErrorBody(
                    code: "invalid_attachment_id", retryable: false, currentRevision: nil, message: "Недопустимый ID вложения"))
            }
            guard seenIds.insert(att.id).inserted else {
                throw ReportAPIError.http(
                    status: 422,
                    body: ReportAPIErrorBody(code: "duplicate_attachment", retryable: false, currentRevision: nil,
                                             message: "Повтор attachment.id: \(att.id)")
                )
            }
            if let name = att.displayName {
                if name.contains("/") || name.contains("\\") || name.contains("..") {
                    throw ReportAPIError.http(
                        status: 422,
                        body: ReportAPIErrorBody(code: "invalid_filename", retryable: false, currentRevision: nil,
                                                 message: "Недопустимое имя файла: \(name)")
                    )
                }
            }
            guard let raw = attachmentsData[att.id] else {
                throw ReportAPIError.http(
                    status: 422,
                    body: ReportAPIErrorBody(code: "missing_attachment", retryable: false, currentRevision: nil,
                                             message: "Отсутствует бинарная часть вложения: \(att.id)")
                )
            }
            guard raw.count == att.bytes else {
                throw ReportAPIError.http(
                    status: 422,
                    body: ReportAPIErrorBody(code: "size_mismatch", retryable: false, currentRevision: nil,
                                             message: "Размер вложения \(att.id) не совпадает с манифестом")
                )
            }
            guard raw.count <= capabilities.maxFileBytes else {
                throw ReportAPIError.http(
                    status: 413,
                    body: ReportAPIErrorBody(code: "file_too_large", retryable: false, currentRevision: nil,
                                             message: "Файл \(att.id) превышает лимит")
                )
            }
            totalBytes += raw.count
            guard totalBytes <= capabilities.maxTotalBytes else {
                throw ReportAPIError.http(
                    status: 413,
                    body: ReportAPIErrorBody(code: "payload_too_large", retryable: false, currentRevision: nil,
                                             message: "Суммарный размер пакета превышает лимит")
                )
            }
            let actualHash = ReportCrypto.sha256Hex(raw)
            guard actualHash == att.sha256 else {
                throw ReportAPIError.http(
                    status: 422,
                    body: ReportAPIErrorBody(code: "sha256_mismatch", retryable: false, currentRevision: nil,
                                             message: "Хеш вложения \(att.id) не совпадает")
                )
            }
            guard capabilities.supportedMimeTypes.contains(att.mime) else {
                throw ReportAPIError.http(
                    status: 415,
                    body: ReportAPIErrorBody(code: "unsupported_mime", retryable: false, currentRevision: nil,
                                             message: "Неподдерживаемый MIME: \(att.mime)")
                )
            }
            let ext = att.displayName.map { URL(fileURLWithPath: $0).pathExtension.lowercased() } ?? ""
            guard let sniffed = sniffMime(data: raw, fileExtension: ext), sniffed == att.mime else {
                throw ReportAPIError.http(
                    status: 415,
                    body: ReportAPIErrorBody(code: "mime_mismatch", retryable: false, currentRevision: nil,
                                             message: "Содержимое вложения \(att.id) не соответствует \(att.mime)")
                )
            }
            if let w = att.widthPx, let h = att.heightPx, w <= 0 || h <= 0 || w > capabilities.maxPixels / h {
                throw ReportAPIError.http(
                    status: 422,
                    body: ReportAPIErrorBody(code: "image_too_large", retryable: false, currentRevision: nil,
                                             message: "Изображение \(att.id) превышает предел пикселей")
                )
            }
            if att.mime == "image/png" {
                guard let size = ReportRenderer.imagePixelSize(from: raw),
                      (att.widthPx == nil || att.widthPx == size.width),
                      (att.heightPx == nil || att.heightPx == size.height),
                      size.width <= capabilities.maxPixels / size.height,
                      ReportRenderer.cgImage(from: raw) != nil else {
                    throw ReportAPIError.http(status: 422, body: ReportAPIErrorBody(
                        code: "invalid_image_dimensions", retryable: false, currentRevision: nil,
                        message: "Размеры PNG некорректны, превышают лимит или не совпадают с манифестом"))
                }
            }
            byId[att.id] = att
        }

        // Проверка ссылок sourceAttachmentId у annotated
        for att in manifest.attachments where att.kind == .annotated {
            if let src = att.sourceAttachmentId {
                guard let target = byId[src], target.kind == .original || target.kind == .image else {
                    throw ReportAPIError.http(
                        status: 422,
                        body: ReportAPIErrorBody(code: "invalid_source_attachment", retryable: false, currentRevision: nil,
                                                 message: "Неверная ссылка sourceAttachmentId: \(src)")
                    )
                }
            }
        }

        // Проверка аннотаций: уникальность id и number, корректность точек и ссылок
        var annIds: Set<String> = []
        var annNumbers: Set<Int> = []
        for ann in manifest.annotations {
            guard annIds.insert(ann.id).inserted else {
                throw ReportAPIError.http(
                    status: 422,
                    body: ReportAPIErrorBody(code: "duplicate_annotation_id", retryable: false, currentRevision: nil,
                                             message: "Повтор annotation.id: \(ann.id)")
                )
            }
            guard ann.number > 0, annNumbers.insert(ann.number).inserted else {
                throw ReportAPIError.http(
                    status: 422,
                    body: ReportAPIErrorBody(code: "invalid_annotation_number", retryable: false, currentRevision: nil,
                                             message: "Неверный или повторяющийся номер пометки: \(ann.number)")
                )
            }
            guard let target = byId[ann.attachmentId], target.kind == .original || target.kind == .image else {
                throw ReportAPIError.http(
                    status: 422,
                    body: ReportAPIErrorBody(code: "invalid_annotation_attachment", retryable: false, currentRevision: nil,
                                             message: "Пометка #\(ann.number) ссылается на несуществующее изображение \(ann.attachmentId)")
                )
            }
            let validCount: Bool
            switch ann.type {
            case .point: validCount = ann.points.count == 1
            case .rect, .arrow: validCount = ann.points.count == 2
            case .freehand: validCount = ann.points.count >= 2
            }
            guard validCount else {
                throw ReportAPIError.http(
                    status: 422,
                    body: ReportAPIErrorBody(code: "invalid_annotation_points", retryable: false, currentRevision: nil,
                                             message: "Неверное число точек у пометки #\(ann.number)")
                )
            }
            for pair in ann.points {
                guard pair.count == 2,
                      pair[0].isFinite, pair[1].isFinite,
                      pair[0] >= 0, pair[0] <= 1,
                      pair[1] >= 0, pair[1] <= 1 else {
                    throw ReportAPIError.http(
                        status: 422,
                        body: ReportAPIErrorBody(code: "invalid_coordinates", retryable: false, currentRevision: nil,
                                                 message: "Координаты пометки #\(ann.number) вне [0, 1]")
                    )
                }
            }
        }
    }
}
