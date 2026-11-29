import Foundation
import SQLite3

/// OpenCode sessions: every conversation the `opencode` CLI and the OpenCode
/// desktop app run lives in **one** SQLite database,
/// `~/.local/share/opencode/opencode.db` (WAL mode, held open by whichever
/// of them is running).
///
/// Two generations of tables share that file, and both are read:
///
/// - **Sessions.** `session(id, parent_id, directory, title, time_created,
///   time_updated, time_archived, model, …)`, timestamps in milliseconds;
///   `model` (newer builds) is JSON `{id, providerID, variant}`. OpenCode 2
///   may add `session_v2` with the same core columns (and a nullable
///   title); a row there wins over the `session` row of the same id.
/// - **Messages, v1.** `message(id, session_id, time_created, data)` and
///   `part(id, message_id, session_id, time_created, data)`, each `data` a
///   JSON document. A message is `{role, modelID, providerID, time {created,
///   completed}, tokens {input, output, reasoning, cache {read, write}},
///   path {cwd, root}, …}`; its parts, in id order, are `{type: "text",
///   text, synthetic?, ignored?}`, `{type: "reasoning"}`, `{type: "tool",
///   tool, callID, state {status, input, output, error}}`, and bookkeeping
///   (`step-start`, `step-finish`, `snapshot`, `patch`, `file`, …).
/// - **Messages, v2.** `session_message(id, session_id, type, seq,
///   time_created, data)`: `type` `user` (`data.text`), `assistant`
///   (`data.content[]` of `text` / `reasoning` / `tool {name, state {input,
///   output, content[]}}`, `data.model {id, providerID}`, `data.tokens`),
///   and kinds that are not conversation (`compaction`, `system`, `idle`,
///   …). A session with rows here is read from here; one without is read
///   from the v1 tables. **Not validated against a populated store** — the
///   only real database examined had the table and no rows — so the v2 path
///   reads only those fields and skips anything else.
///
/// Before OpenCode moved to SQLite it kept JSON files under `storage/`; this
/// adapter does not read them (the machine this was built against had
/// none, and OpenCode migrates them into the database on first start).
///
/// A missing table is skipped, not an error: a database with only `session`
/// lists sessions with no transcript.
///
/// **One store, many sessions**, addressed as Devin's are: the locator
/// `<…>/opencode.db/<session id>` names a row. A sub-agent's run is a
/// session of its own whose `parent_id` is the session that started it; it
/// is listed, marked `subagent:<parent id>` in `providerVariant`.
///
/// **Read-only, permanently**: the database belongs to a running app. Every
/// read goes through `LiveSQLiteReader` (read-only, never a checkpoint).
/// Resume is `opencode --session <id>`.
public struct OpenCodeSessionAdapter: SessionProviderAdapter, SessionUsageReporting {
    public let provider: SessionProvider = .openCode

    public init() {}

    static let storeDirectory = ".local/share/opencode"
    static let databaseFileName = "opencode.db"

    public func roots(homeDirectory: String) -> [URL] {
        [URL(fileURLWithPath: homeDirectory).appendingPathComponent(Self.storeDirectory, isDirectory: true)]
    }

    public static func databaseURL(homeDirectory: String) -> URL {
        URL(fileURLWithPath: homeDirectory)
            .appendingPathComponent(storeDirectory, isDirectory: true)
            .appendingPathComponent(databaseFileName)
    }

    public static func sessionURL(database: URL, sessionID: String) -> URL {
        database.appendingPathComponent(sessionID, isDirectory: false)
    }

    // MARK: - Limits

    static let maxSessions = 10_000
    static let maxMessages = 20_000
    static let maxParts = 100_000
    static let maxTranscriptBytes = 64 * 1024 * 1024
    static let headScanMessages = 16
    static let tailScanMessages = 16
    static let maxToolTextCharacters = 4_000

    // MARK: - Discovery

    public func discoverSessionFiles(homeDirectory: String) -> [URL] {
        let database = Self.databaseURL(homeDirectory: homeDirectory)
        guard SessionParsing.isRealDirectory(database.deletingLastPathComponent()),
              Self.isRegularFile(database)
        else { return [] }
        let ids = LiveSQLiteReader.read(at: database) { handle in
            try Self.sessionIDs(handle)
        } ?? []
        return ids.filter(Self.isUsableSessionID).map { Self.sessionURL(database: database, sessionID: $0) }
    }

    /// The database reached without a link at any level from
    /// `~/.local/share/opencode` down (see `SessionPathGuard`).
    static func isRegularFile(_ url: URL) -> Bool {
        SessionPathGuard.isUnlinked(url, belowAnchor: [".local", "share", "opencode"])
    }

    static func isUsableSessionID(_ id: String) -> Bool {
        DevinSessionAdapter.isUsableSessionID(id)
    }

    static func locate(_ url: URL) -> (database: URL, sessionID: String)? {
        let database = url.deletingLastPathComponent()
        let sessionID = url.lastPathComponent
        guard database.lastPathComponent == databaseFileName, isUsableSessionID(sessionID) else { return nil }
        return (database, sessionID)
    }

    static func hasTable(_ handle: OpaquePointer, _ name: String) -> Bool {
        guard let statement = try? LiveSQLiteReader.prepare(
            handle, "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?1"
        ) else { return false }
        defer { sqlite3_finalize(statement) }
        DevinSessionAdapter.bind(statement, 1, name)
        return sqlite3_step(statement) == SQLITE_ROW
    }

    /// Session ids from both tables, most recently updated first.
    static func sessionIDs(_ handle: OpaquePointer) throws -> [String] {
        var ids: [String] = []
        var seen: Set<String> = []
        for table in ["session_v2", "session"] where hasTable(handle, table) {
            let statement = try LiveSQLiteReader.prepare(
                handle, "SELECT id FROM \(table) ORDER BY time_updated DESC, id LIMIT ?1"
            )
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_int64(statement, 1, Int64(maxSessions))
            loop: while true {
                switch sqlite3_step(statement) {
                case SQLITE_ROW:
                    if let id = LiveSQLiteReader.text(statement, 0), seen.insert(id).inserted { ids.append(id) }
                case SQLITE_DONE:
                    break loop
                default:
                    throw LiveSQLiteReader.ReadError.statement
                }
            }
        }
        return Array(ids.prefix(maxSessions))
    }

    // MARK: - Rows

    struct SessionRow {
        let id: String
        let parentID: String?
        let directory: String?
        let title: String?
        let createdAt: Int64?
        let updatedAt: Int64?
        let modelJSON: String?
    }

    /// The `session_v2` row when there is one, else the `session` row.
    static func sessionRow(_ handle: OpaquePointer, sessionID: String) throws -> SessionRow? {
        for table in ["session_v2", "session"] where hasTable(handle, table) {
            let hasModel = hasColumn(handle, table: table, column: "model")
            let statement = try LiveSQLiteReader.prepare(
                handle,
                "SELECT id, parent_id, directory, title, time_created, time_updated\(hasModel ? ", model" : "") "
                    + "FROM \(table) WHERE id = ?1"
            )
            defer { sqlite3_finalize(statement) }
            DevinSessionAdapter.bind(statement, 1, sessionID)
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                return SessionRow(
                    id: LiveSQLiteReader.text(statement, 0) ?? sessionID,
                    parentID: SessionParsing.string(LiveSQLiteReader.text(statement, 1)),
                    directory: SessionParsing.string(LiveSQLiteReader.text(statement, 2)),
                    title: SessionParsing.string(LiveSQLiteReader.text(statement, 3)),
                    createdAt: DevinSessionAdapter.int64(statement, 4),
                    updatedAt: DevinSessionAdapter.int64(statement, 5),
                    modelJSON: hasModel ? LiveSQLiteReader.text(statement, 6) : nil
                )
            case SQLITE_DONE:
                continue
            default:
                throw LiveSQLiteReader.ReadError.statement
            }
        }
        return nil
    }

    static func hasColumn(_ handle: OpaquePointer, table: String, column: String) -> Bool {
        guard let statement = try? LiveSQLiteReader.prepare(handle, "PRAGMA table_info(\(table))") else {
            return false
        }
        defer { sqlite3_finalize(statement) }
        while sqlite3_step(statement) == SQLITE_ROW {
            if LiveSQLiteReader.text(statement, 1) == column { return true }
        }
        return false
    }

    // MARK: - Messages

    /// One message, either generation, reduced to what this package reads.
    struct Message {
        let id: String
        let role: String
        let createdAt: Date?
        let model: String?
        let modelProvider: String?
        let tokens: [String: Any]?
        /// Transcript-ready pieces in order.
        let pieces: [(SessionRole, String)]
        let bytes: Int
    }

    /// Whether the session's messages live in `session_message`.
    static func usesV2Messages(_ handle: OpaquePointer, sessionID: String) -> Bool {
        guard hasTable(handle, "session_message"),
              let statement = try? LiveSQLiteReader.prepare(
                handle, "SELECT 1 FROM session_message WHERE session_id = ?1 LIMIT 1"
              )
        else { return false }
        defer { sqlite3_finalize(statement) }
        DevinSessionAdapter.bind(statement, 1, sessionID)
        return sqlite3_step(statement) == SQLITE_ROW
    }

    /// The session's messages in conversation order, decoding parts only
    /// when `withParts`. Bounded by message count and decoded bytes; the
    /// second value says the bound was hit.
    static func messages(
        _ handle: OpaquePointer, sessionID: String, withParts: Bool, order: String = "ASC", limit: Int = maxMessages,
        byteBudget: Int = maxTranscriptBytes
    ) throws -> (messages: [Message], cut: Bool) {
        if usesV2Messages(handle, sessionID: sessionID) {
            return try v2Messages(handle, sessionID: sessionID, order: order, limit: limit)
        }
        guard hasTable(handle, "message") else { return ([], false) }
        let statement = try LiveSQLiteReader.prepare(
            handle,
            "SELECT id, data FROM message WHERE session_id = ?1 ORDER BY time_created \(order), id \(order) LIMIT ?2"
        )
        defer { sqlite3_finalize(statement) }
        DevinSessionAdapter.bind(statement, 1, sessionID)
        sqlite3_bind_int64(statement, 2, Int64(limit + 1))
        let partLookup = withParts && hasTable(handle, "part") ? try PartLookup(handle) : nil

        var out: [Message] = []
        var budget = byteBudget
        var cut = false
        loop: while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                guard out.count < limit, budget > 0 else { cut = true; break loop }
                guard let id = LiveSQLiteReader.text(statement, 0),
                      let (object, length) = jsonColumn(statement, 1)
                else { continue }
                budget -= length
                let role = SessionParsing.string(object["role"]) ?? ""
                var pieces: [(SessionRole, String)] = []
                var partsCut = false
                if let partLookup {
                    // The lookup stops collecting before the remaining budget
                    // is spent, so one message's parts cannot overrun it.
                    let lookup = try partLookup.parts(messageID: id, budget: max(0, budget))
                    budget -= lookup.bytes
                    partsCut = lookup.truncated
                    pieces = lookup.parts.flatMap { v1Pieces(role: role, part: $0) }
                }
                let time = object["time"] as? [String: Any]
                out.append(Message(
                    id: id,
                    role: role,
                    createdAt: SessionParsing.date(time?["completed"]) ?? SessionParsing.date(time?["created"]),
                    model: SessionParsing.firstString(object["modelID"], (object["model"] as? [String: Any])?["modelID"]),
                    modelProvider: SessionParsing.firstString(object["providerID"], (object["model"] as? [String: Any])?["providerID"]),
                    tokens: object["tokens"] as? [String: Any],
                    pieces: pieces,
                    bytes: length
                ))
                if partsCut { cut = true; break loop }
            case SQLITE_DONE:
                break loop
            default:
                throw LiveSQLiteReader.ReadError.statement
            }
        }
        return (out, cut)
    }

    static func v2Messages(
        _ handle: OpaquePointer, sessionID: String, order: String, limit: Int
    ) throws -> (messages: [Message], cut: Bool) {
        let statement = try LiveSQLiteReader.prepare(
            handle,
            "SELECT id, type, data FROM session_message WHERE session_id = ?1 "
                + "AND type IN ('user', 'assistant') ORDER BY seq \(order) LIMIT ?2"
        )
        defer { sqlite3_finalize(statement) }
        DevinSessionAdapter.bind(statement, 1, sessionID)
        sqlite3_bind_int64(statement, 2, Int64(limit + 1))
        var out: [Message] = []
        var budget = maxTranscriptBytes
        var cut = false
        loop: while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                guard out.count < limit, budget > 0 else { cut = true; break loop }
                guard let id = LiveSQLiteReader.text(statement, 0),
                      let type = LiveSQLiteReader.text(statement, 1),
                      let (object, length) = jsonColumn(statement, 2)
                else { continue }
                budget -= length
                let model = object["model"] as? [String: Any]
                let time = object["time"] as? [String: Any]
                var pieces: [(SessionRole, String)] = []
                if type == "user" {
                    if let text = SessionParsing.string(object["text"]) { pieces.append((.user, text)) }
                } else {
                    for case let part as [String: Any] in (object["content"] as? [Any]) ?? [] {
                        pieces.append(contentsOf: v1Pieces(role: "assistant", part: part))
                    }
                }
                out.append(Message(
                    id: id,
                    role: type,
                    createdAt: SessionParsing.date(time?["completed"]) ?? SessionParsing.date(time?["created"]),
                    model: SessionParsing.string(model?["id"]),
                    modelProvider: SessionParsing.string(model?["providerID"]),
                    tokens: object["tokens"] as? [String: Any],
                    pieces: pieces,
                    bytes: length
                ))
            case SQLITE_DONE:
                break loop
            default:
                throw LiveSQLiteReader.ReadError.statement
            }
        }
        return (out, cut)
    }

    /// A part as transcript pieces: text by the message's role (synthetic
    /// and ignored text dropped — OpenCode puts its own notes there), a tool
    /// as `[Tool: name]` with its input, then its output or error. Reasoning
    /// and bookkeeping parts yield nothing.
    static func v1Pieces(role: String, part: [String: Any]) -> [(SessionRole, String)] {
        switch SessionParsing.string(part["type"]) {
        case "text":
            guard !SessionParsing.bool(part["synthetic"]), !SessionParsing.bool(part["ignored"]),
                  let text = SessionParsing.string(part["text"])
            else { return [] }
            return [(role == "user" ? .user : .assistant, text)]
        case "tool":
            let name = SessionParsing.firstString(part["tool"], part["name"]) ?? "tool"
            let state = part["state"] as? [String: Any]
            var out: [(SessionRole, String)] = [(.tool, callText(name: name, input: state?["input"]))]
            var results: [String] = []
            if let output = SessionParsing.string(state?["output"]) { results.append(output) }
            for case let item as [String: Any] in (state?["content"] as? [Any]) ?? [] {
                if SessionParsing.string(item["type"]) == "text", let text = SessionParsing.string(item["text"]) {
                    results.append(text)
                }
            }
            if results.isEmpty, let error = SessionParsing.string(state?["error"]) { results.append(error) }
            for result in results {
                out.append((.tool, SessionParsing.truncate(result, limit: maxToolTextCharacters)))
            }
            return out
        default:
            return []
        }
    }

    static func callText(name: String, input: Any?) -> String {
        var arguments: String?
        if let text = input as? String {
            arguments = SessionParsing.string(text)
        } else if let input, JSONSerialization.isValidJSONObject(input),
                  let data = try? JSONSerialization.data(withJSONObject: input, options: [.sortedKeys]) {
            let text = String(decoding: data, as: UTF8.self)
            arguments = text == "{}" ? nil : text
        }
        guard let arguments else { return "[Tool: \(name)]" }
        return "[Tool: \(name)]\n\(SessionParsing.truncate(arguments, limit: maxToolTextCharacters))"
    }

    /// A TEXT or BLOB JSON column as an object, bounded.
    static func jsonColumn(_ statement: OpaquePointer, _ column: Int32) -> ([String: Any], Int)? {
        let length = Int(sqlite3_column_bytes(statement, column))
        guard length > 0, length <= LiveSQLiteReader.maxBlobBytes,
              let raw = sqlite3_column_blob(statement, column)
        else { return nil }
        guard let object = SessionParsing.json(Data(bytes: raw, count: length)) else { return nil }
        return (object, length)
    }

    final class PartLookup {
        private let statement: OpaquePointer

        init(_ handle: OpaquePointer) throws {
            statement = try LiveSQLiteReader.prepare(
                handle, "SELECT data FROM part WHERE message_id = ?1 ORDER BY id LIMIT ?2"
            )
        }

        deinit { sqlite3_finalize(statement) }

        /// A message's parts, decoded until the next one would take more
        /// than `budget` bytes; `truncated` says parts were left unread.
        func parts(
            messageID: String, budget: Int = .max
        ) throws -> (parts: [[String: Any]], bytes: Int, truncated: Bool) {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
            DevinSessionAdapter.bind(statement, 1, messageID)
            sqlite3_bind_int64(statement, 2, Int64(OpenCodeSessionAdapter.maxParts))
            var out: [[String: Any]] = []
            var bytes = 0
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_ROW:
                    // Checked on the column's size, before it is decoded.
                    let size = Int(sqlite3_column_bytes(statement, 0))
                    if size > budget - bytes {
                        return (out, bytes, true)
                    }
                    if let (object, length) = OpenCodeSessionAdapter.jsonColumn(statement, 0) {
                        out.append(object)
                        bytes += length
                    }
                case SQLITE_DONE:
                    return (out, bytes, false)
                default:
                    throw LiveSQLiteReader.ReadError.statement
                }
            }
        }
    }

    // MARK: - Change fingerprint

    /// Per session: its `time_updated`, plus a stable hash of its message
    /// and part counts and newest update stamps, so a turn in one
    /// conversation re-reads that one only.
    public func changeFingerprint(fileURL: URL) -> SessionChangeFingerprint? {
        guard let (database, sessionID) = Self.locate(fileURL), Self.isRegularFile(database) else { return nil }
        let probe = LiveSQLiteReader.read(at: database, snapshotFallback: false) { handle in
            try Self.fingerprint(handle, sessionID: sessionID)
        }
        return probe ?? nil
    }

    static func fingerprint(_ handle: OpaquePointer, sessionID: String) throws -> SessionChangeFingerprint? {
        guard let row = try sessionRow(handle, sessionID: sessionID) else { return nil }
        var marker = [row.title ?? "", row.parentID ?? "", row.directory ?? "", String(row.updatedAt ?? 0)]
        for table in ["message", "part", "session_message"] where hasTable(handle, table) {
            let statement = try LiveSQLiteReader.prepare(
                handle, "SELECT COUNT(*), COALESCE(MAX(time_updated), 0) FROM \(table) WHERE session_id = ?1"
            )
            defer { sqlite3_finalize(statement) }
            DevinSessionAdapter.bind(statement, 1, sessionID)
            guard sqlite3_step(statement) == SQLITE_ROW else { throw LiveSQLiteReader.ReadError.statement }
            marker.append(String(sqlite3_column_int64(statement, 0)))
            marker.append(String(sqlite3_column_int64(statement, 1)))
        }
        let updated = min(max(row.updatedAt ?? 0, 0), Int64.max / 1_000_000)
        return SessionChangeFingerprint(
            mtimeNanos: updated * 1_000_000,
            size: Int64(bitPattern: DevinSessionAdapter.fnv1a64(marker.joined(separator: "\u{1F}")))
        )
    }

    /// Whether the session row is still in the database (index pruning).
    static func sessionExists(_ handle: OpaquePointer, sessionID: String) throws -> Bool {
        try sessionRow(handle, sessionID: sessionID) != nil
    }

    // MARK: - Metadata

    public func extractMetadata(fileURL: URL) throws -> SessionSummary {
        guard let (database, sessionID) = Self.locate(fileURL) else {
            throw SessionParseError.invalidFormat("\(fileURL.lastPathComponent): not an OpenCode session locator")
        }
        guard Self.isRegularFile(database) else { throw SessionParseError.unreadable(database.lastPathComponent) }
        struct Head {
            let row: SessionRow
            let firstPrompt: String?
            let lastReply: String?
            let model: String?
            let messageCount: Int
            let bytes: Int64
        }
        let read = LiveSQLiteReader.read(at: database) { handle -> Head? in
            guard let row = try Self.sessionRow(handle, sessionID: sessionID) else { return nil }
            let first = try Self.messages(handle, sessionID: sessionID, withParts: true, limit: Self.headScanMessages)
            let last = try Self.messages(
                handle, sessionID: sessionID, withParts: true, order: "DESC", limit: Self.tailScanMessages
            )
            let prompt = first.messages.lazy.flatMap(\.pieces).first { $0.0 == .user }?.1
            let reply = last.messages.lazy.flatMap { $0.pieces.reversed() }.first { $0.0 == .assistant }?.1
            let model = last.messages.lazy.compactMap { $0.role == "assistant" ? $0.model : nil }.first
            let (count, bytes) = try Self.counts(handle, sessionID: sessionID)
            return Head(row: row, firstPrompt: prompt, lastReply: reply, model: model, messageCount: count, bytes: bytes)
        }
        guard let read else { throw SessionParseError.unreadable(database.lastPathComponent) }
        guard let head = read else {
            throw SessionParseError.invalidFormat("\(database.lastPathComponent): no such session")
        }
        let rowModel = head.row.modelJSON
            .flatMap { $0.data(using: .utf8) }
            .flatMap(SessionParsing.json)
            .flatMap { SessionParsing.firstString($0["id"], $0["modelID"]) }
        return SessionSummary(
            provider: .openCode,
            sessionID: sessionID,
            providerVariant: head.row.parentID.map { SessionSummary.subagentVariant(parentSessionID: $0) },
            harness: .openCode,
            model: head.model ?? rowModel,
            title: SessionParsing.display(
                head.row.title ?? head.firstPrompt.flatMap { HumanPromptText.instruction($0) ?? $0 },
                limit: SessionParsing.titleLimit
            ),
            summary: SessionParsing.display(head.lastReply, limit: SessionParsing.summaryLimit),
            projectDir: head.row.directory,
            createdAt: head.row.createdAt.flatMap { SessionParsing.date(NSNumber(value: $0)) },
            lastActiveAt: head.row.updatedAt.flatMap { SessionParsing.date(NSNumber(value: $0)) },
            sourcePath: fileURL.path,
            sizeBytes: head.bytes,
            messageCount: head.messageCount
        )
    }

    /// User and assistant messages, and the bytes the session's rows occupy.
    static func counts(_ handle: OpaquePointer, sessionID: String) throws -> (Int, Int64) {
        let v2 = usesV2Messages(handle, sessionID: sessionID)
        let table = v2 ? "session_message" : "message"
        guard hasTable(handle, table) else { return (0, 0) }
        let filter = v2 ? " AND type IN ('user', 'assistant')" : ""
        let statement = try LiveSQLiteReader.prepare(
            handle, "SELECT COUNT(*), COALESCE(SUM(length(data)), 0) FROM \(table) WHERE session_id = ?1\(filter)"
        )
        defer { sqlite3_finalize(statement) }
        DevinSessionAdapter.bind(statement, 1, sessionID)
        guard sqlite3_step(statement) == SQLITE_ROW else { throw LiveSQLiteReader.ReadError.statement }
        var bytes = sqlite3_column_int64(statement, 1)
        let count = Int(sqlite3_column_int64(statement, 0))
        if !v2, hasTable(handle, "part") {
            let parts = try LiveSQLiteReader.prepare(
                handle, "SELECT COALESCE(SUM(length(data)), 0) FROM part WHERE session_id = ?1"
            )
            defer { sqlite3_finalize(parts) }
            DevinSessionAdapter.bind(parts, 1, sessionID)
            if sqlite3_step(parts) == SQLITE_ROW { bytes += sqlite3_column_int64(parts, 0) }
        }
        return (count, max(0, bytes))
    }

    // MARK: - Transcript

    public func parseTranscript(fileURL: URL, range: Range<Int>?) throws -> TranscriptDocument {
        guard let (database, sessionID) = Self.locate(fileURL) else {
            throw SessionParseError.invalidFormat("\(fileURL.lastPathComponent): not an OpenCode session locator")
        }
        guard Self.isRegularFile(database) else { throw SessionParseError.unreadable(database.lastPathComponent) }
        let read = LiveSQLiteReader.read(at: database) { handle -> (messages: [Message], cut: Bool)? in
            guard try Self.sessionRow(handle, sessionID: sessionID) != nil else { return nil }
            return try Self.messages(handle, sessionID: sessionID, withParts: true)
        }
        guard let read else { throw SessionParseError.unreadable(database.lastPathComponent) }
        guard let (rows, cut) = read else {
            throw SessionParseError.invalidFormat("\(database.lastPathComponent): no such session")
        }
        var messages: [SessionMessage] = []
        for row in rows {
            for (role, text) in row.pieces {
                messages.append(SessionMessage(seq: messages.count, role: role, text: text, timestamp: row.createdAt))
            }
        }
        let document = SessionTranscriptSlicing.document(messages: messages, range: range)
        guard cut else { return document }
        return TranscriptDocument(messages: document.messages, totalMessageCount: document.totalMessageCount, truncated: true)
    }

    // MARK: - Usage

    /// One record per assistant message that carries `tokens`. OpenCode
    /// counts input without the cache and keeps reasoning apart from output,
    /// which is this package's convention already.
    public func tokenUsage(fileURL: URL) throws -> [SessionTokenUsage] {
        guard let (database, sessionID) = Self.locate(fileURL) else {
            throw SessionParseError.invalidFormat("\(fileURL.lastPathComponent): not an OpenCode session locator")
        }
        guard Self.isRegularFile(database) else { throw SessionParseError.unreadable(database.lastPathComponent) }
        let read = LiveSQLiteReader.read(at: database) { handle in
            try Self.messages(handle, sessionID: sessionID, withParts: false).messages
        }
        guard let read else { throw SessionParseError.unreadable(database.lastPathComponent) }
        return read.compactMap { message in
            guard message.role == "assistant", let tokens = message.tokens else { return nil }
            let cache = tokens["cache"] as? [String: Any]
            return SessionTokenUsage(
                timestamp: message.createdAt,
                model: message.model,
                modelProvider: message.modelProvider,
                inputTokens: SessionParsing.int(tokens["input"]) ?? 0,
                outputTokens: SessionParsing.int(tokens["output"]) ?? 0,
                cacheReadTokens: SessionParsing.int(cache?["read"]) ?? 0,
                cacheWriteTokens: SessionParsing.int(cache?["write"]) ?? 0,
                reasoningTokens: SessionParsing.int(tokens["reasoning"]) ?? 0,
                requestID: message.id
            )
        }
    }

    // MARK: - Deletion

    public func deletionPlan(for summary: SessionSummary, homeDirectory: String) throws -> SessionDeletionPlan {
        throw SessionDeleteError.providerIsReadOnly(.openCode)
    }
}
