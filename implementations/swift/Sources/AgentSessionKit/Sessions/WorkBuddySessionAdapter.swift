import Foundation
import SQLite3

/// Tencent's WorkBuddy desktop agent, its international build WorkBuddy AI,
/// and the CodeBuddy Code CLI — three apps that keep sessions the same way,
/// each in its own folder, listed under one provider and told apart by
/// `providerVariant` (`workbuddy`, `workbuddy-ai`, `codebuddy`):
///
/// ```text
/// ~/.workbuddy/      ~/.workbuddy-ai/      ~/.codebuddy/
///     workbuddy.db                          (WorkBuddy and WorkBuddy AI only)
///     projects/<cwd slug>/<id>.jsonl
///     projects/<cwd slug>/<id>.meta.json    {cwd, createdAt, updatedAt, …}
///     projects/<cwd slug>/<id>/subagents/*.jsonl
/// ```
///
/// **What was verified, and what was not.** The SQLite schema is real:
/// `workbuddy.db` has `sessions(id, cwd, title, custom_title, status,
/// created_at, updated_at, last_activity_at, deleted_at, model, transport,
/// …)` and `session_usage(session_id, used, size, updated_at,
/// credit_json)`. Both tables were **empty** on the only machines examined,
/// and `projects/` did not exist there, so everything about row *contents*
/// and about the JSONL lines is taken from the schema's column names and
/// from a reference reader, not from real data:
///
/// - `sessions` rows are listed (title: `custom_title`, then `title`;
///   `deleted_at` > 0 is a deleted session and is skipped). A row has no
///   transcript in that database; its transcript throws
///   `SessionParseError.unsupportedVersion` saying so. `session_usage`
///   looks like a context-window gauge (`used` of `size`), not billed
///   tokens, so it is **not** reported as token usage.
/// - A `projects/**/<id>.jsonl` log (unverified) is OpenAI Agents SDK items,
///   one per line: `{type: "message", role, content (string or
///   [{type: "input_text" | "output_text" | "text", text}])}`,
///   `{type: "function_call", name, callId, arguments}`,
///   `{type: "function_call_result", callId, output}`, `{type: "reasoning"}`,
///   `{type: "ai-title", aiTitle}`, `{type: "custom-title", customTitle}`,
///   each with `cwd`, `sessionId`, and a millisecond `timestamp`, and
///   `providerData {messageId, model, requestModelId, usage {inputTokens,
///   outputTokens, inputTokensDetails[{cached_tokens}], cacheCreationTokens}
///   | {input_tokens, output_tokens, …}}`. Input there includes cached
///   tokens; output includes reasoning. Several lines of one reply can
///   carry the same `messageId`; the last one stands for the reply.
///
/// When a session id has both a log and a database row, the log is listed
/// (it has the transcript) and the row skipped. A folder that is a symlink
/// (WorkBuddy AI's pointing at WorkBuddy's, say) is not followed, so a store
/// is never listed twice. A sub-agent's log belongs to its parent and is not
/// listed.
///
/// Read-only, no resume: these are desktop apps that own their stores, and
/// none publishes a command that reopens a session by id.
public struct WorkBuddySessionAdapter: SessionProviderAdapter, SessionUsageReporting {
    public let provider: SessionProvider = .workBuddy

    public init() {}

    public static let workBuddyVariant = "workbuddy"
    public static let workBuddyAIVariant = "workbuddy-ai"
    public static let codeBuddyVariant = "codebuddy"

    static let folders: [(directory: String, variant: String, harness: Harness)] = [
        (".workbuddy", workBuddyVariant, .workBuddy),
        (".workbuddy-ai", workBuddyAIVariant, .workBuddy),
        (".codebuddy", codeBuddyVariant, .codeBuddy)
    ]
    static let databaseFileName = "workbuddy.db"
    static let projectsDirectory = "projects"

    // MARK: - Limits

    static let maxSessions = 10_000
    static let maxLogs = 50_000
    static let headLineCount = 40
    static let headByteBudget = 1 << 20
    static let tailLineCount = 40
    static let maxMetaBytes: Int64 = 1 << 20
    static let maxToolTextCharacters = 4_000

    public func roots(homeDirectory: String) -> [URL] {
        let home = URL(fileURLWithPath: homeDirectory)
        return Self.folders.map { home.appendingPathComponent($0.directory, isDirectory: true) }
    }

    static func folder(for url: URL) -> (variant: String, harness: Harness)? {
        let components = url.standardizedFileURL.pathComponents
        for folder in folders {
            if let index = components.lastIndex(of: folder.directory), index < components.count - 1 {
                return (folder.variant, folder.harness)
            }
        }
        return nil
    }

    static func isDirectory(_ url: URL) -> Bool {
        SessionParsing.isRealDirectory(url)
    }

    /// A regular file reached without a link at any level from its app
    /// folder (`~/.workbuddy`, `~/.workbuddy-ai`, `~/.codebuddy`) down (see
    /// `SessionPathGuard`).
    static func isRegularFile(_ url: URL) -> Bool {
        let components = url.standardizedFileURL.pathComponents
        guard let folder = folders.last(where: { components.contains($0.directory) }) else { return false }
        return SessionPathGuard.isUnlinked(url, belowAnchor: [folder.directory])
    }

    // MARK: - Discovery

    public func discoverSessionFiles(homeDirectory: String) -> [URL] {
        var out: [URL] = []
        for root in roots(homeDirectory: homeDirectory) where Self.isDirectory(root) {
            let logs = Self.logs(in: root)
            out.append(contentsOf: logs)
            let logIDs = Self.sessionIDs(ofLogs: logs)
            let database = root.appendingPathComponent(Self.databaseFileName)
            guard Self.isRegularFile(database) else { continue }
            let ids = LiveSQLiteReader.read(at: database) { try Self.sessionIDs($0) } ?? []
            for id in ids where DevinSessionAdapter.isUsableSessionID(id) && !logIDs.contains(id) {
                out.append(database.appendingPathComponent(id, isDirectory: false))
            }
        }
        return out
    }

    /// The session logs discovery lists under one app folder.
    static func logs(in root: URL) -> [URL] {
        let projects = root.appendingPathComponent(projectsDirectory, isDirectory: true)
        guard isDirectory(projects) else { return [] }
        let logs = SessionParsing.collectFiles(under: projects) { url in
            url.pathExtension == "jsonl" && !url.pathComponents.contains("subagents")
        }
        return Array(logs.prefix(maxLogs))
    }

    static func sessionIDs(ofLogs logs: [URL]) -> Set<String> {
        Set(logs.map { $0.deletingPathExtension().lastPathComponent })
    }

    /// Ids of the database rows beside `database` that a log for the same
    /// session replaces: discovery lists the log and skips the row, so the
    /// index treats the row as superseded and prunes it.
    static func sessionIDsSupersededByLogs(database: URL) -> Set<String> {
        let root = database.deletingLastPathComponent()
        guard isDirectory(root) else { return [] }
        return sessionIDs(ofLogs: logs(in: root))
    }

    static func locate(_ url: URL) -> (database: URL, sessionID: String)? {
        let database = url.deletingLastPathComponent()
        let sessionID = url.lastPathComponent
        guard database.lastPathComponent == databaseFileName,
              DevinSessionAdapter.isUsableSessionID(sessionID)
        else { return nil }
        return (database, sessionID)
    }

    // MARK: - The database

    struct Row {
        let id: String
        let cwd: String?
        let title: String?
        let createdAt: Int64?
        let lastActiveAt: Int64?
        let model: String?
        let deleted: Bool
    }

    static func sessionIDs(_ handle: OpaquePointer) throws -> [String] {
        guard OpenCodeSessionAdapter.hasTable(handle, "sessions") else { return [] }
        let deleted = OpenCodeSessionAdapter.hasColumn(handle, table: "sessions", column: "deleted_at")
            ? " WHERE deleted_at IS NULL OR deleted_at <= 0" : ""
        let statement = try LiveSQLiteReader.prepare(
            handle, "SELECT id FROM sessions\(deleted) ORDER BY updated_at DESC, id LIMIT ?1"
        )
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, Int64(maxSessions))
        var ids: [String] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                if let id = LiveSQLiteReader.text(statement, 0) { ids.append(id) }
            case SQLITE_DONE:
                return ids
            default:
                throw LiveSQLiteReader.ReadError.statement
            }
        }
    }

    /// The row, read column by column so a build missing an optional column
    /// still lists.
    static func row(_ handle: OpaquePointer, sessionID: String) throws -> Row? {
        guard OpenCodeSessionAdapter.hasTable(handle, "sessions") else { return nil }
        let wanted = ["cwd", "title", "custom_title", "created_at", "updated_at", "last_activity_at",
                      "model", "deleted_at"]
        let present = wanted.filter { OpenCodeSessionAdapter.hasColumn(handle, table: "sessions", column: $0) }
        let columns = (["id"] + present).joined(separator: ", ")
        let statement = try LiveSQLiteReader.prepare(handle, "SELECT \(columns) FROM sessions WHERE id = ?1")
        defer { sqlite3_finalize(statement) }
        DevinSessionAdapter.bind(statement, 1, sessionID)
        switch sqlite3_step(statement) {
        case SQLITE_ROW:
            func text(_ name: String) -> String? {
                guard let index = present.firstIndex(of: name) else { return nil }
                return SessionParsing.string(LiveSQLiteReader.text(statement, Int32(index + 1)))
            }
            func int(_ name: String) -> Int64? {
                guard let index = present.firstIndex(of: name) else { return nil }
                return DevinSessionAdapter.int64(statement, Int32(index + 1))
            }
            return Row(
                id: LiveSQLiteReader.text(statement, 0) ?? sessionID,
                cwd: text("cwd"),
                title: text("custom_title") ?? text("title"),
                createdAt: int("created_at"),
                lastActiveAt: int("last_activity_at") ?? int("updated_at"),
                model: text("model"),
                deleted: (int("deleted_at") ?? 0) > 0
            )
        case SQLITE_DONE:
            return nil
        default:
            throw LiveSQLiteReader.ReadError.statement
        }
    }

    // MARK: - Change fingerprint

    public func changeFingerprint(fileURL: URL) -> SessionChangeFingerprint? {
        guard let (database, sessionID) = Self.locate(fileURL) else {
            return SessionChangeFingerprint.file(at: fileURL)?.folding(
                SessionChangeFingerprint.file(at: Self.metaURL(forLog: fileURL))
            )
        }
        guard Self.isRegularFile(database) else { return nil }
        let probe = LiveSQLiteReader.read(at: database, snapshotFallback: false) { handle -> SessionChangeFingerprint? in
            guard let row = try Self.row(handle, sessionID: sessionID) else { return nil }
            let marker = [row.title ?? "", row.cwd ?? "", row.model ?? "", String(row.deleted)].joined(separator: "\u{1F}")
            let stamp = min(max(row.lastActiveAt ?? 0, 0), Int64.max / 1_000_000)
            return SessionChangeFingerprint(
                mtimeNanos: stamp * 1_000_000, size: Int64(bitPattern: DevinSessionAdapter.fnv1a64(marker))
            )
        }
        return probe ?? nil
    }

    static func sessionIsListed(_ handle: OpaquePointer, sessionID: String) throws -> Bool {
        guard let row = try row(handle, sessionID: sessionID) else { return false }
        return !row.deleted
    }

    // MARK: - Metadata

    public func extractMetadata(fileURL: URL) throws -> SessionSummary {
        guard let folder = Self.folder(for: fileURL) else {
            throw SessionParseError.invalidFormat("\(fileURL.lastPathComponent): not under a WorkBuddy folder")
        }
        if let (database, sessionID) = Self.locate(fileURL) {
            return try databaseSummary(database: database, sessionID: sessionID, fileURL: fileURL, folder: folder)
        }
        return try logSummary(fileURL: fileURL, folder: folder)
    }

    private func databaseSummary(
        database: URL, sessionID: String, fileURL: URL, folder: (variant: String, harness: Harness)
    ) throws -> SessionSummary {
        guard Self.isRegularFile(database) else { throw SessionParseError.unreadable(database.lastPathComponent) }
        let read = LiveSQLiteReader.read(at: database) { try Self.row($0, sessionID: sessionID) }
        guard let read else { throw SessionParseError.unreadable(database.lastPathComponent) }
        guard let row = read, !row.deleted else {
            throw SessionParseError.invalidFormat("\(database.lastPathComponent): no such session")
        }
        return SessionSummary(
            provider: .workBuddy,
            sessionID: sessionID,
            providerVariant: folder.variant,
            harness: folder.harness,
            model: row.model,
            title: SessionParsing.display(row.title, limit: SessionParsing.titleLimit),
            projectDir: row.cwd,
            createdAt: row.createdAt.flatMap { SessionParsing.date(NSNumber(value: $0)) },
            lastActiveAt: row.lastActiveAt.flatMap { SessionParsing.date(NSNumber(value: $0)) },
            sourcePath: fileURL.path,
            sizeBytes: 0
        )
    }

    static func metaURL(forLog url: URL) -> URL {
        url.deletingPathExtension().appendingPathExtension("meta.json")
    }

    private func logSummary(fileURL: URL, folder: (variant: String, harness: Harness)) throws -> SessionSummary {
        guard fileURL.pathExtension == "jsonl", Self.isRegularFile(fileURL) else {
            throw SessionParseError.invalidFormat("\(fileURL.lastPathComponent): not a WorkBuddy log")
        }
        let sessionID = fileURL.deletingPathExtension().lastPathComponent
        let metaURL = Self.metaURL(forLog: fileURL)
        let meta = Self.isRegularFile(metaURL) && SessionParsing.fileSize(metaURL) <= Self.maxMetaBytes
            ? SessionParsing.jsonObject(at: metaURL) : nil

        var cwd = SessionParsing.string(meta?["cwd"])
        var firstPrompt: String?
        var firstStamp: Date?
        var aiTitle: String?
        var customTitle: String?
        var model: String?
        var sawItem = false
        for line in JSONLHeadTail.headLines(url: fileURL, count: Self.headLineCount, maxBytes: Self.headByteBudget) {
            guard let object = SessionParsing.json(line), SessionParsing.string(object["type"]) != nil else { continue }
            sawItem = true
            if firstStamp == nil { firstStamp = SessionParsing.date(object["timestamp"]) }
            if cwd == nil { cwd = SessionParsing.string(object["cwd"]) }
            Self.absorbTitle(object, ai: &aiTitle, custom: &customTitle)
            if firstPrompt == nil, SessionParsing.string(object["type"]) == "message",
               SessionParsing.string(object["role"]) == "user" {
                firstPrompt = Self.typedText(object["content"]).first
            }
        }
        var lastReply: String?
        var lastStamp: Date?
        for line in JSONLHeadTail.tailLines(url: fileURL, count: Self.tailLineCount).reversed() {
            guard let object = SessionParsing.json(line), SessionParsing.string(object["type"]) != nil else { continue }
            sawItem = true
            if lastStamp == nil { lastStamp = SessionParsing.date(object["timestamp"]) }
            if customTitle == nil, SessionParsing.string(object["type"]) == "custom-title" {
                customTitle = SessionParsing.string(object["customTitle"])
            }
            if aiTitle == nil, SessionParsing.string(object["type"]) == "ai-title" {
                aiTitle = SessionParsing.string(object["aiTitle"])
            }
            let providerData = object["providerData"] as? [String: Any]
            if model == nil { model = SessionParsing.firstString(providerData?["model"], providerData?["requestModelId"]) }
            if lastReply == nil, SessionParsing.string(object["type"]) == "message",
               SessionParsing.string(object["role"]) == "assistant" {
                lastReply = Self.texts(object["content"]).last
            }
        }
        let size = SessionParsing.fileSize(fileURL)
        guard sawItem || size == 0 else {
            throw SessionParseError.invalidFormat("\(fileURL.lastPathComponent): no WorkBuddy items")
        }
        return SessionSummary(
            provider: .workBuddy,
            sessionID: sessionID,
            providerVariant: folder.variant,
            harness: folder.harness,
            model: model,
            title: SessionParsing.display(customTitle ?? aiTitle ?? firstPrompt, limit: SessionParsing.titleLimit),
            summary: SessionParsing.display(lastReply, limit: SessionParsing.summaryLimit),
            projectDir: cwd,
            createdAt: firstStamp ?? SessionParsing.date(meta?["createdAt"]) ?? SessionParsing.creationDate(fileURL),
            lastActiveAt: [lastStamp, SessionParsing.modificationDate(fileURL)].compactMap { $0 }.max(),
            sourcePath: fileURL.path,
            sizeBytes: size
        )
    }

    static func absorbTitle(_ object: [String: Any], ai: inout String?, custom: inout String?) {
        switch SessionParsing.string(object["type"]) {
        case "ai-title": ai = SessionParsing.string(object["aiTitle"]) ?? ai
        case "custom-title": custom = SessionParsing.string(object["customTitle"]) ?? custom
        default: break
        }
    }

    /// A message's text blocks (or its string), in order.
    static func texts(_ content: Any?) -> [String] {
        if let text = SessionParsing.string(content as? String) { return [text] }
        guard let blocks = content as? [[String: Any]] else { return [] }
        return blocks.compactMap { block in
            guard let type = SessionParsing.string(block["type"]),
                  ["input_text", "output_text", "text"].contains(type)
            else { return nil }
            return SessionParsing.string(block["text"])
        }
    }

    /// What a person typed in a user message: each block's `<user_query>`
    /// when it has one, else a block that is not WorkBuddy's own context
    /// (`<system-reminder>…`, `@scene:…`).
    static func typedText(_ content: Any?) -> [String] {
        texts(content).compactMap { text in
            if let query = userQuery(in: text) { return query }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("<") || isSceneTag(trimmed) { return nil }
            return SessionParsing.string(trimmed)
        }
    }

    static func userQuery(in text: String) -> String? {
        var out: [String] = []
        var rest = text[...]
        while let open = rest.range(of: "<user_query>"),
              let close = rest.range(of: "</user_query>", range: open.upperBound..<rest.endIndex) {
            if let query = SessionParsing.string(String(rest[open.upperBound..<close.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)) {
                out.append(query)
            }
            rest = rest[close.upperBound...]
        }
        return out.isEmpty ? nil : out.joined(separator: "\n")
    }

    /// `@scene:name` and the like: one token, `@word:` prefixed.
    static func isSceneTag(_ text: String) -> Bool {
        guard text.hasPrefix("@"), !text.contains(where: \.isWhitespace), let colon = text.firstIndex(of: ":")
        else { return false }
        return text[text.index(after: text.startIndex)..<colon].allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }
    }

    // MARK: - Transcript

    public func parseTranscript(fileURL: URL, range: Range<Int>?) throws -> TranscriptDocument {
        if Self.locate(fileURL) != nil {
            throw SessionParseError.unsupportedVersion(
                "WorkBuddy keeps no transcript for this session in its local database"
            )
        }
        guard Self.folder(for: fileURL) != nil, fileURL.pathExtension == "jsonl", Self.isRegularFile(fileURL) else {
            throw SessionParseError.unreadable(fileURL.lastPathComponent)
        }
        var messages: [SessionMessage] = []
        var names: [String: String] = [:]
        func append(_ role: SessionRole, _ text: String?, _ time: Date?) {
            guard let text, !text.isEmpty else { return }
            messages.append(SessionMessage(seq: messages.count, role: role, text: text, timestamp: time))
        }
        let completed = JSONLLineScanner.forEachLine(in: fileURL) { line in
            guard let object = SessionParsing.json(line) else { return }
            let time = SessionParsing.date(object["timestamp"])
            switch SessionParsing.string(object["type"]) {
            case "message":
                switch SessionParsing.string(object["role"]) {
                case "user":
                    for text in Self.typedText(object["content"]) { append(.user, text, time) }
                case "assistant":
                    for text in Self.texts(object["content"]) { append(.assistant, text, time) }
                default:
                    break
                }
            case "function_call":
                let name = SessionParsing.string(object["name"]) ?? "tool"
                if let call = SessionParsing.string(object["callId"]) { names[call] = name }
                append(.tool, OpenCodeSessionAdapter.callText(name: name, input: object["arguments"]), time)
            case "function_call_result":
                let output = object["output"]
                let text = SessionParsing.string((output as? [String: Any])?["text"])
                    ?? SessionParsing.string(SessionParsing.extractText(output))
                append(.tool, text.map { SessionParsing.truncate($0, limit: Self.maxToolTextCharacters) }, time)
            default:
                break
            }
        }
        guard completed else { throw SessionParseError.unreadable(fileURL.lastPathComponent) }
        return SessionTranscriptSlicing.document(messages: messages, range: range)
    }

    // MARK: - Usage

    /// Per reply, from a log's `providerData.usage` (unverified against real
    /// data). The database's `session_usage` is a context gauge, not billed
    /// tokens, so a database row answers `[]`.
    public func tokenUsage(fileURL: URL) throws -> [SessionTokenUsage] {
        guard Self.locate(fileURL) == nil else { return [] }
        guard fileURL.pathExtension == "jsonl", Self.isRegularFile(fileURL) else {
            throw SessionParseError.unreadable(fileURL.lastPathComponent)
        }
        var records: [SessionTokenUsage] = []
        var indexByMessage: [String: Int] = [:]
        // A reply's model, by its `messageId`. A usage with no model of its
        // own takes one only from another line of the same reply — never from
        // an earlier reply, which may have used a different model and would
        // be priced as one.
        var modelByMessage: [String: String] = [:]
        let completed = JSONLLineScanner.forEachLine(in: fileURL) { line in
            guard let object = SessionParsing.json(line),
                  let providerData = object["providerData"] as? [String: Any]
            else { return }
            let model = SessionParsing.firstString(providerData["model"], providerData["requestModelId"])
            let messageID = SessionParsing.string(providerData["messageId"])
            if let model, let messageID {
                modelByMessage[messageID] = modelByMessage[messageID] ?? model
                // A model named after the usage line of the same reply.
                if let index = indexByMessage[messageID], records[index].model == nil {
                    records[index] = records[index].withModel(model)
                }
            }
            guard let usage = providerData["usage"] as? [String: Any] else { return }
            let input = SessionParsing.int(usage["inputTokens"]) ?? SessionParsing.int(usage["input_tokens"]) ?? 0
            let output = SessionParsing.int(usage["outputTokens"]) ?? SessionParsing.int(usage["output_tokens"]) ?? 0
            let cached = Self.sum(usage["inputTokensDetails"], "cached_tokens")
                + Self.sum(usage["input_tokens_details"], "cached_tokens")
            let written = SessionParsing.int(usage["cacheCreationTokens"])
                ?? SessionParsing.int(usage["cache_creation_input_tokens"]) ?? 0
            let record = SessionTokenUsage(
                timestamp: SessionParsing.date(object["timestamp"]),
                model: model ?? messageID.flatMap { modelByMessage[$0] },
                inputTokens: max(0, input - cached - written),
                outputTokens: output,
                cacheReadTokens: cached,
                cacheWriteTokens: written,
                requestID: messageID
            )
            // Another line of the same reply stands for the whole reply.
            if let messageID, let index = indexByMessage[messageID] {
                records[index] = record
            } else {
                if let messageID { indexByMessage[messageID] = records.count }
                records.append(record)
            }
        }
        guard completed else { throw SessionParseError.unreadable(fileURL.lastPathComponent) }
        return records
    }

    static func sum(_ details: Any?, _ key: String) -> Int {
        if let one = details as? [String: Any] { return SessionParsing.int(one[key]) ?? 0 }
        guard let list = details as? [[String: Any]] else { return 0 }
        return list.reduce(0) { $0 + (SessionParsing.int($1[key]) ?? 0) }
    }

    // MARK: - Deletion

    public func deletionPlan(for summary: SessionSummary, homeDirectory: String) throws -> SessionDeletionPlan {
        throw SessionDeleteError.providerIsReadOnly(.workBuddy)
    }
}
