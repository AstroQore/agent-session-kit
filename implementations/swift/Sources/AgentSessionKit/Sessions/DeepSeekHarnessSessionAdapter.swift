import Foundation

/// DeepSeek Harness sessions — the `dsh` CLI and the DeepSeek Harness
/// desktop app, which runs the same runtime — one directory per session:
///
/// ```text
/// ~/.dsh/sessions/<encoded cwd>/<session id>/
///     session.lock                     present while (and after) dsh holds it
///     session.jsonl[.zstd]             format 0
///     session.v<N>.jsonl[.zstd]        format N (4 seen); the newest is the session
/// ```
///
/// The session id is `session-<uuid>` and the directory is named after it.
/// When dsh carries a session over to a newer format it writes
/// `session.v<N>.jsonl.zstd` beside the old file and leaves the old one
/// behind, so only the highest-numbered file is read. A `.zstd` file is a
/// sequence of zstd frames appended a batch at a time; a frame still being
/// written at the end is tolerated (the lines before it are read).
///
/// Line one is the header: `{type: "session", version, id, cwd, createdAt
/// (ms), delegationDepth, parentSession?, isSeeded?, seedLength?,
/// agentPreset}`. Every other line is an event `{type, seq, time (ms),
/// data}`; packed rows of a streamed reply carry `seq0`/`time0` instead and
/// are skipped. The events read here:
///
/// - `user/message` — `data {id, role, content[{type: "text", text}],
///   source {kind}}`. Only `source.kind == "user"` is a person typing;
///   `runtime-context`, `skill-catalog`, `agent-instructions`,
///   `time-context`, `plugin`, `model-selection`, … are injected.
/// - `assistant/message` — `data.message {content[{type: "text" |
///   "reasoning" | "tool-call", name, arguments}], source {model, provider,
///   replayState.response {model, provider, responseId}}}` and `data.usage
///   {inputTokens, outputTokens, cacheReadTokens, cacheWriteTokens,
///   totalTokens}`. Input excludes the cache; output includes reasoning.
/// - `tool/result` — `data.message {content[{type: "text"} |
///   {type: "tool-result", content[], isError}]}`.
/// - `session/title` — `data.title`; the newest wins.
/// - `session/end-seed` — ends the events a fork inherited.
///
/// **Forks and delegations.** A fork (`isSeeded`) starts with a copy of its
/// source's events: from format 2 on, those up to a `session/end-seed` whose
/// `data.inherited` is true; before format 2, the first `seedLength` by
/// `seq`. They are the source's, so they are dropped here — not shown, not
/// counted, not billed twice. A delegated sub-agent's header carries
/// `parentSession` with `delegationDepth > 0`; it is listed as
/// `subagent:<parent id>` in `providerVariant`. dsh records no parent for a
/// fork, so a fork is an ordinary row.
///
/// Read-only: a running dsh holds `session.lock` inside the directory and
/// may still append a frame. No resume command: the bundled CLI documents
/// `--resume` only for an optional terminal profile (`dsh tui --resume
/// <session>`, "assuming the tui profile is installed"), so a stock install
/// has no line that reliably reopens a session.
public struct DeepSeekHarnessSessionAdapter: SessionProviderAdapter, SessionUsageReporting {
    public let provider: SessionProvider = .deepSeekHarness

    public init() {}

    static let rootDirectory = ".dsh/sessions"
    static let lockFileName = "session.lock"

    // MARK: - Limits

    static let maxProjects = 10_000
    static let maxSessions = 50_000
    static let headLineCount = 1
    static let headByteBudget = 1 << 20
    /// Lines walked for metadata. A session's title and first prompt are
    /// near the top, but a title event can come late; past this the row
    /// keeps what it found.
    static let maxMetadataLines = 20_000
    /// Decompressed bytes walked for metadata.
    static let maxMetadataBytes: Int64 = 32 * 1024 * 1024
    /// One record longer than this is skipped by a metadata walk as it
    /// streams past, never buffered whole.
    static let maxMetadataLineBytes = 4 * 1024 * 1024
    /// Messages kept in one transcript; the rest is reported as truncated.
    static let maxTranscriptMessages = 20_000
    static let maxToolTextCharacters = 4_000

    public func roots(homeDirectory: String) -> [URL] {
        [URL(fileURLWithPath: homeDirectory).appendingPathComponent(Self.rootDirectory, isDirectory: true)]
    }

    // MARK: - Discovery

    public func discoverSessionFiles(homeDirectory: String) -> [URL] {
        var out: [URL] = []
        for root in roots(homeDirectory: homeDirectory) {
            for project in Self.directories(in: root).prefix(Self.maxProjects) {
                for session in Self.directories(in: project) {
                    guard let file = Self.sessionFile(in: session) else { continue }
                    out.append(file)
                    if out.count >= Self.maxSessions { return out }
                }
            }
        }
        return out
    }

    static func directories(in url: URL) -> [URL] {
        // The directory being listed must not be a link either: a linked
        // `agent-transcripts` (or project, or session) directory would
        // otherwise be followed out of the store.
        guard SessionParsing.isRealDirectory(url) else { return [] }
        guard let children = try? FileManager.default.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        return children.filter { child in
            let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            return values?.isSymbolicLink == false && values?.isDirectory == true
        }
        .sorted { $0.path < $1.path }
    }

    /// A regular file reached without a link at any level from
    /// `~/.dsh/sessions` down (see `SessionPathGuard`).
    static func isRegularFile(_ url: URL) -> Bool {
        SessionPathGuard.isUnlinked(url, belowAnchor: [".dsh", "sessions"])
    }

    /// `session.jsonl` → 0, `session.v4.jsonl.zstd` → 4, anything else → nil.
    static func formatVersion(ofFileName name: String) -> Int? {
        var stem = name
        if stem.hasSuffix(".zstd") { stem.removeLast(".zstd".count) }
        guard stem.hasSuffix(".jsonl") else { return nil }
        stem.removeLast(".jsonl".count)
        if stem == "session" { return 0 }
        guard stem.hasPrefix("session.v") else { return nil }
        let digits = stem.dropFirst("session.v".count)
        guard !digits.isEmpty, digits.count <= 6, digits.allSatisfy(\.isASCII), let value = Int(digits) else {
            return nil
        }
        return value
    }

    /// The newest format's file in a session directory; on a tie between a
    /// plain and a compressed spelling, the one written last.
    static func sessionFile(in directory: URL) -> URL? {
        guard SessionParsing.isRealDirectory(directory) else { return nil }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return nil }
        var best: (url: URL, version: Int, modified: Date)?
        for name in names {
            guard let version = formatVersion(ofFileName: name) else { continue }
            let url = directory.appendingPathComponent(name)
            guard isRegularFile(url) else { continue }
            let modified = SessionParsing.modificationDate(url) ?? .distantPast
            if let current = best,
               version < current.version || (version == current.version && modified <= current.modified) {
                continue
            }
            best = (url, version, modified)
        }
        return best?.url
    }

    // MARK: - Reading

    struct Header {
        let id: String
        let version: Int
        let cwd: String?
        let createdAt: Date?
        let parentSession: String?
        let delegationDepth: Int
        let isSeeded: Bool
        let seedLength: Int64?
    }

    static func header(_ object: [String: Any]) -> Header? {
        guard SessionParsing.string(object["type"]) == "session",
              let id = SessionParsing.string(object["id"])
        else { return nil }
        return Header(
            id: id,
            version: SessionParsing.int(object["version"]) ?? 0,
            cwd: SessionParsing.string(object["cwd"]),
            createdAt: SessionParsing.date(object["createdAt"]),
            parentSession: SessionParsing.string(object["parentSession"]),
            delegationDepth: SessionParsing.int(object["delegationDepth"]) ?? 0,
            isSeeded: SessionParsing.bool(object["isSeeded"]),
            seedLength: (object["seedLength"] as? NSNumber)?.int64Value
        )
    }

    /// Everything one pass over a session file yields. Built by `read`, which
    /// is the only place the fork rule lives, so metadata, transcript, and
    /// usage cannot disagree about which events are the session's own.
    struct Read {
        var header: Header?
        var title: String?
        var firstPrompt: String?
        var lastReply: String?
        var model: String?
        var lastEventAt: Date?
        var messages: [SessionMessage] = []
        var usage: [SessionTokenUsage] = []
        var truncated = false
        var completed = true
        /// Decompressed bytes the walk took from the file.
        var bytesRead: Int64 = 0
    }

    enum Need { case metadata, transcript, usage }

    static func read(
        _ url: URL,
        need: Need,
        metadataByteBudget: Int64 = maxMetadataBytes,
        metadataLineBudget: Int = maxMetadataLineBytes
    ) throws -> Read {
        guard isRegularFile(url), formatVersion(ofFileName: url.lastPathComponent) != nil else {
            throw SessionParseError.invalidFormat("\(url.lastPathComponent): not a dsh session file")
        }
        var result = Read()
        var lines = 0
        var bytes: Int64 = 0
        var headerFailed = false
        // Whether the walk is still inside a fork's inherited prefix. Nothing
        // is gathered there — not a title, a prompt, a reply, a model, or a
        // usage record — so a walk that stops before the prefix ends (a
        // metadata budget spent, a seed still being written) yields an empty
        // row rather than the source session's facts under the fork's id.
        var inSeed = false

        func reset() {
            // A fork's seed ends here: what was gathered so far is its
            // source's. Its title is kept only if the fork named itself.
            result.firstPrompt = nil
            result.lastReply = nil
            result.model = nil
            result.messages = []
            result.usage = []
            result.lastEventAt = nil
            result.title = nil
        }
        func append(_ role: SessionRole, _ text: String?, _ timestamp: Date?) {
            guard need == .transcript, let text, !text.isEmpty else { return }
            guard result.messages.count < maxTranscriptMessages else {
                result.truncated = true
                return
            }
            result.messages.append(SessionMessage(
                seq: result.messages.count, role: role, text: text, timestamp: timestamp
            ))
        }

        func visit(_ line: Data) -> Bool {
            lines += 1
            bytes += Int64(line.count) + 1
            if need == .metadata, lines > maxMetadataLines {
                return false
            }
            guard let object = SessionParsing.json(line) else { return true }
            guard let header = result.header else {
                guard let parsed = Self.header(object) else {
                    headerFailed = true
                    return false
                }
                result.header = parsed
                inSeed = parsed.version >= 2 ? parsed.isSeeded : (parsed.seedLength ?? 0) > 0
                return true
            }
            guard let type = SessionParsing.string(object["type"]),
                  let data = object["data"] as? [String: Any]
            else { return true }

            if type == "session/end-seed" {
                if header.version >= 2, header.isSeeded, SessionParsing.bool(data["inherited"]) {
                    reset()
                    inSeed = false
                }
                return true
            }
            if header.version < 2, let seedLength = header.seedLength {
                // Before format 2 the prefix is the first `seedLength` events
                // by `seq`; an event without one is not trusted to be past it.
                guard let seq = (object["seq"] as? NSNumber)?.int64Value, seq >= seedLength else {
                    return true
                }
                inSeed = false
            }
            if inSeed { return true }

            let time = SessionParsing.date(object["time"])
            if let time { result.lastEventAt = max(result.lastEventAt ?? time, time) }

            switch type {
            case "session/title":
                if let title = SessionParsing.string(data["title"]) { result.title = title }
            case "user/message":
                guard SessionParsing.string((data["source"] as? [String: Any])?["kind"]) == "user" else { break }
                let text = SessionParsing.extractText(data["content"])
                if result.firstPrompt == nil, let text = SessionParsing.string(text) {
                    result.firstPrompt = HumanPromptText.instruction(text) ?? text
                }
                append(.user, text, time)
            case "assistant/message":
                let message = data["message"] as? [String: Any] ?? [:]
                let source = message["source"] as? [String: Any]
                let response = (source?["replayState"] as? [String: Any])?["response"] as? [String: Any]
                let model = SessionParsing.firstString(response?["model"], source?["model"])
                if let model { result.model = model }
                var prose: [String] = []
                for case let part as [String: Any] in (message["content"] as? [Any]) ?? [] {
                    switch SessionParsing.string(part["type"]) {
                    case "text":
                        if let text = SessionParsing.string(part["text"]) { prose.append(text) }
                    case "tool-call":
                        if !prose.isEmpty { append(.assistant, prose.joined(separator: "\n"), time); prose = [] }
                        append(.tool, toolCallText(part), time)
                    default:
                        break
                    }
                }
                if !prose.isEmpty {
                    let reply = prose.joined(separator: "\n")
                    result.lastReply = reply
                    append(.assistant, reply, time)
                }
                if need == .usage, let usage = data["usage"] as? [String: Any] {
                    result.usage.append(SessionTokenUsage(
                        timestamp: time,
                        model: model,
                        modelProvider: SessionParsing.firstString(response?["provider"], source?["provider"]),
                        inputTokens: SessionParsing.int(usage["inputTokens"]) ?? 0,
                        outputTokens: SessionParsing.int(usage["outputTokens"]) ?? 0,
                        cacheReadTokens: SessionParsing.int(usage["cacheReadTokens"]) ?? 0,
                        cacheWriteTokens: SessionParsing.int(usage["cacheWriteTokens"]) ?? 0,
                        requestID: SessionParsing.firstString(response?["responseId"], message["id"])
                    ))
                }
            case "tool/result":
                let message = data["message"] as? [String: Any]
                let text = SessionParsing.extractText(message?["content"])
                append(.tool, SessionParsing.string(text).map { SessionParsing.truncate($0, limit: maxToolTextCharacters) }, time)
            default:
                break
            }
            return true
        }
        let completed: Bool
        if need == .metadata {
            // The byte budget is enforced while reading, and one oversized or
            // newline-free record is skipped as it streams past, so a metadata
            // walk never holds more than a line budget of any single record.
            let scan = JSONLLineScanner.scanLines(
                in: url, maxBytes: metadataByteBudget, maxLineBytes: metadataLineBudget, while: visit
            )
            completed = scan.opened
            result.bytesRead = scan.bytesRead
        } else {
            completed = JSONLLineScanner.scanLines(in: url, while: visit)
            result.bytesRead = bytes
        }
        if headerFailed || result.header == nil {
            throw SessionParseError.invalidFormat("\(url.lastPathComponent): no session header")
        }
        // A frame still being appended ends the walk early; what came before
        // it is the session as far as it has been written.
        result.completed = completed
        if !completed { result.truncated = true }
        return result
    }

    static func toolCallText(_ part: [String: Any]) -> String {
        let name = SessionParsing.string(part["name"]) ?? "tool"
        var arguments: String?
        if let text = part["arguments"] as? String {
            arguments = SessionParsing.string(text)
        } else if let object = part["arguments"], JSONSerialization.isValidJSONObject(object),
                  let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) {
            arguments = String(decoding: data, as: UTF8.self)
        }
        guard let arguments else { return "[Tool: \(name)]" }
        return "[Tool: \(name)]\n\(SessionParsing.truncate(arguments, limit: maxToolTextCharacters))"
    }

    // MARK: - Metadata

    public func extractMetadata(fileURL: URL) throws -> SessionSummary {
        let read = try Self.read(fileURL, need: .metadata)
        guard let header = read.header else {
            throw SessionParseError.invalidFormat("\(fileURL.lastPathComponent): no session header")
        }
        guard fileURL.deletingLastPathComponent().lastPathComponent == header.id else {
            throw SessionParseError.invalidFormat(
                "\(fileURL.deletingLastPathComponent().lastPathComponent): directory is not named after the session id"
            )
        }
        let parent = header.delegationDepth > 0 ? header.parentSession : nil
        let modified = SessionParsing.modificationDate(fileURL)
        return SessionSummary(
            provider: .deepSeekHarness,
            sessionID: header.id,
            providerVariant: parent.map { SessionSummary.subagentVariant(parentSessionID: $0) },
            harness: .deepSeekHarness,
            model: read.model,
            title: SessionParsing.display(read.title ?? read.firstPrompt, limit: SessionParsing.titleLimit),
            summary: SessionParsing.display(read.lastReply, limit: SessionParsing.summaryLimit),
            projectDir: header.cwd,
            createdAt: header.createdAt ?? SessionParsing.creationDate(fileURL),
            lastActiveAt: [read.lastEventAt, modified].compactMap { $0 }.max() ?? header.createdAt,
            sourcePath: fileURL.path,
            sizeBytes: SessionParsing.fileSize(fileURL)
        )
    }

    // MARK: - Transcript

    public func parseTranscript(fileURL: URL, range: Range<Int>?) throws -> TranscriptDocument {
        let read = try Self.read(fileURL, need: .transcript)
        let document = SessionTranscriptSlicing.document(messages: read.messages, range: range)
        guard read.truncated else { return document }
        return TranscriptDocument(
            messages: document.messages, totalMessageCount: document.totalMessageCount, truncated: true
        )
    }

    // MARK: - Usage

    /// One record per `assistant/message` the session itself produced —
    /// never the inherited prefix of a fork, which its source already
    /// counts.
    public func tokenUsage(fileURL: URL) throws -> [SessionTokenUsage] {
        try Self.read(fileURL, need: .usage).usage
    }

    // MARK: - Deletion

    public func deletionPlan(for summary: SessionSummary, homeDirectory: String) throws -> SessionDeletionPlan {
        throw SessionDeleteError.providerIsReadOnly(.deepSeekHarness)
    }
}
