import Foundation

/// Codex sessions: one JSONL rollout per thread under
/// `~/.codex/sessions/<yyyy>/<MM>/<dd>/rollout-<stamp>-<uuid>.jsonl`,
/// plus `~/.codex/archived_sessions`. A rollout Codex has compressed
/// (`.jsonl.zst`, see `CodexRolloutFile`) is listed and read the same way;
/// its `sourcePath` is the compressed file.
///
/// The rollout header (`session_meta`) carries the thread id and cwd,
/// but not the thread's display title — Codex keeps that in its own
/// state store, so titles are hydrated separately (see
/// `CodexTitleHydrator`) and the first user message is only the
/// fallback.
public struct CodexSessionAdapter: SessionProviderAdapter {
    public let provider: SessionProvider = .codex

    /// Encoded in `providerVariant` so hosts can fold a guardian rollout into
    /// the original session without a second schema axis. The suffix is the
    /// root session id from `session_meta.session_id`, which local rollouts
    /// preserve even when `parent_thread_id` names an intermediate subagent.
    public static let autoReviewVariantPrefix = "auto-review:"

    private let hydrator: CodexTitleHydrator

    public init(homeDirectory: String = RealHomeDirectory.path) {
        self.hydrator = CodexTitleHydrator(homeDirectory: homeDirectory)
    }

    public init(hydrator: CodexTitleHydrator) {
        self.hydrator = hydrator
    }

    public func roots(homeDirectory: String) -> [URL] {
        let home = URL(fileURLWithPath: homeDirectory)
        return [
            home.appendingPathComponent(".codex/sessions"),
            home.appendingPathComponent(".codex/archived_sessions")
        ]
    }

    public func discoverSessionFiles(homeDirectory: String) -> [URL] {
        roots(homeDirectory: homeDirectory).flatMap { root in
            SessionParsing.collectFiles(under: root, matching: CodexRolloutFile.isJSONL)
        }
    }

    // MARK: - Metadata

    public func extractMetadata(fileURL: URL) throws -> SessionSummary {
        try metadata(fileURL: fileURL, headByteLimit: nil)
    }

    /// Metadata for a host that budgets plain JSONL head reads.
    public func extractMetadata(fileURL: URL, headByteLimit: Int) throws -> SessionSummary {
        try metadata(fileURL: fileURL, headByteLimit: headByteLimit)
    }

    private func metadata(fileURL: URL, headByteLimit: Int?) throws -> SessionSummary {
        let fileSize = SessionParsing.fileSize(fileURL)
        let compressedHeadOnly = headByteLimit != nil && CodexRolloutFile.isCompressed(fileURL)
        let read = readHead(fileURL: fileURL, headByteLimit: headByteLimit)
        if let headByteLimit, !compressedHeadOnly, read.metadataLineCount < Self.metadataHeadLineCount,
           fileSize >= Int64(headByteLimit) {
            // Incomplete head metadata must not replace richer rows or make
            // a later full refresh treat the file as already indexed.
            throw SessionIndexReadDeferred()
        }
        let head = read.head
        let meta = head.first { $0["type"] as? String == "session_meta" }?["payload"] as? [String: Any]
        let metaID = SessionParsing.firstString(meta?["id"], meta?["thread_id"])
        if compressedHeadOnly, metaID == nil { throw SessionIndexReadDeferred() }
        guard !head.isEmpty else {
            throw SessionParseError.unreadable(fileURL.lastPathComponent)
        }

        let filenameID = Self.trailingUUID(in: CodexRolloutFile.stem(of: fileURL))

        // A rollout whose filename disagrees with its own header is not
        // a rollout we understand — refuse rather than offer a delete
        // keyed on the wrong id.
        if let metaID, let filenameID, metaID.caseInsensitiveCompare(filenameID) != .orderedSame {
            throw SessionParseError.invalidFormat(
                "\(fileURL.lastPathComponent): session_meta id does not match filename"
            )
        }

        guard let sessionID = metaID ?? filenameID else {
            throw SessionParseError.invalidFormat("\(fileURL.lastPathComponent): no session id")
        }

        let tail = compressedHeadOnly ? [] :
            JSONLHeadTail.tailLines(url: fileURL, count: 30).compactMap(SessionParsing.json)
        let createdAt = SessionParsing.firstDate(
            head.first?["timestamp"],
            meta?["timestamp"]
        ) ?? SessionParsing.creationDate(fileURL)
        let lastActiveAt = (compressedHeadOnly ? head : tail).compactMap {
            SessionParsing.date($0["timestamp"])
        }.last ?? (compressedHeadOnly ? nil : SessionParsing.modificationDate(fileURL))

        let prompt = read.prompt
        let hydrated = hydrator.thread(for: sessionID)
        let hydratedTitle = hydrated?.title.flatMap(HumanPromptText.instruction)
        let model = Self.model(in: head) ?? Self.model(in: tail)
        let autoReviewParent = Self.autoReviewParentSessionID(meta: meta, model: model)

        return SessionSummary(
            provider: .codex,
            sessionID: sessionID,
            providerVariant: autoReviewParent.map { Self.autoReviewVariantPrefix + $0 },
            // Every Codex surface writes into the same tree; only the
            // `originator` separates ChatGPT Work from ordinary Codex, and
            // the cost scanner already owns that mapping.
            harness: CodexOriginator.harness(
                originator: SessionParsing.string(meta?["originator"])
            ),
            model: model,
            title: SessionParsing.display(hydratedTitle ?? prompt, limit: SessionParsing.titleLimit),
            summary: SessionParsing.display(prompt, limit: SessionParsing.summaryLimit),
            projectDir: SessionParsing.firstString(meta?["cwd"], hydrated?.cwd),
            createdAt: createdAt,
            lastActiveAt: lastActiveAt,
            sourcePath: fileURL.path,
            sizeBytes: fileSize,
            messageCount: compressedHeadOnly ? SessionSummary.unknownMessageCount
                : JSONLHeadTail.lineCountIfSmall(url: fileURL) ?? SessionSummary.unknownMessageCount
        )
    }

    /// What the head read found: the parsed metadata window, how many raw
    /// lines it held, and the fallback title.
    struct HeadRead {
        var head: [[String: Any]]
        var metadataLineCount: Int
        var prompt: String?
        /// Bytes taken from the file, for tests that bound the read.
        var bytesRead: Int
    }

    /// The header, timestamps and model come from the fixed metadata window.
    /// Only when that window holds no prompt does the fallback-title search
    /// read on — continuing where the window ended, up to
    /// `promptHeadLineCount` lines, inside the caller's head budget or, with
    /// none, `promptHeadByteLimit` — so a rollout whose prompt is already in
    /// the window costs no more than the window.
    func readHead(fileURL: URL, headByteLimit: Int?) -> HeadRead {
        guard let reader = JSONLHeadReader(url: fileURL) else {
            return HeadRead(head: [], metadataLineCount: 0, prompt: nil, bytesRead: 0)
        }
        defer { reader.close() }
        let window = reader.lines(count: Self.metadataHeadLineCount, hardMaxBytes: headByteLimit)
        let head = window.compactMap(SessionParsing.json)
        var prompt = firstUserText(head)
        if prompt == nil, window.count == Self.metadataHeadLineCount {
            let further = reader.lines(
                count: Self.promptHeadLineCount - Self.metadataHeadLineCount,
                hardMaxBytes: headByteLimit,
                softMaxBytes: headByteLimit == nil ? Self.promptHeadByteLimit : nil
            )
            prompt = firstUserText(further.lazy.compactMap(SessionParsing.json))
        }
        return HeadRead(head: head, metadataLineCount: window.count, prompt: prompt, bytesRead: reader.bytesRead)
    }

    /// Head lines the header, timestamps and model are read from.
    static let metadataHeadLineCount = 10
    /// How far the fallback title looks for the first prompt. A current
    /// rollout opens with `session_meta` (its `base_instructions` alone can
    /// be tens of kilobytes), settings, developer and context records, and
    /// the first user message lands around line 13 and 200–400 KiB in.
    static let promptHeadLineCount = 40
    /// Where the prompt search stops reading once the metadata window is in,
    /// when the caller set no head budget of its own.
    static let promptHeadByteLimit = 512 * 1024

    /// Root session id for a guardian / Auto Review rollout, or nil for an
    /// ordinary Codex session.
    public static func autoReviewParentSessionID(providerVariant: String?) -> String? {
        guard let providerVariant,
              providerVariant.hasPrefix(autoReviewVariantPrefix)
        else { return nil }
        return SessionParsing.string(String(providerVariant.dropFirst(autoReviewVariantPrefix.count)))
    }

    private static func autoReviewParentSessionID(
        meta: [String: Any]?,
        model: String?
    ) -> String? {
        let source = meta?["source"] as? [String: Any]
        let subagent = source?["subagent"] as? [String: Any]
        let isGuardian = SessionParsing.string(subagent?["other"])?.lowercased() == "guardian"
        let isReviewRuntime = SessionParsing.string(meta?["thread_source"])?.lowercased() == "subagent"
            && model?.lowercased() == "codex-auto-review"
        guard isGuardian || isReviewRuntime else { return nil }
        return SessionParsing.firstString(meta?["session_id"], meta?["parent_thread_id"])
    }

    /// The model a rollout ran on, from whichever of the three places this
    /// vintage of Codex wrote it.
    ///
    /// `turn_context` carries it on every turn and lands within the first
    /// handful of lines, which is why the head window is enough in practice;
    /// `token_count`'s `info` and a bare top-level `model` are the older
    /// shapes a usage scanner also probes. Nothing here reads past the
    /// window the metadata pass already had.
    static func model(in lines: [[String: Any]]) -> String? {
        for line in lines {
            let payload = line["payload"] as? [String: Any]
            let info = payload?["info"] as? [String: Any]
            if let model = SessionParsing.firstString(
                payload?["model"], info?["model"], info?["model_name"], line["model"]
            ) {
                return model
            }
        }
        return nil
    }

    private func firstUserText<Lines: Sequence>(_ lines: Lines) -> String?
    where Lines.Element == [String: Any] {
        for line in lines {
            guard line["type"] as? String == "response_item",
                  let payload = line["payload"] as? [String: Any],
                  payload["type"] as? String == "message",
                  payload["role"] as? String == "user"
            else { continue }
            let text = Self.strippingIDEEnvelope(SessionParsing.extractText(payload["content"]))
            if let instruction = HumanPromptText.instruction(text) { return instruction }
        }
        return nil
    }

    /// `rollout-2026-02-03T13-58-51-019c2215-0f3c-7f72-89e3-92598c209589`
    /// → the trailing UUID. Returns `nil` when the stem has no
    /// UUID-shaped suffix.
    static func trailingUUID(in stem: String) -> String? {
        guard stem.count >= 36 else { return nil }
        let candidate = String(stem.suffix(36))
        return isUUIDShaped(candidate) ? candidate : nil
    }

    static func isUUIDShaped(_ value: String) -> Bool {
        let groups = value.split(separator: "-", omittingEmptySubsequences: false)
        guard groups.count == 5,
              groups.map(\.count) == [8, 4, 4, 4, 12]
        else { return false }
        return value.allSatisfy { $0.isHexDigit || $0 == "-" }
    }

    /// The VS Code extension prefixes the first prompt with a block of
    /// editor context. The user's actual sentence follows the request
    /// marker, and that is what a title — or a transcript outline entry —
    /// should show.
    public static func strippingIDEEnvelope(_ text: String) -> String {
        guard text.contains(ideContextMarker),
              let marker = text.range(of: ideRequestMarker)
        else { return text }
        return String(text[marker.upperBound...])
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static let ideContextMarker = "# Context from my IDE setup:"
    static let ideRequestMarker = "## My request for Codex:"

    // MARK: - Transcript

    public func parseTranscript(fileURL: URL, range: Range<Int>?) throws -> TranscriptDocument {
        var messages: [SessionMessage] = []
        var seq = 0
        let didRead = JSONLLineScanner.forEachLine(in: fileURL) { lineData in
            guard let obj = SessionParsing.json(lineData),
                  obj["type"] as? String == "response_item",
                  let payload = obj["payload"] as? [String: Any]
            else { return }

            let timestamp = SessionParsing.date(obj["timestamp"])
            let role: SessionRole
            let text: String
            switch payload["type"] as? String {
            case "message":
                role = ClaudeSessionAdapter.role(payload["role"] as? String)
                text = SessionParsing.extractText(payload["content"])
            case "function_call":
                role = .tool
                let name = (payload["name"] as? String) ?? "tool"
                let arguments = SessionParsing.string(payload["arguments"])
                text = arguments.map { "[Tool: \(name)]\n\($0)" } ?? "[Tool: \(name)]"
            case "function_call_output":
                role = .tool
                text = SessionParsing.extractText(payload["output"])
            default:
                return
            }
            guard !text.isEmpty else { return }
            messages.append(SessionMessage(seq: seq, role: role, text: text, timestamp: timestamp))
            seq += 1
        }
        guard didRead else { throw SessionParseError.unreadable(fileURL.lastPathComponent) }
        return SessionTranscriptSlicing.document(messages: messages, range: range)
    }

    // MARK: - Deletion

    public func deletionPlan(for summary: SessionSummary, homeDirectory: String) throws -> SessionDeletionPlan {
        SessionDeletionPlan(
            provider: .codex,
            pathsToRemove: [summary.sourcePath],
            validationSourcePath: summary.sourcePath,
            expectedSessionID: summary.sessionID
        )
    }
}
