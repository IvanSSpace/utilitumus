import Foundation
import SQLite3

private let MOCK_SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Результат PUT /v1/reports/{reportId} в имитаторе API.
enum ReportPutOutcome: Equatable {
    case created(ReportReceipt)     // HTTP 201
    case duplicate(ReportProjection) // HTTP 200
}

/// Локальный идемпотентный имитатор API по контракту v1 (HUB_INTEGRATION.md).
/// Работает строго локально без сетевой отправки, сохраняет состояние в SQLite
/// и всегда явно помечает доставку флагом `isMockDelivery = true`.
final class ReportMockAPI {
    let baseURL: URL
    let acceptedFilesURL: URL
    let dbURL: URL
    let capabilities: ReportCapabilities

    private var db: OpaquePointer?
    private let lock = NSRecursiveLock()

    // Инъекция сбоев для изолированных тестов (этап 2)
    var offlineMode = false
    /// Принять PUT в транзакции, но потерять ответ (имитация обрыва после записи на сервере).
    var dropNextPutResponse = false
    var mismatchNextGetHash = false
    /// Принять POST /actions, но потерять ответ.
    var dropNextActionResponse = false

    private init(pathsAt baseURL: URL, capabilities: ReportCapabilities) {
        self.baseURL = baseURL
        self.acceptedFilesURL = baseURL.appendingPathComponent("mock-accepted-files", isDirectory: true)
        self.dbURL = baseURL.appendingPathComponent("mock-hub.sqlite", isDirectory: false)
        self.capabilities = capabilities
    }

    static func unavailable(at baseURL: URL) -> ReportMockAPI {
        ReportMockAPI(pathsAt: baseURL, capabilities: .default)
    }

    convenience init(baseURL: URL, capabilities: ReportCapabilities = .default) throws {
        Kit.assertStandPath(baseURL, "ReportMockAPI")
        self.init(pathsAt: baseURL, capabilities: capabilities)
        let fm = FileManager.default
        try fm.createDirectory(at: baseURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.createDirectory(at: acceptedFilesURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try openDatabase()
        try migrate()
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
    }

    private func migrate() throws {
        try exec("""
        CREATE TABLE IF NOT EXISTS mock_reports (
            project TEXT NOT NULL,
            report_id TEXT NOT NULL,
            target_id TEXT NOT NULL,
            accepted_at TEXT NOT NULL,
            manifest_sha256 TEXT NOT NULL,
            attachment_hashes_json TEXT NOT NULL,
            revision INTEGER NOT NULL,
            status TEXT NOT NULL,
            stage TEXT,
            updated_at TEXT NOT NULL,
            priority TEXT NOT NULL,
            position INTEGER,
            task_bot_id INTEGER NOT NULL,
            session_id TEXT NOT NULL,
            hub_job_ids_json TEXT NOT NULL,
            deleted INTEGER NOT NULL DEFAULT 0,
            event_seq INTEGER NOT NULL,
            PRIMARY KEY (project, report_id)
        );
        CREATE TABLE IF NOT EXISTS mock_events (
            project TEXT NOT NULL, report_id TEXT NOT NULL, event_seq INTEGER NOT NULL,
            projection BLOB NOT NULL, PRIMARY KEY (project, event_seq)
        );
        CREATE INDEX IF NOT EXISTS mock_events_report ON mock_events(project, report_id, event_seq);
        CREATE TABLE IF NOT EXISTS mock_actions (
            report_id TEXT NOT NULL,
            idempotency_key TEXT NOT NULL,
            body_sha256 TEXT NOT NULL,
            response_json TEXT NOT NULL,
            PRIMARY KEY (report_id, idempotency_key)
        );
        CREATE TABLE IF NOT EXISTS mock_counters (
            key TEXT PRIMARY KEY,
            value INTEGER NOT NULL
        );
        """)
        try inTransaction {
            var legacy: [MockReportRow] = []
            try query("SELECT * FROM mock_reports WHERE NOT EXISTS (SELECT 1 FROM mock_events WHERE mock_events.project = mock_reports.project AND mock_events.event_seq = mock_reports.event_seq);",
                      bind: { _ in }, row: { legacy.append(decodeRow($0)) })
            for row in legacy { try saveEvent(row) }
        }
    }

    // MARK: - GET /v1/capabilities

    func getCapabilities() throws -> ReportCapabilities {
        if offlineMode {
            throw ReportAPIError.offline("Локальный имитатор Hub выключен")
        }
        return capabilities
    }

    // MARK: - PUT /v1/reports/{reportId}

    func putReport(
        reportId: String,
        idempotencyKey: String,
        manifestBytes: Data,
        attachments: [String: Data]
    ) throws -> ReportPutOutcome {
        lock.lock()
        defer { lock.unlock() }

        if offlineMode {
            throw ReportAPIError.offline("Локальный имитатор Hub недоступен (офлайн)")
        }
        guard idempotencyKey == reportId else {
            throw ReportAPIError.http(
                status: 422,
                body: ReportAPIErrorBody(code: "idempotency_key_mismatch", retryable: false, currentRevision: nil,
                                         message: "Idempotency-Key должен совпадать с reportId")
            )
        }

        try ReportValidator.validateManifestSize(manifestBytes, capabilities: capabilities)
        let manifest: ReportManifest
        do {
            manifest = try JSONDecoder().decode(ReportManifest.self, from: manifestBytes)
        } catch {
            throw ReportAPIError.http(
                status: 422,
                body: ReportAPIErrorBody(code: "invalid_json", retryable: false, currentRevision: nil,
                                         message: "Некорректный JSON манифеста: \(error.localizedDescription)")
            )
        }
        guard manifest.reportId == reportId else {
            throw ReportAPIError.http(
                status: 422,
                body: ReportAPIErrorBody(code: "report_id_mismatch", retryable: false, currentRevision: nil,
                                         message: "reportId в пути не совпадает с манифестом")
            )
        }

        let outcome: ReportPutOutcome = try inTransaction {
            // Проверяем пакет и вычисляем фактические хеши
            let manifestSha = ReportCrypto.sha256Hex(manifestBytes)
            var actualAttachmentHashes: [String: String] = [:]
            for (id, data) in attachments {
                actualAttachmentHashes[id] = ReportCrypto.sha256Hex(data)
            }

            // Проверяем, существует ли уже запись (project, reportId)
            if let existing = try fetchReportRecord(project: manifest.project, reportId: reportId) {
                if existing.manifestSha256 == manifestSha && existing.attachmentHashes == actualAttachmentHashes {
                    let projection = makeProjection(from: existing)
                    return .duplicate(projection)
                } else {
                    throw ReportAPIError.http(
                        status: 409,
                        body: ReportAPIErrorBody(code: "id_conflict", retryable: false, currentRevision: existing.revision,
                                                 message: "Другой пакет с тем же reportId/Idempotency-Key")
                    )
                }
            }

            try ReportValidator.validateManifest(manifest, attachmentsData: attachments, capabilities: capabilities)
            // Сохраняем принятые файлы (до фиксации в БД)
            let reportDir = acceptedFilesURL.appendingPathComponent(reportId, isDirectory: true)
            try FileManager.default.createDirectory(at: reportDir, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try writeAcceptedFile(manifestBytes, to: reportDir.appendingPathComponent(".manifest.json"))
            for (attId, data) in attachments {
                try writeAcceptedFile(data, to: reportDir.appendingPathComponent(attId))
            }

            let now = ReportCrypto.rfc3339UTC()
            let hashesJSON = String(data: try JSONEncoder().encode(actualAttachmentHashes), encoding: .utf8) ?? "{}"
            let needsReview = !manifest.verifiedOwner
            let status = needsReview ? "intake" : "held"
            let taskBotId = needsReview ? 0 : try nextCounter("task_bot_id", initial: 100)
            let eventSeq = try nextCounter("event_seq", initial: 1)

            let sql = """
            INSERT INTO mock_reports (
                project, report_id, target_id, accepted_at, manifest_sha256, attachment_hashes_json,
                revision, status, stage, updated_at, priority, position, task_bot_id, session_id,
                hub_job_ids_json, deleted, event_seq
            ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, 1, ?10, NULL, ?4, ?7, NULL, ?8, '', '[]', 0, ?9);
            """
            try runStatement(sql) { stmt in
                sqlite3_bind_text(stmt, 1, manifest.project, -1, MOCK_SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 2, reportId, -1, MOCK_SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 3, manifest.targetId, -1, MOCK_SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 4, now, -1, MOCK_SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 5, manifestSha, -1, MOCK_SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 6, hashesJSON, -1, MOCK_SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 7, manifest.priority.rawValue, -1, MOCK_SQLITE_TRANSIENT)
                sqlite3_bind_int(stmt, 8, Int32(taskBotId))
                sqlite3_bind_int64(stmt, 9, Int64(eventSeq))
                sqlite3_bind_text(stmt, 10, status, -1, MOCK_SQLITE_TRANSIENT)
            }

            if let row = try fetchReportRecord(project: manifest.project, reportId: reportId) {
                try saveEvent(row)
            }
            return .created(ReportReceipt(
                reportId: reportId,
                acceptedAt: now,
                manifestSha256: manifestSha,
                revision: 1,
                status: status,
                taskBotId: needsReview ? nil : taskBotId,
                sessionId: nil,
                hubJobIds: [],
                isMockDelivery: true
            ))

        }

        if dropNextPutResponse {
            dropNextPutResponse = false
            throw ReportAPIError.responseLost(reportId: reportId)
        }

        return outcome
    }

    // MARK: - GET /v1/reports/{reportId}

    func getReport(reportId: String, project: String = ReportManifest.projectID) throws -> ReportProjection {
        lock.lock()
        defer { lock.unlock() }
        if offlineMode {
            throw ReportAPIError.offline("Локальный имитатор Hub недоступен (офлайн)")
        }
        guard let record = try fetchReportRecord(project: project, reportId: reportId) else {
            throw ReportAPIError.http(
                status: 404,
                body: ReportAPIErrorBody(code: "not_found", retryable: false, currentRevision: nil,
                                         message: "Репорт не найден: \(reportId)")
            )
        }
        var projection = makeProjection(from: record)
        if mismatchNextGetHash {
            mismatchNextGetHash = false
            projection.manifestSha256 = String(repeating: "0", count: 64)
        }
        return projection
    }

    // MARK: - GET /v1/reports?project=...&after=...&limit=...

    func listChanges(project: String = ReportManifest.projectID, after cursor: String? = nil, limit: Int = 50) throws -> ReportChangesPage {
        lock.lock()
        defer { lock.unlock() }
        if offlineMode {
            throw ReportAPIError.offline("Локальный имитатор Hub недоступен (офлайн)")
        }
        let watermark: Int?
        let afterSeq: Int
        var currentSeq = 0
        try query("SELECT COALESCE(MAX(event_seq), 0) FROM mock_events WHERE project = ?1;",
                  bind: { sqlite3_bind_text($0, 1, project, -1, MOCK_SQLITE_TRANSIENT) },
                  row: { currentSeq = Int(sqlite3_column_int64($0, 0)) })
        if let cursor {
            let parts = cursor.split(separator: ":", omittingEmptySubsequences: false)
            if parts.count == 2, parts[0] == "E", let seq = Int(parts[1]), (0...currentSeq).contains(seq) {
                watermark = nil
                afterSeq = seq
            } else if parts.count == 3, parts[0] == "S", let high = Int(parts[1]), let seq = Int(parts[2]),
                      (0...currentSeq).contains(high), (0...high).contains(seq) {
                watermark = high
                afterSeq = seq
            } else {
                throw ReportAPIError.http(status: 410, body: ReportAPIErrorBody(
                    code: "cursor_expired", retryable: false, currentRevision: nil, message: "Недействительный курсор"))
            }
        } else {
            watermark = currentSeq
            afterSeq = 0
        }

        let safeLimit = max(1, min(limit, 200))
        let snapshotFilter = watermark == nil ? "" : """
            AND event_seq IN (SELECT MAX(event_seq) FROM mock_events
                              WHERE project = ?1 AND event_seq <= ?4 GROUP BY report_id)
            """
        var rows: [(seq: Int, item: ReportProjection)] = []
        try query("""
            SELECT event_seq, projection FROM mock_events
            WHERE project = ?1 AND event_seq > ?2 \(snapshotFilter)
            ORDER BY event_seq LIMIT ?3;
            """, bind: { stmt in
            sqlite3_bind_text(stmt, 1, project, -1, MOCK_SQLITE_TRANSIENT)
            sqlite3_bind_int64(stmt, 2, Int64(afterSeq))
            sqlite3_bind_int(stmt, 3, Int32(safeLimit + 1))
            if let watermark { sqlite3_bind_int64(stmt, 4, Int64(watermark)) }
        }, row: { stmt in
            let data = Data(bytes: sqlite3_column_blob(stmt, 1), count: Int(sqlite3_column_bytes(stmt, 1)))
            rows.append((Int(sqlite3_column_int64(stmt, 0)), try JSONDecoder().decode(ReportProjection.self, from: data)))
        })

        let hasMore = rows.count > safeLimit
        let slice = rows.prefix(safeLimit)
        let last = slice.last?.seq ?? afterSeq
        let nextCursor = if let watermark {
            hasMore ? "S:\(watermark):\(last)" : "E:\(watermark)"
        } else {
            "E:\(last)"
        }
        return ReportChangesPage(items: slice.map(\.item), nextCursor: nextCursor, hasMore: hasMore)
    }

    // MARK: - POST /v1/reports/{reportId}/actions

    func postAction(
        reportId: String,
        idempotencyKey: String,
        request: ReportActionRequest,
        project: String = ReportManifest.projectID
    ) throws -> ReportActionResponse {
        lock.lock()
        defer { lock.unlock() }
        if offlineMode {
            throw ReportAPIError.offline("Локальный имитатор Hub недоступен (офлайн)")
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let bodyData = try encoder.encode(request)
        let bodyHash = ReportCrypto.sha256Hex(bodyData)

        guard let key = UUID(uuidString: idempotencyKey), key.uuidString.lowercased() == idempotencyKey else {
            throw ReportAPIError.http(status: 422, body: ReportAPIErrorBody(
                code: "invalid_idempotency_key", retryable: false, currentRevision: nil, message: "Требуется UUID намерения"))
        }

        let response: ReportActionResponse = try inTransaction {
            // Сначала проверяем идемпотентный ключ (ДО проверки revision, по контракту!)
            var cached: (hash: String, responseJSON: String)?
            try query("SELECT body_sha256, response_json FROM mock_actions WHERE report_id = ?1 AND idempotency_key = ?2 LIMIT 1;",
                      bind: { stmt in
                          sqlite3_bind_text(stmt, 1, reportId, -1, MOCK_SQLITE_TRANSIENT)
                          sqlite3_bind_text(stmt, 2, idempotencyKey, -1, MOCK_SQLITE_TRANSIENT)
                      }, row: { stmt in
                          cached = (columnText(stmt, 0) ?? "", columnText(stmt, 1) ?? "")
                      })
            if let cached {
                if cached.hash == bodyHash, let respData = cached.responseJSON.data(using: .utf8) {
                    return try JSONDecoder().decode(ReportActionResponse.self, from: respData)
                } else {
                    throw ReportAPIError.http(
                        status: 409,
                        body: ReportAPIErrorBody(code: "id_conflict", retryable: false, currentRevision: nil,
                                                 message: "Изменённое тело действия с тем же Idempotency-Key")
                    )
                }
            }

            guard let existing = try fetchReportRecord(project: project, reportId: reportId) else {
                throw ReportAPIError.http(
                    status: 404,
                    body: ReportAPIErrorBody(code: "not_found", retryable: false, currentRevision: nil,
                                             message: "Репорт не найден: \(reportId)")
                )
            }
            guard request.expectedRevision == existing.revision else {
                throw ReportAPIError.http(
                    status: 409,
                    body: ReportAPIErrorBody(code: "stale_revision", retryable: false, currentRevision: existing.revision,
                                             message: "Состояние изменилось")
                )
            }

            guard makeProjection(from: existing).allowedActions?.contains(request.action) == true else {
                throw ReportAPIError.http(status: 422, body: ReportAPIErrorBody(
                    code: "action_not_allowed", retryable: false, currentRevision: existing.revision, message: "Действие недоступно"))
            }
            var newStatus = existing.status
            var newPriority = existing.priority
            var taskBotId = existing.taskBotId
            switch request.action {
            case "accept_intake":
                guard existing.status == "intake", ReportOwner.privateKey != nil else {
                    throw ReportAPIError.http(status: 403, body: ReportAPIErrorBody(
                        code: "owner_required", retryable: false, currentRevision: existing.revision,
                        message: "Принять репорт может только владелец"))
                }
                newStatus = "held"
                taskBotId = try nextCounter("task_bot_id", initial: 100)
            case "set_priority":
                guard let p = request.priority else {
                    throw ReportAPIError.http(status: 422, body: ReportAPIErrorBody(code: "missing_priority", retryable: false, currentRevision: existing.revision, message: "Не указан приоритет"))
                }
                newPriority = p
            case "pause": newStatus = "paused"
            case "resume": newStatus = "queued"
            case "stop": newStatus = "stopping"
            case "retry": newStatus = "queued"
            default:
                throw ReportAPIError.http(status: 422, body: ReportAPIErrorBody(code: "unknown_action", retryable: false, currentRevision: existing.revision, message: "Неизвестное действие: \(request.action)"))
            }

            let newRev = existing.revision + 1
            let now = ReportCrypto.rfc3339UTC()
            let response = ReportActionResponse(
                reportId: reportId,
                revision: newRev,
                status: newStatus,
                priority: newPriority,
                position: existing.position
            )
            let responseJSON = String(data: try encoder.encode(response), encoding: .utf8) ?? "{}"

            let seq = try nextCounter("event_seq", initial: 1)
            try runStatement("""
            UPDATE mock_reports
            SET revision = ?3, status = ?4, priority = ?5, updated_at = ?6, event_seq = ?7, task_bot_id = ?8
            WHERE project = ?1 AND report_id = ?2;
            """) { stmt in
                sqlite3_bind_text(stmt, 1, project, -1, MOCK_SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 2, reportId, -1, MOCK_SQLITE_TRANSIENT)
                sqlite3_bind_int(stmt, 3, Int32(newRev))
                sqlite3_bind_text(stmt, 4, newStatus, -1, MOCK_SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 5, newPriority.rawValue, -1, MOCK_SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 6, now, -1, MOCK_SQLITE_TRANSIENT)
                sqlite3_bind_int64(stmt, 7, Int64(seq))
                sqlite3_bind_int(stmt, 8, Int32(taskBotId))
            }
            try runStatement("""
            INSERT INTO mock_actions (report_id, idempotency_key, body_sha256, response_json)
            VALUES (?1, ?2, ?3, ?4);
            """) { stmt in
                sqlite3_bind_text(stmt, 1, reportId, -1, MOCK_SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 2, idempotencyKey, -1, MOCK_SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 3, bodyHash, -1, MOCK_SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 4, responseJSON, -1, MOCK_SQLITE_TRANSIENT)
            }
            if let row = try fetchReportRecord(project: project, reportId: reportId) {
                try saveEvent(row)
            }
            return response
        }

        if dropNextActionResponse {
            dropNextActionResponse = false
            throw ReportAPIError.responseLost(reportId: reportId)
        }
        return response
    }

    // MARK: - Тестовые хелперы (очистка файлов с сохранением квитанции дедупликации)

    /// Очищает принятые файлы репорта, сохраняя запись и карту проверенных SHA-256 (по контракту).
    func purgeAcceptedFiles(reportId: String) throws {
        lock.lock()
        defer { lock.unlock() }
        let dir = acceptedFilesURL.appendingPathComponent(reportId, isDirectory: true)
        if FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.removeItem(at: dir)
        }
    }

    func acceptedReportCount(project: String = ReportManifest.projectID) throws -> Int {
        lock.lock()
        defer { lock.unlock() }
        var count = 0
        try query("SELECT COUNT(*) FROM mock_reports WHERE project = ?1;", bind: { stmt in
            sqlite3_bind_text(stmt, 1, project, -1, MOCK_SQLITE_TRANSIENT)
        }, row: { stmt in
            count = Int(sqlite3_column_int(stmt, 0))
        })
        return count
    }

    // MARK: - Внутренние хелперы

    private struct MockReportRow {
        var project: String
        var reportId: String
        var targetId: String
        var acceptedAt: String
        var manifestSha256: String
        var attachmentHashes: [String: String]
        var revision: Int
        var status: String
        var stage: String?
        var updatedAt: String
        var priority: ReportPriority
        var position: Int?
        var taskBotId: Int
        var sessionId: String
        var hubJobIds: [String]
        var deleted: Bool
        var eventSeq: Int
    }

    private func fetchReportRecord(project: String, reportId: String) throws -> MockReportRow? {
        var result: MockReportRow?
        try query("""
        SELECT project, report_id, target_id, accepted_at, manifest_sha256, attachment_hashes_json,
               revision, status, stage, updated_at, priority, position, task_bot_id, session_id,
               hub_job_ids_json, deleted, event_seq
        FROM mock_reports WHERE project = ?1 AND report_id = ?2 LIMIT 1;
        """, bind: { stmt in
            sqlite3_bind_text(stmt, 1, project, -1, MOCK_SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, reportId, -1, MOCK_SQLITE_TRANSIENT)
        }, row: { stmt in
            result = decodeRow(stmt)
        })
        return result
    }

    private func decodeRow(_ stmt: OpaquePointer) -> MockReportRow {
        let hashesJSON = columnText(stmt, 5) ?? "{}"
        let hashes = (try? JSONDecoder().decode([String: String].self, from: Data(hashesJSON.utf8))) ?? [:]
        let jobsJSON = columnText(stmt, 14) ?? "[]"
        let jobs = (try? JSONDecoder().decode([String].self, from: Data(jobsJSON.utf8))) ?? []
        return MockReportRow(
            project: columnText(stmt, 0) ?? ReportManifest.projectID,
            reportId: columnText(stmt, 1) ?? "",
            targetId: columnText(stmt, 2) ?? "app.launcher",
            acceptedAt: columnText(stmt, 3) ?? "",
            manifestSha256: columnText(stmt, 4) ?? "",
            attachmentHashes: hashes,
            revision: Int(sqlite3_column_int(stmt, 6)),
            status: columnText(stmt, 7) ?? "queued",
            stage: columnText(stmt, 8),
            updatedAt: columnText(stmt, 9) ?? "",
            priority: ReportPriority(rawValue: columnText(stmt, 10) ?? "normal") ?? .normal,
            position: sqlite3_column_type(stmt, 11) == SQLITE_NULL ? nil : Int(sqlite3_column_int(stmt, 11)),
            taskBotId: Int(sqlite3_column_int(stmt, 12)),
            sessionId: columnText(stmt, 13) ?? "",
            hubJobIds: jobs,
            deleted: sqlite3_column_int(stmt, 15) != 0,
            eventSeq: Int(sqlite3_column_int64(stmt, 16))
        )
    }

    private func makeProjection(from row: MockReportRow) -> ReportProjection {
        ReportProjection(
            reportId: row.reportId,
            acceptedAt: row.acceptedAt,
            manifestSha256: row.manifestSha256,
            targetId: row.targetId,
            revision: row.revision,
            status: row.status,
            stage: row.stage,
            updatedAt: row.updatedAt,
            priority: row.priority,
            position: row.position,
            taskBotId: row.taskBotId == 0 ? nil : row.taskBotId,
            sessionId: row.sessionId.isEmpty ? nil : row.sessionId,
            hubJobIds: row.hubJobIds,
            result: nil,
            releases: nil,
            blocker: row.status == "held" ? ReportBlocker(code: "queue_disabled", message: "Очередь выключена", requiredAction: nil) : nil,
            allowedActions: row.deleted ? [] : actions(for: row.status),
            detailsPath: ReportDetails.path(for: row.reportId),
            deleted: row.deleted ? true : nil,
            isMockDelivery: true
        )
    }

    private func actions(for status: String) -> [String] {
        switch status {
        case "intake": return ["accept_intake"]
        case "held": return ["set_priority"]
        case "queued", "running": return ["set_priority", "pause", "stop"]
        case "paused": return ["set_priority", "resume", "stop"]
        case "stopped", "failed": return ["retry"]
        case "published": return ["follow_up"]
        default: return []
        }
    }

    private func writeAcceptedFile(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.synchronize()
    }

    private func saveEvent(_ row: MockReportRow) throws {
        let data = try JSONEncoder().encode(makeProjection(from: row))
        try runStatement("INSERT INTO mock_events (project, report_id, event_seq, projection) VALUES (?1, ?2, ?3, ?4);") { stmt in
            sqlite3_bind_text(stmt, 1, row.project, -1, MOCK_SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, row.reportId, -1, MOCK_SQLITE_TRANSIENT)
            sqlite3_bind_int64(stmt, 3, Int64(row.eventSeq))
            _ = data.withUnsafeBytes { sqlite3_bind_blob(stmt, 4, $0.baseAddress, Int32($0.count), MOCK_SQLITE_TRANSIENT) }
        }
    }

    private func nextCounter(_ key: String, initial: Int) throws -> Int {
        var current: Int?
        try query("SELECT value FROM mock_counters WHERE key = ?1 LIMIT 1;", bind: { stmt in
            sqlite3_bind_text(stmt, 1, key, -1, MOCK_SQLITE_TRANSIENT)
        }, row: { stmt in
            current = Int(sqlite3_column_int(stmt, 0))
        })
        let next = (current ?? (initial - 1)) + 1
        try runStatement("""
        INSERT INTO mock_counters (key, value) VALUES (?1, ?2)
        ON CONFLICT(key) DO UPDATE SET value = excluded.value;
        """) { stmt in
            sqlite3_bind_text(stmt, 1, key, -1, MOCK_SQLITE_TRANSIENT)
            sqlite3_bind_int(stmt, 2, Int32(next))
        }
        return next
    }

    private func inTransaction<T>(_ body: () throws -> T) throws -> T {
        try exec("BEGIN IMMEDIATE;")
        do {
            let result = try body()
            try exec("COMMIT;")
            return result
        } catch {
            try? exec("ROLLBACK;")
            throw error
        }
    }

    private func exec(_ sql: String) throws {
        guard let db else { throw ReportStoreError.sqliteOpenFailed("БД имитатора закрыта") }
        var errMsg: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &errMsg) != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? "unknown"
            sqlite3_free(errMsg)
            throw ReportStoreError.sqliteExecFailed(msg)
        }
    }

    private func runStatement(_ sql: String, bind: (OpaquePointer) -> Void) throws {
        guard let db else { throw ReportStoreError.sqliteOpenFailed("БД имитатора закрыта") }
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
        guard let db else { throw ReportStoreError.sqliteOpenFailed("БД имитатора закрыта") }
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

    private func columnText(_ stmt: OpaquePointer, _ idx: Int32) -> String? {
        guard sqlite3_column_type(stmt, idx) != SQLITE_NULL,
              let ptr = sqlite3_column_text(stmt, idx) else { return nil }
        return String(cString: ptr)
    }
}
