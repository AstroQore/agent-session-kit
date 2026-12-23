import Darwin
import Foundation

/// Cursor's agent transcripts: where every agent conversation lands since
/// Cursor stopped creating `~/.cursor/chats/**/store.db` (2026-10).
///
/// ```text
/// ~/.cursor/projects/<cwd slug>/
///     .workspace-trusted                       {workspacePath, trustedAt, trustMethod}
///     agent-transcripts/<agent id>/<agent id>.jsonl
///     agent-transcripts/<agent id>/subagents/<sub id>.jsonl
/// ```
///
/// One JSON object per line, append-only, in four shapes and nothing else:
///
/// ```jsonl
/// {"role":"user","message":{"content":[{"type":"text","text":"<timestamp>…</timestamp>\n<user_query>\n…\n</user_query>"}]}}
/// {"role":"assistant","message":{"content":[{"type":"text","text":"…"},{"type":"tool_use","name":"…","input":{…}}]}}
/// {"type":"turn_ended","status":"success"}
/// {"type":"turn_ended","status":"error","error":"…"}
/// ```
///
/// What the format cannot answer, and so is never filled in: the model (no
/// line names one), token usage (none recorded — Cursor's accounting stays
/// on its servers), tool results (only the calls are written), and any
/// per-message clock except the `<timestamp>` header on a prompt. The
/// session id is the directory's name, which the file's stem must repeat.
///
/// **The project directory.** `<cwd slug>` is the workspace path with every
/// run of characters outside `[A-Za-z0-9]` collapsed to one `-` and the ends
/// trimmed (`/Users/example/a.b c` → `Users-example-a-b-c`). That is lossy,
/// so the slug is never decoded. The path comes from `.workspace-trusted`
/// beside it, and only when slugging that path gives back the directory's
/// own name; a project directory without one (Cursor writes it when the
/// workspace is first trusted) has no `projectDir`.
///
/// A sub-agent's transcript under `<agent id>/subagents/` belongs to its
/// parent's conversation and is not listed as a session of its own.
public enum CursorAgentTranscript {
    static let projectsDirectory = ".cursor/projects"
    static let transcriptsDirectoryName = "agent-transcripts"
    static let workspaceMarkerFileName = ".workspace-trusted"

    // MARK: - Limits

    /// Project directories examined in one discovery pass.
    static let maxProjects = 10_000
    /// Transcripts listed in one discovery pass, across every project.
    static let maxTranscripts = 50_000
    /// `.workspace-trusted` is a few hundred bytes; anything bigger is not it.
    static let maxMarkerBytes: Int64 = 64 * 1024
    static let headLineCount = 24
    /// A pasted prompt can make the first record large; a title never needs
    /// more than this much of the log.
    static let headByteBudget = 1 << 20
    static let tailLineCount = 40
    /// A tool call's arguments in a transcript message.
    static let maxToolInputCharacters = 4_000
    /// Bounded scan limits for Grok host JSONL exports.
    static let maxHostTranscriptBytes: Int64 = 16 * 1024 * 1024
    static let maxHostTranscriptLines = 50_000
    static let maxHostTranscriptLineBytes = 2 * 1024 * 1024

    // MARK: - Discovery

    /// Every `<project>/agent-transcripts/<id>/<id>.jsonl` under
    /// `projectsRoot`, without following a link at any level.
    static func discover(projectsRoot: URL) -> [URL] {
        discoverWithStatus(projectsRoot: projectsRoot).files
    }

    /// Streaming discovery that stops as soon as `maxProjects` or
    /// `maxTranscripts` is reached, reporting `truncated` when any cap was hit.
    static func discoverWithStatus(
        projectsRoot: URL,
        maxProjects: Int = maxProjects,
        maxTranscripts: Int = maxTranscripts
    ) -> (files: [URL], truncated: Bool) {
        guard maxProjects > 0, maxTranscripts > 0 else { return ([], false) }
        let projectDirs = directories(in: projectsRoot, limit: maxProjects)
        var out: [URL] = []
        var truncated = projectDirs.truncated
        for project in projectDirs.urls {
            let transcripts = project.appendingPathComponent(transcriptsDirectoryName, isDirectory: true)
            guard SessionParsing.isRealDirectory(transcripts),
                  let dir = opendir(transcripts.path)
            else { continue }
            defer { closedir(dir) }
            while let entry = readdir(dir) {
                guard let name = GrokHostSessionReader.directoryEntryName(entry),
                      !name.hasPrefix(".")
                else { continue }
                let agent = transcripts.appendingPathComponent(name, isDirectory: true)
                let file = agent.appendingPathComponent(name + ".jsonl")
                guard SessionParsing.isRealDirectory(agent), isRegularFile(file) else { continue }
                if out.count >= maxTranscripts {
                    truncated = true
                    out.sort { $0.path < $1.path }
                    return (out, true)
                }
                out.append(file)
            }
        }
        out.sort { $0.path < $1.path }
        return (out, truncated)
    }

    /// Non-hidden, non-symlinked child directories, streamed up to `limit`
    /// and sorted after applying the cap.
    private static func directories(in url: URL, limit: Int) -> (urls: [URL], truncated: Bool) {
        // The directory being listed must not be a link either: a linked
        // `agent-transcripts` (or project, or session) directory would
        // otherwise be followed out of the store.
        guard limit > 0, SessionParsing.isRealDirectory(url),
              let dir = opendir(url.path)
        else { return ([], false) }
        defer { closedir(dir) }
        var urls: [URL] = []
        var truncated = false
        while let entry = readdir(dir) {
            guard let name = GrokHostSessionReader.directoryEntryName(entry),
                  !name.hasPrefix(".")
            else { continue }
            let child = url.appendingPathComponent(name, isDirectory: true)
            guard SessionParsing.isRealDirectory(child) else { continue }
            if urls.count >= limit {
                truncated = true
                break
            }
            urls.append(child)
        }
        urls.sort { $0.path < $1.path }
        return (urls, truncated)
    }

    /// A regular file reached without a link at any level from
    /// `~/.cursor/projects` down (see `SessionPathGuard`).
    static func isRegularFile(_ url: URL) -> Bool {
        SessionPathGuard.isUnlinked(url, belowAnchor: [".cursor", "projects"])
    }

    /// `…/agent-transcripts/<id>/<id>.jsonl`, and nothing else — not a
    /// sub-agent's file, not a stray `.jsonl` elsewhere.
    static func isTranscript(_ url: URL) -> Bool {
        guard url.pathExtension == "jsonl" else { return false }
        let agentDirectory = url.deletingLastPathComponent()
        return agentDirectory.lastPathComponent == url.deletingPathExtension().lastPathComponent
            && agentDirectory.deletingLastPathComponent().lastPathComponent == transcriptsDirectoryName
    }

    static func agentID(of url: URL) -> String {
        url.deletingLastPathComponent().lastPathComponent
    }

    /// Whether `~/.cursor/chats/<hash>/<agent id>/store.db` exists for the
    /// transcript's agent id — the store discovery lists in its place.
    static func hasStore(forTranscript url: URL) -> Bool {
        let home = SessionPathGuard.ancestor(of: url, levels: 6)
        let chats = home.appendingPathComponent(CursorSessionAdapter.chatsDirectory, isDirectory: true)
        let id = agentID(of: url)
        let hashes = (try? FileManager.default.contentsOfDirectory(atPath: chats.path)) ?? []
        return hashes.contains { hash in
            SessionPathGuard.resolve(chats, [hash, id, CursorSessionAdapter.storeFileName]) != nil
        }
    }

    /// The `~/.cursor/projects/<slug>` directory a transcript belongs to.
    static func projectDirectory(of url: URL) -> URL {
        url.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    // MARK: - Project slug

    /// `/Users/example/a.b c` → `Users-example-a-b-c`: every run of
    /// characters outside ASCII letters and digits becomes one `-`, and
    /// leading and trailing dashes are dropped. Lossy by construction —
    /// `a-b`, `a/b`, `a.b`, and `a b` all slug to `a-b` — so it is only ever
    /// compared against, never decoded.
    public static func projectSlug(forWorkspacePath path: String) -> String {
        var out = ""
        out.reserveCapacity(path.utf8.count)
        var pendingDash = false
        for scalar in path.unicodeScalars {
            let isWordCharacter = scalar.isASCII
                && (CharacterSet.alphanumerics.contains(scalar))
            if isWordCharacter {
                if pendingDash, !out.isEmpty { out.append("-") }
                pendingDash = false
                out.unicodeScalars.append(scalar)
            } else {
                pendingDash = true
            }
        }
        return out
    }

    /// The workspace a project directory stands for, from its
    /// `.workspace-trusted` marker — and only when that path slugs back to
    /// the directory's own name, so a marker copied or left behind under the
    /// wrong directory cannot attach a session to a project it never ran in.
    public static func workspacePath(projectDirectory: URL) -> String? {
        let marker = projectDirectory.appendingPathComponent(workspaceMarkerFileName)
        guard isRegularFile(marker), JSONLHeadTail.fileSize(marker) <= maxMarkerBytes,
              let object = SessionParsing.jsonObject(at: marker),
              let path = SessionParsing.string(object["workspacePath"]),
              path.hasPrefix("/"),
              projectSlug(forWorkspacePath: path) == projectDirectory.lastPathComponent
        else { return nil }
        return path
    }

    // MARK: - Metadata

    static func summary(fileURL: URL) throws -> SessionSummary {
        guard isTranscript(fileURL) else {
            throw SessionParseError.invalidFormat("\(fileURL.lastPathComponent): not a Cursor agent transcript")
        }
        let agentID = agentID(of: fileURL)
        guard !agentID.isEmpty else {
            throw SessionParseError.invalidFormat("\(fileURL.lastPathComponent): no agent id")
        }
        guard isRegularFile(fileURL) else {
            throw SessionParseError.unreadable(fileURL.lastPathComponent)
        }

        var firstPrompt: String?
        var firstStamp: Date?
        var sawLine = false
        for line in JSONLHeadTail.headLines(url: fileURL, count: headLineCount, maxBytes: headByteBudget) {
            guard let object = SessionParsing.json(line) else { continue }
            sawLine = true
            guard SessionParsing.string(object["role"]) == "user" else { continue }
            let raw = text(of: object)
            if firstStamp == nil { firstStamp = CursorPromptEnvelope.timestamp(in: raw) }
            if let body = SessionParsing.string(CursorPromptEnvelope.body(raw)) {
                firstPrompt = HumanPromptText.instruction(body) ?? body
                break
            }
        }

        var lastReply: String?
        var lastStamp: Date?
        for line in JSONLHeadTail.tailLines(url: fileURL, count: tailLineCount).reversed() {
            guard let object = SessionParsing.json(line) else { continue }
            sawLine = true
            switch SessionParsing.string(object["role"]) {
            case "assistant" where lastReply == nil:
                lastReply = SessionParsing.string(text(of: object))
            case "user" where lastStamp == nil:
                lastStamp = CursorPromptEnvelope.timestamp(in: text(of: object))
            default:
                break
            }
            if lastReply != nil, lastStamp != nil { break }
        }
        let size = SessionParsing.fileSize(fileURL)
        guard sawLine || size == 0 else {
            throw SessionParseError.invalidFormat("\(fileURL.lastPathComponent): no transcript lines")
        }

        let modified = SessionParsing.modificationDate(fileURL)
        let lastActive = [modified, lastStamp].compactMap { $0 }.max()
        return SessionSummary(
            provider: .cursor,
            sessionID: agentID,
            harness: .cursor,
            model: nil,
            title: SessionParsing.display(firstPrompt, limit: SessionParsing.titleLimit)
                ?? CursorSessionAdapter.fallbackTitle(agentID: agentID),
            summary: SessionParsing.display(lastReply, limit: SessionParsing.summaryLimit),
            projectDir: workspacePath(projectDirectory: projectDirectory(of: fileURL)),
            createdAt: firstStamp ?? SessionParsing.creationDate(fileURL),
            lastActiveAt: lastActive ?? firstStamp,
            sourcePath: fileURL.path,
            sizeBytes: size
        )
    }

    /// Confirms that a legacy JSONL file has actual transcript content (not an
    /// empty or non-transcript file matching only by path).
    static func isValidLegacyTranscript(fileURL: URL) -> Bool {
        guard isTranscript(fileURL), isRegularFile(fileURL),
              SessionParsing.fileSize(fileURL) > 0
        else { return false }
        for line in JSONLHeadTail.headLines(url: fileURL, count: headLineCount, maxBytes: headByteBudget) {
            guard let object = SessionParsing.json(line) else { continue }
            if let role = SessionParsing.string(object["role"]),
               role == "user" || role == "assistant" {
                if !text(of: object).isEmpty || !parts(of: object).isEmpty {
                    return true
                }
            }
            if SessionParsing.string(object["type"]) == "turn_ended" {
                return true
            }
        }
        return false
    }

    static func tailTimestamp(fileURL: URL) -> Date? {
        for line in JSONLHeadTail.tailLines(url: fileURL, count: tailLineCount).reversed() {
            guard let object = SessionParsing.json(line),
                  SessionParsing.string(object["role"]) == "user",
                  let stamp = CursorPromptEnvelope.timestamp(in: text(of: object))
            else { continue }
            return stamp
        }
        return nil
    }

    /// Top-level XML tags that Grok Build hosts inject into `role: "user"`
    /// transcript lines. A line consisting solely of these blocks (and no
    /// `<user_query>`) is system context, not user input.
    static let hostInjectedContextTags: Set<String> = [
        "available_subagent_types",
        "available_subagent_models",
        "dynamic_tools",
        "dynamic_tool_namespaces",
        "mcp_meta_tools",
        "mcp_meta_tool_servers",
        "manually_attached_skills",
        "timestamp",
    ]

    static func isPureInjectedContext(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.first == "<" else { return false }
        var cursor = trimmed.startIndex
        var sawBlock = false
        while cursor < trimmed.endIndex {
            while cursor < trimmed.endIndex, trimmed[cursor].isWhitespace {
                cursor = trimmed.index(after: cursor)
            }
            if cursor == trimmed.endIndex { break }
            guard trimmed[cursor] == "<" else { return false }
            let afterLT = trimmed.index(after: cursor)
            guard afterLT < trimmed.endIndex, trimmed[afterLT] != "/" else { return false }
            guard let gt = trimmed[afterLT...].firstIndex(of: ">") else { return false }
            let inside = trimmed[afterLT..<gt]
            let isSelfClosing = inside.last == "/"
            let tagName = String(inside.prefix { !$0.isWhitespace && $0 != "/" }).lowercased()
            guard !tagName.isEmpty,
                  hostInjectedContextTags.contains(tagName) || HumanPromptText.isMetaTag(tagName)
            else { return false }
            let afterOpen = trimmed.index(after: gt)
            if isSelfClosing {
                cursor = afterOpen
            } else {
                let closeToken = "</\(tagName)>"
                guard let closeRange = trimmed.range(
                    of: closeToken,
                    options: [.caseInsensitive],
                    range: afterOpen..<trimmed.endIndex
                ) else { return false }
                cursor = closeRange.upperBound
            }
            sawBlock = true
        }
        return sawBlock
    }

    // MARK: - Transcript

    /// Prompts as `.user` (the envelope removed, its `<timestamp>` kept as
    /// the message's time), prose as `.assistant`, each tool call as one
    /// `.tool` message (`[Tool: name]` and its arguments), and a turn that
    /// ended in an error as a `.system` line carrying Cursor's message.
    /// Successful and aborted turn ends carry nothing to read and are
    /// dropped; so is a line of any other shape.
    static func transcript(fileURL: URL, range: Range<Int>?) throws -> TranscriptDocument {
        guard isTranscript(fileURL), isRegularFile(fileURL) else {
            throw SessionParseError.unreadable(fileURL.lastPathComponent)
        }
        return try readTranscript(fileURL: fileURL, range: range, hostExport: false)
    }

    /// Host exports use the same role/message envelope, scanned with explicit
    /// byte, line-count, and per-line caps. Paging stops as soon as the page
    /// extent is known rather than parsing the entire file.
    static func hostTranscript(
        fileURL: URL,
        range: Range<Int>?,
        maxBytes: Int64 = maxHostTranscriptBytes,
        maxLines: Int = maxHostTranscriptLines,
        maxLineBytes: Int = maxHostTranscriptLineBytes
    ) throws -> TranscriptDocument {
        guard GrokHostSessionReader.isTranscriptFile(fileURL) else {
            throw SessionParseError.unreadable(fileURL.lastPathComponent)
        }
        return try readBoundedTranscript(
            fileURL: fileURL,
            range: range,
            hostExport: true,
            maxBytes: maxBytes,
            maxLines: maxLines,
            maxLineBytes: maxLineBytes
        )
    }

    /// Legacy Cursor JSONL read through the same bounded scan and early-stop
    /// paging used for host exports (used when a desktop host card falls back
    /// to a legacy JSONL or verifies migration coverage).
    static func boundedLegacyTranscript(
        fileURL: URL,
        range: Range<Int>?,
        maxBytes: Int64 = maxHostTranscriptBytes,
        maxLines: Int = maxHostTranscriptLines,
        maxLineBytes: Int = maxHostTranscriptLineBytes
    ) throws -> TranscriptDocument {
        guard isTranscript(fileURL), isRegularFile(fileURL) else {
            throw SessionParseError.unreadable(fileURL.lastPathComponent)
        }
        return try readBoundedTranscript(
            fileURL: fileURL,
            range: range,
            hostExport: false,
            maxBytes: maxBytes,
            maxLines: maxLines,
            maxLineBytes: maxLineBytes
        )
    }

    private static func readBoundedTranscript(
        fileURL: URL,
        range: Range<Int>?,
        hostExport: Bool,
        maxBytes: Int64,
        maxLines: Int,
        maxLineBytes: Int
    ) throws -> TranscriptDocument {
        let lower = range.map { max(0, $0.lowerBound) }
        let upper = range.map { max(max(0, $0.lowerBound), $0.upperBound) }
        var messages: [SessionMessage] = []
        var seenMessages = 0
        var linesRead = 0
        var hitLineLimit = false
        var stoppedForRange = false

        func append(_ role: SessionRole, _ text: String?, _ timestamp: Date? = nil) {
            guard let text, !text.isEmpty else { return }
            let seq = seenMessages
            seenMessages += 1
            if let lower, let upper {
                if seq >= lower, seq < upper {
                    messages.append(SessionMessage(seq: seq, role: role, text: text, timestamp: timestamp))
                } else if seq >= upper {
                    stoppedForRange = true
                }
            } else {
                messages.append(SessionMessage(seq: seq, role: role, text: text, timestamp: timestamp))
            }
        }

        let scan = JSONLLineScanner.scanLines(
            in: fileURL,
            maxBytes: maxBytes,
            maxLineBytes: maxLineBytes
        ) { line in
            if linesRead >= maxLines {
                hitLineLimit = true
                return false
            }
            linesRead += 1
            guard let object = SessionParsing.json(line) else { return true }
            if hostExport, object["type"] != nil || object["status"] != nil || object["error"] != nil { return true }
            switch SessionParsing.string(object["role"]) {
            case "user":
                let raw = text(of: object)
                let stamp = CursorPromptEnvelope.timestamp(in: raw)
                let body = CursorPromptEnvelope.body(raw)
                if !raw.contains("<user_query>"), isPureInjectedContext(raw) {
                    append(.system, SessionParsing.string(body), stamp)
                } else {
                    append(.user, SessionParsing.string(body), stamp)
                }
            case "assistant":
                if hostExport, let message = object["message"] as? [String: Any],
                   let text = SessionParsing.string(message["content"]) {
                    append(.assistant, text)
                } else {
                    var prose: [String] = []
                    for part in parts(of: object) {
                        switch part["type"] as? String {
                        case "text":
                            if let text = SessionParsing.string(part["text"]) { prose.append(text) }
                        case "tool_use":
                            if !prose.isEmpty { append(.assistant, prose.joined(separator: "\n")); prose = [] }
                            append(.tool, toolCallText(part))
                        default:
                            break
                        }
                    }
                    if !prose.isEmpty { append(.assistant, prose.joined(separator: "\n")) }
                }
            default:
                if !hostExport, SessionParsing.string(object["type"]) == "turn_ended",
                   let error = SessionParsing.string(object["error"]) {
                    append(.system, "Turn ended with an error: \(SessionParsing.truncate(error, limit: maxToolInputCharacters))")
                }
            }
            return !stoppedForRange
        }
        guard scan.opened else { throw SessionParseError.unreadable(fileURL.lastPathComponent) }
        let hitBudget = !scan.reachedEnd || scan.oversizedLines > 0 || hitLineLimit
        let unknownTotal = hitBudget || stoppedForRange
        let truncated = unknownTotal || (range != nil && messages.count != seenMessages)
        return TranscriptDocument(
            messages: messages,
            totalMessageCount: unknownTotal ? SessionSummary.unknownMessageCount : seenMessages,
            truncated: truncated
        )
    }

    private static func readTranscript(
        fileURL: URL, range: Range<Int>?, hostExport: Bool
    ) throws -> TranscriptDocument {
        var messages: [SessionMessage] = []
        func append(_ role: SessionRole, _ text: String?, _ timestamp: Date? = nil) {
            guard let text, !text.isEmpty else { return }
            messages.append(SessionMessage(seq: messages.count, role: role, text: text, timestamp: timestamp))
        }

        let completed = JSONLLineScanner.forEachLine(in: fileURL) { line in
            guard let object = SessionParsing.json(line) else { return }
            if hostExport, object["type"] != nil || object["status"] != nil || object["error"] != nil { return }
            switch SessionParsing.string(object["role"]) {
            case "user":
                let raw = text(of: object)
                let stamp = CursorPromptEnvelope.timestamp(in: raw)
                let body = CursorPromptEnvelope.body(raw)
                if !raw.contains("<user_query>"), isPureInjectedContext(raw) {
                    append(.system, SessionParsing.string(body), stamp)
                } else {
                    append(.user, SessionParsing.string(body), stamp)
                }
            case "assistant":
                if hostExport, let message = object["message"] as? [String: Any],
                   let text = SessionParsing.string(message["content"]) {
                    append(.assistant, text)
                    return
                }
                var prose: [String] = []
                for part in parts(of: object) {
                    switch part["type"] as? String {
                    case "text":
                        if let text = SessionParsing.string(part["text"]) { prose.append(text) }
                    case "tool_use":
                        if !prose.isEmpty { append(.assistant, prose.joined(separator: "\n")); prose = [] }
                        append(.tool, toolCallText(part))
                    default:
                        break
                    }
                }
                if !prose.isEmpty { append(.assistant, prose.joined(separator: "\n")) }
            default:
                if SessionParsing.string(object["type"]) == "turn_ended",
                   let error = SessionParsing.string(object["error"]) {
                    append(.system, "Turn ended with an error: \(SessionParsing.truncate(error, limit: maxToolInputCharacters))")
                }
            }
        }
        guard completed else { throw SessionParseError.unreadable(fileURL.lastPathComponent) }
        return SessionTranscriptSlicing.document(messages: messages, range: range)
    }

    static func parts(of object: [String: Any]) -> [[String: Any]] {
        ((object["message"] as? [String: Any])?["content"] as? [[String: Any]]) ?? []
    }

    /// `message.content[].text` for the `text` parts, joined; a `content`
    /// that is a plain string is taken whole.
    static func text(of object: [String: Any]) -> String {
        let message = object["message"] as? [String: Any]
        if let text = message?["content"] as? String { return text }
        return parts(of: object).compactMap { part -> String? in
            guard part["type"] as? String == "text" else { return nil }
            return SessionParsing.string(part["text"])
        }.joined(separator: "\n")
    }

    /// `[Tool: name]` and the call's JSON input, keys sorted.
    static func toolCallText(_ part: [String: Any]) -> String {
        let name = SessionParsing.string(part["name"]) ?? "tool"
        let input: String?
        if let text = part["input"] as? String {
            input = SessionParsing.string(text)
        } else if let object = part["input"], JSONSerialization.isValidJSONObject(object),
                  let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) {
            input = SessionParsing.string(String(decoding: data, as: UTF8.self))
        } else {
            input = nil
        }
        guard let input else { return "[Tool: \(name)]" }
        return "[Tool: \(name)]\n\(SessionParsing.truncate(input, limit: maxToolInputCharacters))"
    }
}
