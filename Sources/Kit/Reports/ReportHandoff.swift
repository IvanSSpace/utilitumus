import Darwin
import Foundation

enum ReportSurface: String, Codable, CaseIterable, Hashable {
    case launcher
    case standalone
}

extension Notification.Name {
    static let reportHandoffReady = Notification.Name("local.utilitumus.reports.handoff")
}

/// Запрос передачи снимка из лёгкого помощника без Kit (например, `Utilitumus Links` / `BrowserPicker`).
struct ReportHandoffPayload: Codable, Equatable {
    var targetId: String
    var route: String
    var surface: ReportSurface
    var pngFileName: String
    var widthPx: Int
    var heightPx: Int
    var widthPt: Double
    var heightPt: Double
    var backingScale: Double
    var createdAt: String
}

extension ReportHandoffPayload {
    static func directory(base: URL) -> URL {
        base.appendingPathComponent("handoff", isDirectory: true)
    }

    static func publish(capture: ReportCapturedImage?, base: URL) throws {
        let dir = directory(base: base)
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try validateDirectory(dir)
        let id = UUID().uuidString.lowercased()
        let pngName = capture == nil ? "" : id + ".png"
        let payload = ReportHandoffPayload(
            targetId: "utility.browser", route: "browser/picker", surface: .standalone, pngFileName: pngName,
            widthPx: capture?.widthPx ?? 0, heightPx: capture?.heightPx ?? 0,
            widthPt: capture?.widthPt ?? 0, heightPt: capture?.heightPt ?? 0,
            backingScale: capture?.backingScale ?? 1, createdAt: ISO8601DateFormatter().string(from: Date())
        )
        let png = dir.appendingPathComponent(pngName)
        do {
            if let capture { try publishFile(capture.pngData, to: png) }
            try publishFile(JSONEncoder().encode(payload), to: dir.appendingPathComponent(id + ".json"))
        } catch {
            if capture != nil { try? fm.removeItem(at: png) }
            throw error
        }
    }

    static func validateDirectory(_ dir: URL) throws {
        var info = stat()
        guard lstat(dir.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
            throw CocoaError(.fileReadNoPermission)
        }
    }

    static func readPrivateFile(_ url: URL, limit: Int) throws -> Data {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_mode & 0o077 == 0,
              info.st_size <= limit else { throw CocoaError(.fileReadNoPermission) }
        let bytes = try handle.read(upToCount: limit + 1) ?? Data()
        guard bytes.count <= limit else { throw CocoaError(.fileReadTooLarge) }
        return bytes
    }

    private static func publishFile(_ bytes: Data, to destination: URL) throws {
        let temporary = destination.appendingPathExtension("tmp")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer {
            try? handle.close()
            try? FileManager.default.removeItem(at: temporary)
        }
        try handle.write(contentsOf: bytes)
        try handle.synchronize()
        try FileManager.default.moveItem(at: temporary, to: destination)
    }
}
