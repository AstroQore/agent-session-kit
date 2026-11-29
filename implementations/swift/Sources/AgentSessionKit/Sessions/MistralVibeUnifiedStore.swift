import CryptoKit
import Foundation

/// Mistral Vibe 3.1's unified session store: one directory per session at
/// `~/.vibe/logs/session/unified/<session id>/`. Not a published format; what
/// follows is what `store_format` `mistral.vibe.unified-session-store/v1`
/// (minor 4 and 10 seen) writes, and the reader refuses to interpret any
/// other major version.
///
/// ```text
/// unified/<id>/
///     CURRENT                     {store_format, store_format_minor, session_id,
///                                  generation, snapshot_sequence, manifest_sha256}
///     meta.json                   optional; the legacy layout's meta.json shape
///     generations/<N>/manifest.json
///         {session_id, generation, snapshot_sequence, created_at, execution_state,
///          checkpoint / projection_state / runtime_state: {path, sha256, chunks[]},
///          recovery_journal_segment: {path, first_sequence}}
///     generations/<N>/projection-state.json
///         {projection_state_version, session_id,
///          snapshot: {format: "harness.public-session-state/v1",
///                     session: {id, title, titleSource, preview, createdAt, updatedAt (ms),
///                               parentSessionId, rootSessionId, status,
///                               tokenUsage {inputTokens, cachedInputTokens, outputTokens,
///                                           totalTokens}},
///                     history: {entries: [], range}, latestTurn, turnQueue}}
///     generations/<N>/runtime-state.json
///         {identity {session_id, parent_session_id, root_session_id, depth, kind},
///          session_metadata {cwd, active_model, parent_session_id, …}, …}
///     generations/<N>/checkpoint.json   the model's context, not the user's view
///     chunks/<sha256>.json        content-addressed JSON arrays a manifest part lists
///     journal/<N>.jsonl           {sequence, type, payload, record_sha256, …}
/// ```
///
/// `CURRENT` names the live generation. Its `projection_state.chunks` are the
/// history the user sees, entry by entry, as the projection snapshot's
/// format promises: `{type: "message", role, content[{type: "text", text}]}`,
/// `{type: "effect", title, text, detail {kind: "tool", toolName},
/// state {outputText}}`, and `{type: "reasoning"}`, each with an `id` and a
/// millisecond `createdAt`. Records the journal appended after the snapshot
/// (`sequence > snapshot_sequence`, `type: "projection_delta"`,
/// `payload.delta[] {op: "append_entry", entry}`) are the turn still in
/// flight; they are folded in by entry id. A chunk is named by the SHA-256 of
/// its bytes (trailing newline excluded) and one that does not match is
/// skipped rather than trusted.
///
/// What the store cannot answer: a model id. `active_model` is the alias the
/// session was started with, which the legacy layout resolves through
/// `meta.json`'s config; only `meta.json`'s `config.model_name` is a model
/// id, and most unified sessions have no `meta.json`. Usage is a running
/// total for the whole session (`tokenUsage`), not per call, and
/// `inputTokens` there includes the cached part.
enum MistralVibeUnifiedStore {
    static let directoryName = "unified"
    static let currentFileName = "CURRENT"
    static let metadataFileName = "meta.json"
    static let supportedStoreFormat = "mistral.vibe.unified-session-store/v1"
    static let supportedProjectionFormat = "harness.public-session-state/v1"

    // MARK: - Limits

    /// `CURRENT` and a manifest are a few hundred bytes.
    static let maxPointerBytes: Int64 = 64 * 1024
    /// `runtime-state.json` carries tool catalogues and policy lists.
    static let maxStateBytes: Int64 = 16 * 1024 * 1024
    /// One history chunk.
    static let maxChunkBytes: Int64 = 32 * 1024 * 1024
    /// History bytes read for one transcript, across every chunk.
    static let maxHistoryBytes: Int64 = 64 * 1024 * 1024
    /// One journal record; a bigger one is skipped, not buffered.
    static let maxJournalLineBytes = 4 * 1024 * 1024
    /// History bytes a *list row* may read (chunks plus journal). Past it the
    /// row keeps what the pointer, `meta.json`, and the snapshot say and
    /// leaves the reply and message count empty; the transcript reads up to
    /// `maxHistoryBytes`.
    static let metadataHistoryBytes: Int64 = 1 << 20
    /// Journal records examined for the in-flight turn.
    static let maxJournalRecords = 50_000
    /// Journal files folded into a change fingerprint.
    static let maxJournalFiles = 64
    static let maxSessions = 20_000

    // MARK: - Discovery

    /// `<root>/unified/<id>/CURRENT` for every session directory, without
    /// following a link.
    static func discover(root: URL) -> [URL] {
        let unified = root.appendingPathComponent(directoryName, isDirectory: true)
        guard SessionParsing.isRealDirectory(root), SessionParsing.isRealDirectory(unified),
              let children = try? FileManager.default.contentsOfDirectory(
                at: unified,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
              )
        else { return [] }
        return children.compactMap { directory -> URL? in
            guard isDirectory(directory), isUsableSessionID(directory.lastPathComponent) else { return nil }
            let current = directory.appendingPathComponent(currentFileName)
            return isSafe(current) ? current : nil
        }
        .sorted { $0.path < $1.path }
        .prefix(maxSessions)
        .map { $0 }
    }

    static func isDirectory(_ url: URL) -> Bool {
        SessionParsing.isRealDirectory(url)
    }

    /// Whether `url` — anything under `<root>/unified/` — can be read without
    /// following a link at any level from the provider's root down: every
    /// component below `<root>` is `lstat`-ed on its own (see
    /// `SessionPathGuard`). Session ids are hex, generations decimal, and
    /// chunk names hex, so the last `unified` component is the store's.
    static func isSafe(_ url: URL, leaf: SessionPathGuard.Leaf = .file) -> Bool {
        SessionPathGuard.isUnlinked(url, belowAnchor: storeAnchor, leaf: leaf)
    }

    /// `~/.vibe/logs/session/unified`, relative to the home.
    static let storeAnchor = [".vibe", "logs", "session", directoryName]

    /// `…/unified/<id>/CURRENT`.
    static func isCurrentFile(_ url: URL) -> Bool {
        url.lastPathComponent == currentFileName
            && url.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent == directoryName
    }

    /// Vibe's ids are UUIDs; the directory name is used to build paths, so
    /// anything else is not followed.
    static func isUsableSessionID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 64
            && id.unicodeScalars.allSatisfy { hexAndDash.contains($0) }
    }

    /// A generation directory name: zero-padded decimal.
    static func isGenerationName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 32 && name.unicodeScalars.allSatisfy { digits.contains($0) }
    }

    /// A chunk reference: a lowercase SHA-256 hex digest.
    static func isChunkReference(_ name: String) -> Bool {
        name.count == 64 && name.unicodeScalars.allSatisfy { lowerHex.contains($0) }
    }

    private static let hexAndDash = CharacterSet(charactersIn: "0123456789abcdefABCDEF-")
    private static let digits = CharacterSet(charactersIn: "0123456789")
    private static let lowerHex = CharacterSet(charactersIn: "0123456789abcdef")

    // MARK: - Change fingerprint

    /// `CURRENT`, `meta.json`, and every journal segment: a new generation
    /// rewrites `CURRENT`, a rename rewrites `meta.json`, and a turn in
    /// flight appends to the journal before either moves.
    static func changeFingerprint(current: URL) -> SessionChangeFingerprint? {
        guard var fingerprint = SessionChangeFingerprint.file(at: current) else { return nil }
        let directory = current.deletingLastPathComponent()
        let meta = directory.appendingPathComponent(metadataFileName)
        if isSafe(meta) { fingerprint = fingerprint.folding(SessionChangeFingerprint.file(at: meta)) }
        let journal = directory.appendingPathComponent("journal", isDirectory: true)
        guard isSafe(journal, leaf: .directory) else { return fingerprint }
        let segments = ((try? FileManager.default.contentsOfDirectory(atPath: journal.path)) ?? [])
            .filter { $0.hasSuffix(".jsonl") }
            .sorted()
            .suffix(maxJournalFiles)
        for name in segments where isSafe(journal.appendingPathComponent(name)) {
            fingerprint = fingerprint.folding(
                SessionChangeFingerprint.file(at: journal.appendingPathComponent(name))
            )
        }
        return fingerprint
    }

    // MARK: - Reading

    /// What `CURRENT` says, and whether this build understands the store.
    struct Pointer {
        let sessionID: String?
        let storeFormat: String?
        let generation: String?
        let snapshotSequence: Int64?

        var isSupported: Bool { storeFormat == MistralVibeUnifiedStore.supportedStoreFormat }
    }

    static func pointer(_ current: URL) throws -> Pointer {
        guard isSafe(current),
              SessionParsing.fileSize(current) <= maxPointerBytes,
              let object = SessionParsing.jsonObject(at: current)
        else { throw SessionParseError.unreadable(currentFileName) }
        return Pointer(
            sessionID: SessionParsing.string(object["session_id"]),
            storeFormat: SessionParsing.string(object["store_format"]),
            generation: SessionParsing.string(object["generation"]),
            snapshotSequence: (object["snapshot_sequence"] as? NSNumber)?.int64Value
        )
    }

    /// One bounded JSON object at `url`, never through a link.
    static func object(at url: URL, limit: Int64) -> [String: Any]? {
        guard isSafe(url), SessionParsing.fileSize(url) <= limit else { return nil }
        return SessionParsing.jsonObject(at: url)
    }

    static func generationDirectory(_ sessionDirectory: URL, _ generation: String) -> URL? {
        guard isGenerationName(generation) else { return nil }
        let directory = sessionDirectory
            .appendingPathComponent("generations", isDirectory: true)
            .appendingPathComponent(generation, isDirectory: true)
        return isSafe(directory, leaf: .directory) ? directory : nil
    }

    // MARK: - Metadata

    static func summary(current: URL) throws -> SessionSummary {
        guard isCurrentFile(current) else {
            throw SessionParseError.invalidFormat("\(current.lastPathComponent): not a unified session pointer")
        }
        let directory = current.deletingLastPathComponent()
        let directoryID = directory.lastPathComponent
        guard isUsableSessionID(directoryID), isDirectory(directory) else {
            throw SessionParseError.invalidFormat("\(directoryID): not a session directory")
        }
        let pointer = try pointer(current)
        if let id = pointer.sessionID, id != directoryID {
            throw SessionParseError.invalidFormat("\(directoryID): directory is not named after the session id")
        }

        // `meta.json` follows the legacy layout's documented shape whatever
        // the store version, so it is read in every case.
        let meta = object(at: directory.appendingPathComponent(metadataFileName),
                          limit: MistralVibeSessionAdapter.maxMetadataBytes)
        if let metaID = SessionParsing.string(meta?["session_id"]), metaID != directoryID {
            throw SessionParseError.invalidFormat("\(metadataFileName): belongs to another session")
        }

        var snapshotSession: [String: Any]?
        var runtimeMetadata: [String: Any]?
        var runtimeIdentity: [String: Any]?
        var history: History?
        if pointer.isSupported, let generation = pointer.generation,
           let generationDirectory = generationDirectory(directory, generation) {
            let projection = object(
                at: generationDirectory.appendingPathComponent("projection-state.json"), limit: maxStateBytes
            )
            let snapshot = projection?["snapshot"] as? [String: Any]
            if SessionParsing.string(snapshot?["format"]) == supportedProjectionFormat {
                snapshotSession = snapshot?["session"] as? [String: Any]
            }
            let runtime = object(
                at: generationDirectory.appendingPathComponent("runtime-state.json"), limit: maxStateBytes
            )
            runtimeMetadata = runtime?["session_metadata"] as? [String: Any]
            runtimeIdentity = runtime?["identity"] as? [String: Any]
            history = try? self.history(sessionDirectory: directory, pointer: pointer, budget: metadataHistoryBytes)
        }

        let environment = meta?["environment"] as? [String: Any]
        let parentID = SessionParsing.firstString(
            meta?["parent_session_id"],
            snapshotSession?["parentSessionId"],
            runtimeIdentity?["parent_session_id"],
            runtimeMetadata?["parent_session_id"]
        )
        let firstPrompt = history?.messages.first { $0.role == .user }?.text
        // A history cut short by the list-row budget still has its first
        // prompt; its last reply and its count are not the session's.
        let complete = history.flatMap { $0.cut ? nil : $0 }
        let lastReply = complete?.messages.last { $0.role == .assistant }?.text
        let title = SessionParsing.firstString(
            meta?["title"],
            snapshotSession?["title"],
            firstPrompt.flatMap { HumanPromptText.instruction($0) ?? $0 },
            snapshotSession?["preview"]
        )
        let created = SessionParsing.date(meta?["start_time"])
            ?? SessionParsing.date(snapshotSession?["createdAt"])
            ?? SessionParsing.creationDate(directory)
        let lastActive = SessionParsing.date(snapshotSession?["updatedAt"])
            ?? SessionParsing.date(meta?["end_time"])
            ?? SessionParsing.modificationDate(current)

        return SessionSummary(
            provider: .mistralVibe,
            sessionID: directoryID,
            providerVariant: parentID.map { SessionSummary.subagentVariant(parentSessionID: $0) },
            harness: .mistralVibe,
            model: modelName(meta?["config"]),
            title: SessionParsing.display(title, limit: SessionParsing.titleLimit),
            summary: SessionParsing.display(lastReply, limit: SessionParsing.summaryLimit),
            projectDir: SessionParsing.firstString(
                environment?["working_directory"], runtimeMetadata?["cwd"], meta?["origin_directory"]
            ),
            createdAt: created,
            lastActiveAt: lastActive,
            sourcePath: current.path,
            sizeBytes: complete?.bytes ?? SessionParsing.fileSize(current),
            messageCount: complete.map { $0.messages.count } ?? SessionSummary.unknownMessageCount
        )
    }

    /// `config.model_name` (3.1's `meta.json`), else the legacy
    /// `models[active_model].name`. An alias alone is not a model id.
    static func modelName(_ config: Any?) -> String? {
        if let name = SessionParsing.string((config as? [String: Any])?["model_name"]) { return name }
        return MistralVibeSessionAdapter.model(in: config)
    }

    // MARK: - Transcript

    static func transcript(current: URL, range: Range<Int>?) throws -> TranscriptDocument {
        guard isCurrentFile(current) else {
            throw SessionParseError.invalidFormat("\(current.lastPathComponent): not a unified session pointer")
        }
        let directory = current.deletingLastPathComponent()
        let pointer = try pointer(current)
        guard pointer.isSupported else {
            throw SessionParseError.unsupportedVersion(
                "Mistral Vibe store format \(KitLog.sanitize(pointer.storeFormat ?? "unknown"))"
            )
        }
        let history = try history(sessionDirectory: directory, pointer: pointer)
        let document = SessionTranscriptSlicing.document(messages: history.messages, range: range)
        guard history.cut else { return document }
        return TranscriptDocument(
            messages: document.messages, totalMessageCount: document.totalMessageCount, truncated: true
        )
    }

    struct History {
        let messages: [SessionMessage]
        let bytes: Int64
        let cut: Bool
    }

    /// The projection's history entries, snapshot first, then the journal's
    /// in-flight appends, as transcript messages.
    static func history(
        sessionDirectory: URL, pointer: Pointer, budget: Int64 = maxHistoryBytes
    ) throws -> History {
        guard let generation = pointer.generation,
              let generationDirectory = generationDirectory(sessionDirectory, generation),
              let manifest = object(at: generationDirectory.appendingPathComponent("manifest.json"),
                                    limit: maxPointerBytes)
        else { throw SessionParseError.unreadable("manifest.json") }
        let projection = object(
            at: generationDirectory.appendingPathComponent("projection-state.json"), limit: maxStateBytes
        )
        let snapshot = projection?["snapshot"] as? [String: Any]
        guard SessionParsing.string(snapshot?["format"]) == supportedProjectionFormat else {
            throw SessionParseError.unsupportedVersion(
                "Mistral Vibe projection format \(KitLog.sanitize(SessionParsing.string(snapshot?["format"]) ?? "unknown"))"
            )
        }

        var entries: [[String: Any]] = []
        var seen: Set<String> = []
        var bytes: Int64 = 0
        var cut = false
        func take(_ entry: [String: Any]) {
            if let id = SessionParsing.string(entry["id"]) {
                guard seen.insert(id).inserted else { return }
            }
            entries.append(entry)
        }

        // Entries inlined in the snapshot, then the listed chunks.
        for entry in ((snapshot?["history"] as? [String: Any])?["entries"] as? [[String: Any]]) ?? [] {
            take(entry)
        }
        let chunksDirectory = sessionDirectory.appendingPathComponent("chunks", isDirectory: true)
        let references = isDirectory(chunksDirectory)
            ? ((manifest["projection_state"] as? [String: Any])?["chunks"] as? [Any]) ?? [] : []
        for case let reference as String in references {
            guard isChunkReference(reference) else { continue }
            let url = chunksDirectory.appendingPathComponent(reference + ".json")
            guard isSafe(url) else { continue }
            let size = SessionParsing.fileSize(url)
            guard size <= maxChunkBytes, bytes + size <= budget else {
                cut = true
                break
            }
            guard let data = try? Data(contentsOf: url, options: [.mappedIfSafe]),
                  chunk(data, matches: reference),
                  let array = (try? JSONSerialization.jsonObject(with: data)) as? [Any]
            else { continue }
            bytes += size
            for case let entry as [String: Any] in array { take(entry) }
        }

        // The turn the snapshot has not folded in yet.
        if let segment = (manifest["recovery_journal_segment"] as? [String: Any]).flatMap({
            SessionParsing.string($0["path"])
        }) {
            let name = URL(fileURLWithPath: segment).lastPathComponent
            let journal = sessionDirectory.appendingPathComponent("journal", isDirectory: true)
            let url = journal.appendingPathComponent(name)
            if !cut, name.hasSuffix(".jsonl"), isSafe(url) {
                let after = pointer.snapshotSequence ?? .min
                var records = 0
                // The same byte budget as the chunks, and a per-record cap:
                // a huge or newline-free record is skipped as it streams by.
                let scan = JSONLLineScanner.scanLines(
                    in: url, maxBytes: max(0, budget - bytes), maxLineBytes: maxJournalLineBytes
                ) { line in
                    records += 1
                    guard records <= maxJournalRecords else { cut = true; return false }
                    guard let record = SessionParsing.json(line),
                          SessionParsing.string(record["type"]) == "projection_delta",
                          let sequence = (record["sequence"] as? NSNumber)?.int64Value, sequence > after,
                          let delta = (record["payload"] as? [String: Any])?["delta"] as? [[String: Any]]
                    else { return true }
                    for change in delta where SessionParsing.string(change["op"]) == "append_entry" {
                        if let entry = change["entry"] as? [String: Any] { take(entry) }
                    }
                    return true
                }
                if !scan.opened || !scan.reachedEnd || scan.oversizedLines > 0 { cut = true }
                bytes += scan.bytesRead
            }
        }

        var messages: [SessionMessage] = []
        for entry in entries {
            guard let (role, text) = message(entry), !text.isEmpty else { continue }
            messages.append(SessionMessage(
                seq: messages.count, role: role, text: text, timestamp: SessionParsing.date(entry["createdAt"])
            ))
        }
        return History(messages: messages, bytes: bytes, cut: cut)
    }

    /// A chunk is named by the SHA-256 of its bytes without the trailing
    /// newline; one that does not match was torn or tampered with.
    static func chunk(_ data: Data, matches reference: String) -> Bool {
        var body = data[...]
        while body.last == 0x0A || body.last == 0x0D { body = body.dropLast() }
        let digest = SHA256.hash(data: body)
        return digest.map { String(format: "%02x", $0) }.joined() == reference
    }

    /// One history entry as a transcript message: a `message` by its role, a
    /// tool `effect` as `[Tool: name]` with its summary and output, and
    /// nothing for `reasoning` or a type this build has not seen.
    static func message(_ entry: [String: Any]) -> (SessionRole, String)? {
        switch SessionParsing.string(entry["type"]) {
        case "message":
            let text = SessionParsing.extractText(entry["content"])
            switch SessionParsing.string(entry["role"]) {
            case "user": return (.user, text)
            case "assistant": return (.assistant, text)
            case "system": return (.system, text)
            default: return (.other, text)
            }
        case "effect":
            let detail = entry["detail"] as? [String: Any]
            let name = SessionParsing.firstString(detail?["toolName"], entry["title"]) ?? "tool"
            var lines = ["[Tool: \(name)]"]
            if let text = SessionParsing.firstString(entry["text"], entry["title"]) { lines.append(text) }
            if let output = SessionParsing.string((entry["state"] as? [String: Any])?["outputText"]) {
                lines.append(SessionParsing.truncate(output, limit: 4_000))
            }
            return (.tool, lines.joined(separator: "\n"))
        default:
            return nil
        }
    }

    // MARK: - Usage

    /// The session's running total from the projection snapshot, as one
    /// record. `inputTokens` there includes the cached part, which is split
    /// out here.
    static func tokenUsage(current: URL) throws -> [SessionTokenUsage] {
        let directory = current.deletingLastPathComponent()
        let pointer = try pointer(current)
        guard pointer.isSupported else {
            throw SessionParseError.unsupportedVersion(
                "Mistral Vibe store format \(KitLog.sanitize(pointer.storeFormat ?? "unknown"))"
            )
        }
        guard let generation = pointer.generation,
              let generationDirectory = generationDirectory(directory, generation),
              let projection = object(at: generationDirectory.appendingPathComponent("projection-state.json"),
                                      limit: maxStateBytes),
              let snapshot = projection["snapshot"] as? [String: Any],
              SessionParsing.string(snapshot["format"]) == supportedProjectionFormat,
              let session = snapshot["session"] as? [String: Any],
              let usage = session["tokenUsage"] as? [String: Any]
        else { return [] }
        let input = SessionParsing.int(usage["inputTokens"]) ?? 0
        let cached = SessionParsing.int(usage["cachedInputTokens"]) ?? 0
        let meta = object(at: directory.appendingPathComponent(metadataFileName),
                          limit: MistralVibeSessionAdapter.maxMetadataBytes)
        return [SessionTokenUsage(
            timestamp: SessionParsing.date(session["updatedAt"]),
            model: modelName(meta?["config"]),
            inputTokens: max(0, input - cached),
            outputTokens: SessionParsing.int(usage["outputTokens"]) ?? 0,
            cacheReadTokens: cached,
            requestID: nil,
            isSessionTotal: true
        )]
    }
}
