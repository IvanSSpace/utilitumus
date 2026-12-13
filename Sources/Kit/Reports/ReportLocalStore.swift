import Darwin
import Foundation
import SQLite3

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

enum ReportStoreError: Error, LocalizedError {
    case directoryCreationFailed(String)
    case sqliteOpenFailed(String)
    case sqliteExecFailed(String)
    case diskFullSimulated
    case ioFailed(String)
    case integrityCheckFailed(String)

    var errorDescription: String? {
        switch self {
        case let .directoryCreationFailed(m): return "Не удалось создать каталог хранения: \(m)"
        case let .sqliteOpenFailed(m): return "Не удалось открыть БД репортов: \(m)"
        case let .sqliteExecFailed(m): return "Ошибка БД репортов: \(m)"
        case .diskFullSimulated: return "Недостаточно места на диске (ENOSPC)"
        case let .ioFailed(m): return "Ошибка записи файла: \(m)"
        case let .integrityCheckFailed(m): return "Нарушена целостность файла: \(m)"
        }
    }
}

/// Устойчивое локальное хранилище репортов Utilitumus:
/// SQLite с транзакциями + защищённый каталог пользователя (`0700`) и файлы (`0600`).
/// Запись файлов атомарна: временный файл -> проверка размера и SHA-256 -> `fsync` -> `rename` на том же томе.
final class ReportLocalStore {
    let baseURL: URL
    let filesURL: URL
    let tmpURL: URL
    let dbURL: URL

    private var db: OpaquePointer?
    private let lock = NSRecursiveLock()

    /// Инъекция отказа записи (имитация заполнения диска ENOSPC в изолированных тестах).
    var simulateDiskFull = false

    static func defaultBaseURL() -> URL {
        #if KIT_TEST_DEFAULTS
        if let custom = ProcessInfo.processInfo.environment["UTILITUMUS_REPORTS_DIR"], !custom.isEmpty {
            return URL(fileURLWithPath: custom, isDirectory: true)
        }
        return FileManager.default.temporaryDirectory
            .appendingPathComponent("utilitumus-test-reports", isDirectory: true)
        #else
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport
            .appendingPathComponent("Utilitumus", isDirectory: true)
            .appendingPathComponent("Reports", isDirectory: true)
        #endif
    }

    private init(pathsAt baseURL: URL) {
        self.baseURL = baseURL
        self.filesURL = baseURL.appendingPathComponent("files", isDirectory: true)
        self.tmpURL = baseURL.appendingPathComponent("tmp", isDirectory: true)
        self.dbURL = baseURL.appendingPathComponent("reports.sqlite", isDirectory: false)
    }

    static func unavailable(at baseURL: URL) -> ReportLocalStore {
        ReportLocalStore(pathsAt: baseURL)
    }

    convenience init(baseURL: URL = ReportLocalStore.defaultBaseURL()) throws {
        Kit.assertStandPath(baseURL, "ReportLocalStore")
        self.init(pathsAt: baseURL)
        try ensureDirectories()
        try openDatabase()
        try migrate()
        cleanupOrphanTempFiles()
    }

    deinit {
        close()
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        if let db {
            sqlite3_close_v2(db)
            self.db = nil
        }
    }

    // MARK: - Каталоги и права 0700 / 0600

    private func ensureDirectories() throws {
        let fm = FileManager.default
        for dir in [baseURL, filesURL, tmpURL] {
            do {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true,
                                       attributes: [.posixPermissions: 0o700])
                try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
            } catch {
                throw ReportStoreError.directoryCreationFailed(error.localizedDescription)
            }
        }
    }

    private func openDatabase() throws {
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        if sqlite3_open_v2(dbURL.path, &handle, flags, nil) != SQLITE_OK {
            let msg = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown"
            if let handle { sqlite3_close(handle) }
            throw ReportStoreError.sqliteOpenFailed(msg)
        }
        self.db = handle
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dbURL.path)
        try exec("PRAGMA busy_timeout=5000;")
        try exec("PRAGMA journal_mode=WAL;")
        try exec("PRAGMA synchronous=FULL;")
        try exec("PRAGMA foreign_keys=ON;")
    }

    private func migrate() throws {
        try exec("""
        CREATE TABLE IF NOT EXISTS drafts (
            draft_id TEXT PRIMARY KEY,
            report_id TEXT NOT NULL UNIQUE,
            updated_at TEXT NOT NULL,
            payload_json TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS outbox (
            report_id TEXT PRIMARY KEY,
            draft_id TEXT,
            manifest_sha256 TEXT NOT NULL,
            manifest_bytes BLOB NOT NULL,
            attachments_json TEXT NOT NULL,
            state TEXT NOT NULL,
            attempts INTEGER NOT NULL DEFAULT 0,
            last_error TEXT,
            created_at TEXT NOT NULL,
            updated_at TEXT NOT NULL,
            is_mock_delivery INTEGER NOT NULL DEFAULT 1
        );
        CREATE TABLE IF NOT EXISTS history (
            report_id TEXT PRIMARY KEY,
            project TEXT NOT NULL,
            target_id TEXT NOT NULL,
            source_target_id TEXT NOT NULL,
            title TEXT NOT NULL,
            route TEXT NOT NULL,
            surface TEXT NOT NULL,
            accepted_at TEXT,
            manifest_sha256 TEXT NOT NULL,
            revision INTEGER NOT NULL,
            status TEXT NOT NULL,
            stage TEXT,
            updated_at TEXT NOT NULL,
            priority TEXT NOT NULL,
            position INTEGER,
            task_bot_id INTEGER,
            session_id TEXT,
            hub_job_ids_json TEXT NOT NULL,
            result_json TEXT,
            releases_json TEXT,
            blocker_json TEXT,
            allowed_actions_json TEXT NOT NULL,
            details_path TEXT,
            deleted INTEGER NOT NULL DEFAULT 0,
            is_mock_delivery INTEGER NOT NULL DEFAULT 1,
            local_state TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS sync_state (
            key TEXT PRIMARY KEY,
            value TEXT NOT NULL
        );
        """)
    }

    // MARK: - Атомарная запись файлов

    /// Записывает бинарный файл в `tmp/`, проверяет размер и SHA-256, вызывает `fsync`,
    /// выставляет права `0600` и переименовывает в `files/<fileName>` на том же томе.
    @discardableResult
    func writeFileAtomically(data: Data, fileName: String) throws -> (fileName: String, sha256: String, bytes: Int) {
        lock.lock()
        defer { lock.unlock() }

        if simulateDiskFull {
            throw ReportStoreError.diskFullSimulated
        }

        let safeName = fileName.replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "..", with: "_")
        let expectedHash = ReportCrypto.sha256Hex(data)
        let tempFile = tmpURL.appendingPathComponent("\(UUID().uuidString.lowercased()).tmp")
        let destFile = filesURL.appendingPathComponent(safeName)

        let fd = open(tempFile.path, O_CREAT | O_WRONLY | O_TRUNC, 0o600)
        guard fd >= 0 else {
            throw ReportStoreError.ioFailed(String(cString: strerror(errno)))
        }

        var writeError: Error?
        data.withUnsafeBytes { rawBuf in
            guard let basePtr = rawBuf.baseAddress else { return }
            var remaining = data.count
            var offset = 0
            while remaining > 0 {
                let written = Darwin.write(fd, basePtr.advanced(by: offset), remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    writeError = ReportStoreError.ioFailed(String(cString: strerror(errno)))
                    return
                }
                remaining -= written
                offset += written
            }
        }
        if writeError == nil {
            if fsync(fd) != 0 {
                writeError = ReportStoreError.ioFailed(String(cString: strerror(errno)))
            }
        }
        Darwin.close(fd)

        if let writeError {
            try? FileManager.default.removeItem(at: tempFile)
            throw writeError
        }

        // Сверка размера и хеша записанного временного файла до rename
        let readBack: Data
        do {
            readBack = try Data(contentsOf: tempFile)
        } catch {
            try? FileManager.default.removeItem(at: tempFile)
            throw ReportStoreError.ioFailed(error.localizedDescription)
        }
        guard readBack.count == data.count, ReportCrypto.sha256Hex(readBack) == expectedHash else {
            try? FileManager.default.removeItem(at: tempFile)
            throw ReportStoreError.integrityCheckFailed("Не совпали размер или SHA-256 при записи \(safeName)")
        }

        _ = chmod(tempFile.path, 0o600)
        if Darwin.rename(tempFile.path, destFile.path) != 0 {
            let err = String(cString: strerror(errno))
            try? FileManager.default.removeItem(at: tempFile)
            throw ReportStoreError.ioFailed("rename: \(err)")
        }

        return (safeName, expectedHash, data.count)
    }

    func readFile(fileName: String) throws -> Data {
        let path = filesURL.appendingPathComponent(fileName)
        return try Data(contentsOf: path)
    }

    func fileURL(fileName: String) -> URL {
        filesURL.appendingPathComponent(fileName)
    }

    func fileExists(fileName: String) -> Bool {
        FileManager.default.fileExists(atPath: filesURL.appendingPathComponent(fileName).path)
    }

    /// Удаляет только осиротевшие временные файлы в `tmp/` после сверки при старте.
    func cleanupOrphanTempFiles() {
        lock.lock()
        defer { lock.unlock() }
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: tmpURL, includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return }
        let cutoff = Date().addingTimeInterval(-24 * 60 * 60)
        for item in items where item.pathExtension == "tmp" {
            if let date = try? item.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
               date < cutoff {
                try? FileManager.default.removeItem(at: item)
            }
        }
    }

    // MARK: - Черновики

    func saveDraft(_ draft: ReportDraft) throws {
        lock.lock()
        defer { lock.unlock() }
        if simulateDiskFull { throw ReportStoreError.diskFullSimulated }

        let data = try JSONEncoder().encode(draft)
        guard let json = String(data: data, encoding: .utf8) else {
            throw ReportStoreError.ioFailed("UTF-8 encoding failed")
        }
        try inTransaction {
            let sql = """
            INSERT INTO drafts (draft_id, report_id, updated_at, payload_json)
            SELECT ?1, ?2, ?3, ?4 WHERE NOT EXISTS (SELECT 1 FROM outbox WHERE report_id = ?2)
            ON CONFLICT(draft_id) DO UPDATE SET
                report_id = excluded.report_id,
                updated_at = excluded.updated_at,
                payload_json = excluded.payload_json;
            """
            try runStatement(sql) { stmt in
                sqlite3_bind_text(stmt, 1, draft.draftId, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 2, draft.reportId, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 3, draft.updatedAt, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 4, json, -1, SQLITE_TRANSIENT)
            }
        }
    }

    func loadDraft(draftId: String) throws -> ReportDraft? {
        lock.lock()
        defer { lock.unlock() }
        var result: ReportDraft?
        try query("SELECT payload_json FROM drafts WHERE draft_id = ?1 LIMIT 1;", bind: { stmt in
            sqlite3_bind_text(stmt, 1, draftId, -1, SQLITE_TRANSIENT)
        }, row: { stmt in
            if let text = columnText(stmt, 0), let data = text.data(using: .utf8) {
                result = try JSONDecoder().decode(ReportDraft.self, from: data)
            }
        })
        return result
    }

    func listDrafts() throws -> [ReportDraft] {
        lock.lock()
        defer { lock.unlock() }
        var list: [ReportDraft] = []
        try query("SELECT payload_json FROM drafts ORDER BY updated_at DESC;", bind: { _ in }, row: { stmt in
            if let text = columnText(stmt, 0), let data = text.data(using: .utf8) {
                list.append(try JSONDecoder().decode(ReportDraft.self, from: data))
            }
        })
        return list
    }

    func deleteDraft(draftId: String) throws {
        lock.lock()
        defer { lock.unlock() }
        try inTransaction {
            try runStatement("DELETE FROM drafts WHERE draft_id = ?1;") { stmt in
                sqlite3_bind_text(stmt, 1, draftId, -1, SQLITE_TRANSIENT)
            }
        }
    }

    // MARK: - Исходящие записи (outbox) + история (единая транзакция постановки)

    func enqueueOutbox(
        record: ReportOutboxRecord,
        initialHistory: ReportHistoryEntry,
        removeDraftId: String?
    ) throws {
        lock.lock()
        defer { lock.unlock() }
        if simulateDiskFull { throw ReportStoreError.diskFullSimulated }

        let attJSON = String(data: try JSONEncoder().encode(record.attachments), encoding: .utf8) ?? "[]"
        try inTransaction {
            let outboxSQL = """
            INSERT INTO outbox (
                report_id, draft_id, manifest_sha256, manifest_bytes, attachments_json,
                state, attempts, last_error, created_at, updated_at, is_mock_delivery
            ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11)
            """
            try runStatement(outboxSQL) { stmt in
                sqlite3_bind_text(stmt, 1, record.reportId, -1, SQLITE_TRANSIENT)
                bindOptionalText(stmt, 2, record.draftId)
                sqlite3_bind_text(stmt, 3, record.manifestSha256, -1, SQLITE_TRANSIENT)
                _ = record.manifestBytes.withUnsafeBytes { buf in
                    sqlite3_bind_blob(stmt, 4, buf.baseAddress, Int32(record.manifestBytes.count), SQLITE_TRANSIENT)
                }
                sqlite3_bind_text(stmt, 5, attJSON, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 6, record.state.rawValue, -1, SQLITE_TRANSIENT)
                sqlite3_bind_int(stmt, 7, Int32(record.attempts))
                bindOptionalText(stmt, 8, record.lastError)
                sqlite3_bind_text(stmt, 9, record.createdAt, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 10, record.updatedAt, -1, SQLITE_TRANSIENT)
                sqlite3_bind_int(stmt, 11, record.isMockDelivery ? 1 : 0)
            }
            try upsertHistoryRow(initialHistory)
            if let removeDraftId {
                try runStatement("DELETE FROM drafts WHERE draft_id = ?1;") { stmt in
                    sqlite3_bind_text(stmt, 1, removeDraftId, -1, SQLITE_TRANSIENT)
                }
            }
        }
    }

    func updateOutboxState(reportId: String, state: ReportDeliveryState, attempts: Int, lastError: String?) throws {
        lock.lock()
        defer { lock.unlock() }
        let now = ReportCrypto.rfc3339UTC()
        try inTransaction {
            let sql = """
            UPDATE outbox SET state = ?2, attempts = ?3, last_error = ?4, updated_at = ?5
            WHERE report_id = ?1 AND state IN ('pending', 'delivering');
            """
            try runStatement(sql) { stmt in
                sqlite3_bind_text(stmt, 1, reportId, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 2, state.rawValue, -1, SQLITE_TRANSIENT)
                sqlite3_bind_int(stmt, 3, Int32(attempts))
                bindOptionalText(stmt, 4, lastError)
                sqlite3_bind_text(stmt, 5, now, -1, SQLITE_TRANSIENT)
            }
            guard sqlite3_changes(db) > 0 else { return }
            try runStatement("UPDATE history SET local_state = ?2, updated_at = ?3 WHERE report_id = ?1;") { stmt in
                sqlite3_bind_text(stmt, 1, reportId, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 2, state.rawValue, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 3, now, -1, SQLITE_TRANSIENT)
            }
        }
    }

    func loadOutbox(reportId: String) throws -> ReportOutboxRecord? {
        lock.lock()
        defer { lock.unlock() }
        var result: ReportOutboxRecord?
        try query("""
        SELECT report_id, draft_id, manifest_sha256, manifest_bytes, attachments_json,
               state, attempts, last_error, created_at, updated_at, is_mock_delivery
        FROM outbox WHERE report_id = ?1 LIMIT 1;
        """, bind: { stmt in
            sqlite3_bind_text(stmt, 1, reportId, -1, SQLITE_TRANSIENT)
        }, row: { stmt in
            result = try decodeOutboxRow(stmt)
        })
        return result
    }

    func listOutbox(states: [ReportDeliveryState]? = nil) throws -> [ReportOutboxRecord] {
        lock.lock()
        defer { lock.unlock() }
        var items: [ReportOutboxRecord] = []
        try query("""
        SELECT report_id, draft_id, manifest_sha256, manifest_bytes, attachments_json,
               state, attempts, last_error, created_at, updated_at, is_mock_delivery
        FROM outbox ORDER BY created_at ASC;
        """, bind: { _ in }, row: { stmt in
            let item = try decodeOutboxRow(stmt)
            if let states, !states.contains(item.state) { return }
            items.append(item)
        })
        return items
    }

    // MARK: - История и синхронизация

    func upsertHistory(_ entry: ReportHistoryEntry) throws {
        lock.lock()
        defer { lock.unlock() }
        try inTransaction {
            try upsertHistoryRow(entry)
        }
    }

    /// Сохраняет страницу изменений и курсор одной транзакцией, применяя только большую `revision`.
    func applyChangesPage(_ page: ReportChangesPage, syncedAt: String = ReportCrypto.rfc3339UTC()) throws {
        lock.lock()
        defer { lock.unlock() }
        try inTransaction {
            for projection in page.items { try applyProjection(projection, syncedAt: syncedAt) }
            try setSyncStateRow(key: "cursor", value: page.nextCursor)
            try setSyncStateRow(key: "lastSyncAt", value: syncedAt)
        }
    }

    func confirmDelivery(_ projection: ReportProjection) throws {
        lock.lock()
        defer { lock.unlock() }
        try inTransaction {
            try applyProjection(projection, syncedAt: projection.acceptedAt)
        }
    }

    private func markDelivered(reportId: String) throws {
        try runStatement("UPDATE outbox SET state = 'delivered', last_error = NULL WHERE report_id = ?1 AND state IN ('pending', 'delivering');") {
            sqlite3_bind_text($0, 1, reportId, -1, SQLITE_TRANSIENT)
        }
    }

    private func applyProjection(_ proj: ReportProjection, syncedAt: String) throws {
        guard let uuid = UUID(uuidString: proj.reportId), uuid.uuidString.lowercased() == proj.reportId,
              proj.revision > 0 else { return }
        let detailsPath = ReportDetails.url(path: proj.detailsPath, reportId: proj.reportId) == nil ? nil : proj.detailsPath
        if var existing = try loadHistoryRow(reportId: proj.reportId) {
            guard existing.manifestSha256 == proj.manifestSha256 else { return }
            guard proj.revision > existing.revision else {
                if existing.localState == .delivered { try markDelivered(reportId: proj.reportId) }
                return
            }
            existing.acceptedAt = proj.acceptedAt
            existing.revision = proj.revision
            existing.status = proj.status
            existing.stage = proj.stage
            existing.updatedAt = proj.updatedAt ?? syncedAt
            if let p = proj.priority { existing.priority = p }
            existing.position = proj.position
            existing.taskBotId = proj.taskBotId
            existing.sessionId = proj.sessionId
            if let jobs = proj.hubJobIds { existing.hubJobIds = jobs }
            existing.result = proj.result
            if let rels = proj.releases { existing.releases = rels }
            existing.blocker = proj.blocker
            if let actions = proj.allowedActions { existing.allowedActions = actions }
            existing.detailsPath = detailsPath
            existing.deleted = proj.deleted ?? existing.deleted
            existing.isMockDelivery = proj.isMockDelivery ?? existing.isMockDelivery
            if existing.localState != .conflict { existing.localState = .delivered }
            try upsertHistoryRow(existing)
        } else {
            let entry = ReportHistoryEntry(
                reportId: proj.reportId,
                project: ReportManifest.projectID,
                targetId: proj.targetId ?? "app.launcher",
                sourceTargetId: proj.targetId ?? "app.launcher",
                title: "Репорт \(proj.reportId.prefix(8))",
                route: "",
                surface: .launcher,
                acceptedAt: proj.acceptedAt,
                manifestSha256: proj.manifestSha256,
                revision: proj.revision,
                status: proj.status,
                stage: proj.stage,
                updatedAt: proj.updatedAt ?? syncedAt,
                priority: proj.priority ?? .normal,
                position: proj.position,
                taskBotId: proj.taskBotId,
                sessionId: proj.sessionId,
                hubJobIds: proj.hubJobIds ?? [],
                result: proj.result,
                releases: proj.releases ?? [],
                blocker: proj.blocker,
                allowedActions: proj.allowedActions ?? [],
                detailsPath: detailsPath,
                deleted: proj.deleted ?? false,
                isMockDelivery: proj.isMockDelivery ?? true,
                localState: .delivered
            )
            try upsertHistoryRow(entry)
        }
        try markDelivered(reportId: proj.reportId)
    }

    func loadHistory(reportId: String) throws -> ReportHistoryEntry? {
        lock.lock()
        defer { lock.unlock() }
        return try loadHistoryRow(reportId: reportId)
    }

    func listHistory(targetId: String? = nil) throws -> [ReportHistoryEntry] {
        lock.lock()
        defer { lock.unlock() }
        var items: [ReportHistoryEntry] = []
        let sql = targetId == nil
            ? "SELECT * FROM history ORDER BY updated_at DESC;"
            : "SELECT * FROM history WHERE target_id = ?1 ORDER BY updated_at DESC;"
        try query(sql, bind: { stmt in
            if let targetId { sqlite3_bind_text(stmt, 1, targetId, -1, SQLITE_TRANSIENT) }
        }, row: { stmt in
            items.append(try decodeHistoryRow(stmt))
        })
        return items
    }

    func syncState(key: String) throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        var value: String?
        try query("SELECT value FROM sync_state WHERE key = ?1 LIMIT 1;", bind: { stmt in
            sqlite3_bind_text(stmt, 1, key, -1, SQLITE_TRANSIENT)
        }, row: { stmt in
            value = columnText(stmt, 0)
        })
        return value
    }

    // MARK: - Внутренние SQLite помощники

    private func loadHistoryRow(reportId: String) throws -> ReportHistoryEntry? {
        var result: ReportHistoryEntry?
        try query("SELECT * FROM history WHERE report_id = ?1 LIMIT 1;", bind: { stmt in
            sqlite3_bind_text(stmt, 1, reportId, -1, SQLITE_TRANSIENT)
        }, row: { stmt in
            result = try decodeHistoryRow(stmt)
        })
        return result
    }

    private func upsertHistoryRow(_ entry: ReportHistoryEntry) throws {
        let enc = JSONEncoder()
        let hubJobsJSON = String(data: try enc.encode(entry.hubJobIds), encoding: .utf8) ?? "[]"
        let resultJSON = try entry.result.flatMap { String(data: try enc.encode($0), encoding: .utf8) }
        let releasesJSON = String(data: try enc.encode(entry.releases), encoding: .utf8) ?? "[]"
        let blockerJSON = try entry.blocker.flatMap { String(data: try enc.encode($0), encoding: .utf8) }
        let actionsJSON = String(data: try enc.encode(entry.allowedActions), encoding: .utf8) ?? "[]"

        let sql = """
        INSERT INTO history (
            report_id, project, target_id, source_target_id, title, route, surface,
            accepted_at, manifest_sha256, revision, status, stage, updated_at,
            priority, position, task_bot_id, session_id, hub_job_ids_json,
            result_json, releases_json, blocker_json, allowed_actions_json,
            details_path, deleted, is_mock_delivery, local_state
        ) VALUES (
            ?1, ?2, ?3, ?4, ?5, ?6, ?7,
            ?8, ?9, ?10, ?11, ?12, ?13,
            ?14, ?15, ?16, ?17, ?18,
            ?19, ?20, ?21, ?22,
            ?23, ?24, ?25, ?26
        )
        ON CONFLICT(report_id) DO UPDATE SET
            target_id = excluded.target_id,
            title = excluded.title,
            accepted_at = COALESCE(excluded.accepted_at, history.accepted_at),
            revision = CASE WHEN excluded.revision >= history.revision THEN excluded.revision ELSE history.revision END,
            status = CASE WHEN excluded.revision >= history.revision THEN excluded.status ELSE history.status END,
            stage = CASE WHEN excluded.revision >= history.revision THEN excluded.stage ELSE history.stage END,
            updated_at = CASE WHEN excluded.revision >= history.revision THEN excluded.updated_at ELSE history.updated_at END,
            priority = CASE WHEN excluded.revision >= history.revision THEN excluded.priority ELSE history.priority END,
            position = CASE WHEN excluded.revision >= history.revision THEN excluded.position ELSE history.position END,
            task_bot_id = COALESCE(excluded.task_bot_id, history.task_bot_id),
            session_id = COALESCE(excluded.session_id, history.session_id),
            hub_job_ids_json = CASE WHEN excluded.revision >= history.revision THEN excluded.hub_job_ids_json ELSE history.hub_job_ids_json END,
            result_json = CASE WHEN excluded.revision >= history.revision THEN COALESCE(excluded.result_json, history.result_json) ELSE history.result_json END,
            releases_json = CASE WHEN excluded.revision >= history.revision THEN excluded.releases_json ELSE history.releases_json END,
            blocker_json = CASE WHEN excluded.revision >= history.revision THEN excluded.blocker_json ELSE history.blocker_json END,
            allowed_actions_json = CASE WHEN excluded.revision >= history.revision THEN excluded.allowed_actions_json ELSE history.allowed_actions_json END,
            details_path = excluded.details_path,
            deleted = CASE WHEN excluded.revision >= history.revision THEN excluded.deleted ELSE history.deleted END,
            is_mock_delivery = excluded.is_mock_delivery,
            local_state = CASE WHEN excluded.revision >= history.revision THEN excluded.local_state ELSE history.local_state END;
        """
        try runStatement(sql) { stmt in
            sqlite3_bind_text(stmt, 1, entry.reportId, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, entry.project, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 3, entry.targetId, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 4, entry.sourceTargetId, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 5, entry.title, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 6, entry.route, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 7, entry.surface.rawValue, -1, SQLITE_TRANSIENT)
            bindOptionalText(stmt, 8, entry.acceptedAt)
            sqlite3_bind_text(stmt, 9, entry.manifestSha256, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int(stmt, 10, Int32(entry.revision))
            sqlite3_bind_text(stmt, 11, entry.status, -1, SQLITE_TRANSIENT)
            bindOptionalText(stmt, 12, entry.stage)
            sqlite3_bind_text(stmt, 13, entry.updatedAt, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 14, entry.priority.rawValue, -1, SQLITE_TRANSIENT)
            bindOptionalInt(stmt, 15, entry.position)
            bindOptionalInt(stmt, 16, entry.taskBotId)
            bindOptionalText(stmt, 17, entry.sessionId)
            sqlite3_bind_text(stmt, 18, hubJobsJSON, -1, SQLITE_TRANSIENT)
            bindOptionalText(stmt, 19, resultJSON)
            sqlite3_bind_text(stmt, 20, releasesJSON, -1, SQLITE_TRANSIENT)
            bindOptionalText(stmt, 21, blockerJSON)
            sqlite3_bind_text(stmt, 22, actionsJSON, -1, SQLITE_TRANSIENT)
            bindOptionalText(stmt, 23, entry.detailsPath)
            sqlite3_bind_int(stmt, 24, entry.deleted ? 1 : 0)
            sqlite3_bind_int(stmt, 25, entry.isMockDelivery ? 1 : 0)
            sqlite3_bind_text(stmt, 26, entry.localState.rawValue, -1, SQLITE_TRANSIENT)
        }
    }

    private func setSyncStateRow(key: String, value: String) throws {
        let sql = """
        INSERT INTO sync_state (key, value) VALUES (?1, ?2)
        ON CONFLICT(key) DO UPDATE SET value = excluded.value;
        """
        try runStatement(sql) { stmt in
            sqlite3_bind_text(stmt, 1, key, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, value, -1, SQLITE_TRANSIENT)
        }
    }

    private func decodeOutboxRow(_ stmt: OpaquePointer) throws -> ReportOutboxRecord {
        let reportId = columnText(stmt, 0) ?? ""
        let draftId = columnText(stmt, 1)
        let sha = columnText(stmt, 2) ?? ""
        let blobPtr = sqlite3_column_blob(stmt, 3)
        let blobLen = Int(sqlite3_column_bytes(stmt, 3))
        let manifestBytes = blobPtr.map { Data(bytes: $0, count: blobLen) } ?? Data()
        let attJSON = columnText(stmt, 4) ?? "[]"
        let attachments = (try? JSONDecoder().decode([ReportOutboxAttachment].self, from: Data(attJSON.utf8))) ?? []
        let state = ReportDeliveryState(rawValue: columnText(stmt, 5) ?? "pending") ?? .pending
        let attempts = Int(sqlite3_column_int(stmt, 6))
        let lastError = columnText(stmt, 7)
        let createdAt = columnText(stmt, 8) ?? ""
        let updatedAt = columnText(stmt, 9) ?? ""
        let isMock = sqlite3_column_int(stmt, 10) != 0
        return ReportOutboxRecord(
            reportId: reportId,
            draftId: draftId,
            manifestSha256: sha,
            manifestBytes: manifestBytes,
            attachments: attachments,
            state: state,
            attempts: attempts,
            lastError: lastError,
            createdAt: createdAt,
            updatedAt: updatedAt,
            isMockDelivery: isMock
        )
    }

    private func decodeHistoryRow(_ stmt: OpaquePointer) throws -> ReportHistoryEntry {
        let dec = JSONDecoder()
        let hubJobs = (columnText(stmt, 17).flatMap { try? dec.decode([String].self, from: Data($0.utf8)) }) ?? []
        let res = columnText(stmt, 18).flatMap { try? dec.decode(ReportResultSummary.self, from: Data($0.utf8)) }
        let rels = (columnText(stmt, 19).flatMap { try? dec.decode([ReportReleaseRef].self, from: Data($0.utf8)) }) ?? []
        let blocker = columnText(stmt, 20).flatMap { try? dec.decode(ReportBlocker.self, from: Data($0.utf8)) }
        let actions = (columnText(stmt, 21).flatMap { try? dec.decode([String].self, from: Data($0.utf8)) }) ?? []

        return ReportHistoryEntry(
            reportId: columnText(stmt, 0) ?? "",
            project: columnText(stmt, 1) ?? ReportManifest.projectID,
            targetId: columnText(stmt, 2) ?? "app.launcher",
            sourceTargetId: columnText(stmt, 3) ?? "app.launcher",
            title: columnText(stmt, 4) ?? "",
            route: columnText(stmt, 5) ?? "",
            surface: ReportSurface(rawValue: columnText(stmt, 6) ?? "launcher") ?? .launcher,
            acceptedAt: columnText(stmt, 7),
            manifestSha256: columnText(stmt, 8) ?? "",
            revision: Int(sqlite3_column_int(stmt, 9)),
            status: columnText(stmt, 10) ?? "queued",
            stage: columnText(stmt, 11),
            updatedAt: columnText(stmt, 12) ?? "",
            priority: ReportPriority(rawValue: columnText(stmt, 13) ?? "normal") ?? .normal,
            position: columnOptionalInt(stmt, 14),
            taskBotId: columnOptionalInt(stmt, 15),
            sessionId: columnText(stmt, 16),
            hubJobIds: hubJobs,
            result: res,
            releases: rels,
            blocker: blocker,
            allowedActions: actions,
            detailsPath: columnText(stmt, 22),
            deleted: sqlite3_column_int(stmt, 23) != 0,
            isMockDelivery: sqlite3_column_int(stmt, 24) != 0,
            localState: ReportDeliveryState(rawValue: columnText(stmt, 25) ?? "pending") ?? .pending
        )
    }

    private func inTransaction(_ body: () throws -> Void) throws {
        try exec("BEGIN IMMEDIATE;")
        do {
            try body()
            try exec("COMMIT;")
        } catch {
            try? exec("ROLLBACK;")
            throw error
        }
    }

    private func exec(_ sql: String) throws {
        guard let db else { throw ReportStoreError.sqliteOpenFailed("БД закрыта") }
        var errMsg: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &errMsg) != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? "unknown"
            sqlite3_free(errMsg)
            throw ReportStoreError.sqliteExecFailed(msg)
        }
    }

    private func runStatement(_ sql: String, bind: (OpaquePointer) -> Void) throws {
        guard let db else { throw ReportStoreError.sqliteOpenFailed("БД закрыта") }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw ReportStoreError.sqliteExecFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        bind(stmt)
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE || rc == SQLITE_ROW else {
            throw ReportStoreError.sqliteExecFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    private func query(_ sql: String, bind: (OpaquePointer) -> Void, row: (OpaquePointer) throws -> Void) throws {
        guard let db else { throw ReportStoreError.sqliteOpenFailed("БД закрыта") }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw ReportStoreError.sqliteExecFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        bind(stmt)
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                try row(stmt)
            } else if rc == SQLITE_DONE {
                break
            } else {
                throw ReportStoreError.sqliteExecFailed(String(cString: sqlite3_errmsg(db)))
            }
        }
    }

    private func bindOptionalText(_ stmt: OpaquePointer, _ idx: Int32, _ value: String?) {
        if let value {
            sqlite3_bind_text(stmt, idx, value, -1, SQLITE_TRANSIENT)
        } else {
            sqlite3_bind_null(stmt, idx)
        }
    }

    private func bindOptionalInt(_ stmt: OpaquePointer, _ idx: Int32, _ value: Int?) {
        if let value {
            sqlite3_bind_int(stmt, idx, Int32(value))
        } else {
            sqlite3_bind_null(stmt, idx)
        }
    }

    private func columnText(_ stmt: OpaquePointer, _ idx: Int32) -> String? {
        guard sqlite3_column_type(stmt, idx) != SQLITE_NULL,
              let ptr = sqlite3_column_text(stmt, idx) else { return nil }
        return String(cString: ptr)
    }

    private func columnOptionalInt(_ stmt: OpaquePointer, _ idx: Int32) -> Int? {
        guard sqlite3_column_type(stmt, idx) != SQLITE_NULL else { return nil }
        return Int(sqlite3_column_int(stmt, idx))
    }
}
