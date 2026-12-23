import Foundation

/// Metadata and main JSONL exports written by both Grok Build hosts.
enum GrokHostSessionReader {
    enum Store: String, Sendable {
        case cli = "agent-host"
        case desktop = "agent-host-daemon"

        func sessionsRoot(home: URL) -> URL? {
            SessionPathGuard.resolve(home, [".grok", rawValue, "sessions"], leaf: .directory)
        }
    }

    struct Card: Decodable {
        let schemaVersion: Int
        let sessionId: String
        let origin: String
        let createdAtMs: Int64
        let updatedAtMs: Int64?
        let title: String?
        let isArchived: Bool
        let workspacePaths: [String]?
        let latestRootBlobIdHex: String

        var migrated: Bool { origin == "migrated-from-renderer-cas" }
    }

    /// One-pass mapping from session id to its unique transcript export under
    /// `~/.grok/<store>/projects/*/agent-transcripts/<id>/<id>.jsonl`.
    struct TranscriptMap: Sendable {
        fileprivate enum Entry: Sendable {
            case unique(URL)
            case ambiguous
        }

        private let entries: [String: Entry]

        static let empty = TranscriptMap(entries: [:])

        fileprivate init(entries: [String: Entry]) {
            self.entries = entries
        }

        func url(forSessionID id: String) -> URL? {
            if case let .unique(url) = entries[id] { return url }
            return nil
        }

        func url(forMetadata metadata: URL) -> URL? {
            guard GrokHostSessionReader.isMetadataFile(metadata) else { return nil }
            let id = metadata.deletingLastPathComponent().lastPathComponent
            return url(forSessionID: id)
        }
    }

    /// Per-round scan snapshot shared across discovery and fingerprinting so
    /// a refresh enumerates project directories once instead of once per
    /// session.
    struct ScanContext: Sendable {
        let cliTranscripts: TranscriptMap
        let desktopTranscripts: TranscriptMap
        let desktopMigratedLegacy: [String: URL]
    }

    static let activeVariant = "grok-host:active"
    static let archivedVariant = "grok-host:archived"
    static let metadataName = "meta.json"
    private static let maxMetadataBytes = 64 * 1024
    /// Bounds matching `CursorAgentTranscript`.
    static let maxProjects = CursorAgentTranscript.maxProjects
    static let maxSessions = CursorAgentTranscript.maxTranscripts

    /// Optional test hook invoked each time a directory is enumerated.
    private static let metricsLock = NSLock()
    private nonisolated(unsafe) static var _directoryEnumerationObserver: (@Sendable () -> Void)?

    private static func swapDirectoryEnumerationObserver(
        _ observer: (@Sendable () -> Void)?
    ) -> (@Sendable () -> Void)? {
        metricsLock.withLock {
            let previous = _directoryEnumerationObserver
            _directoryEnumerationObserver = observer
            return previous
        }
    }

    static func withDirectoryEnumerationObserver<T>(
        _ observer: @escaping @Sendable () -> Void,
        body: () async throws -> T
    ) async rethrows -> T {
        let previous = swapDirectoryEnumerationObserver(observer)
        defer { _ = swapDirectoryEnumerationObserver(previous) }
        return try await body()
    }

    private static func recordDirectoryEnumeration() {
        let observer = metricsLock.withLock { _directoryEnumerationObserver }
        observer?()
    }

    static func discover(home: URL, store: Store) -> [URL] {
        guard let root = store.sessionsRoot(home: home) else { return [] }
        var out: [URL] = []
        for entry in directories(in: root) {
            guard let file = SessionPathGuard.resolve(root, [entry, metadataName]) else { continue }
            out.append(file)
            if out.count >= maxSessions { break }
        }
        return out
    }

    static func buildTranscriptMap(home: URL, store: Store) -> TranscriptMap {
        guard let projects = SessionPathGuard.resolve(
            home, [".grok", store.rawValue, "projects"], leaf: .directory
        ) else { return .empty }
        var entries: [String: TranscriptMap.Entry] = [:]
        var seen = 0
        for project in directories(in: projects).prefix(maxProjects) {
            guard let transcriptsDir = SessionPathGuard.resolve(
                projects, [project, "agent-transcripts"], leaf: .directory
            ) else { continue }
            for id in directories(in: transcriptsDir) {
                guard let file = SessionPathGuard.resolve(
                    transcriptsDir, [id, id + ".jsonl"]
                ) else { continue }
                if entries[id] != nil {
                    entries[id] = .ambiguous
                } else {
                    entries[id] = .unique(file)
                }
                seen += 1
                if seen >= maxSessions {
                    return TranscriptMap(entries: entries)
                }
            }
        }
        return TranscriptMap(entries: entries)
    }

    static func store(of url: URL) -> Store? {
        guard url.isFileURL, !url.pathComponents.contains(".."),
              url.lastPathComponent == metadataName,
              SessionPathGuard.ancestor(of: url, levels: 2).lastPathComponent == "sessions",
              SessionPathGuard.ancestor(of: url, levels: 4).lastPathComponent == ".grok"
        else { return nil }
        return Store(rawValue: SessionPathGuard.ancestor(of: url, levels: 3).lastPathComponent)
    }

    static func isMetadataFile(_ url: URL) -> Bool {
        guard let store = store(of: url) else { return false }
        return SessionPathGuard.isUnlinked(url, belowAnchor: [".grok", store.rawValue, "sessions"])
    }

    static func card(at url: URL) throws -> Card {
        guard isMetadataFile(url), let handle = try? FileHandle(forReadingFrom: url)
        else { throw SessionParseError.unreadable(url.lastPathComponent) }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: maxMetadataBytes + 1), !data.isEmpty
        else { throw SessionParseError.unreadable(url.lastPathComponent) }
        guard data.count <= maxMetadataBytes else {
            throw SessionParseError.invalidFormat(url.lastPathComponent)
        }
        // Incomplete or truncated JSON indicates a concurrent write in progress;
        // preserve any previously indexed row until the write completes.
        guard (try? JSONSerialization.jsonObject(with: data)) != nil else {
            throw SessionParseError.unreadable(url.lastPathComponent)
        }
        guard let card = try? JSONDecoder().decode(Card.self, from: data),
              card.schemaVersion == 1, !card.origin.isEmpty, !card.latestRootBlobIdHex.isEmpty,
              card.sessionId == url.deletingLastPathComponent().lastPathComponent
        else { throw SessionParseError.invalidFormat(url.lastPathComponent) }
        return card
    }

    static func summary(at url: URL, provider: SessionProvider, body: URL?) throws -> SessionSummary {
        let card = try card(at: url)
        let created = Date(timeIntervalSince1970: Double(card.createdAtMs) / 1_000)
        let project = card.workspacePaths.flatMap { paths in
            paths.count == 1 && paths[0].hasPrefix("/") ? paths[0] : nil
        }
        return SessionSummary(
            provider: provider,
            sessionID: card.sessionId,
            providerVariant: card.isArchived ? archivedVariant : activeVariant,
            harness: provider.defaultHarness,
            title: SessionParsing.display(card.title, limit: SessionParsing.titleLimit),
            projectDir: project,
            createdAt: created,
            lastActiveAt: card.updatedAtMs.map { Date(timeIntervalSince1970: Double($0) / 1_000) } ?? created,
            sourcePath: url.path,
            sizeBytes: SessionParsing.fileSize(url) + (body.map(SessionParsing.fileSize) ?? 0)
        )
    }

    static func transcriptURL(for metadata: URL) -> URL? {
        guard let store = store(of: metadata), isMetadataFile(metadata) else { return nil }
        let home = SessionPathGuard.ancestor(of: metadata, levels: 5)
        guard let projects = SessionPathGuard.resolve(
            home, [".grok", store.rawValue, "projects"], leaf: .directory
        ) else { return nil }
        let id = metadata.deletingLastPathComponent().lastPathComponent
        var match: URL?
        for project in directories(in: projects).prefix(maxProjects) {
            guard let file = SessionPathGuard.resolve(
                projects, [project, "agent-transcripts", id, id + ".jsonl"]
            ) else { continue }
            // A duplicate export does not establish which project's log is authoritative.
            guard match == nil else { return nil }
            match = file
        }
        return match
    }

    static func isTranscriptFile(_ url: URL) -> Bool {
        guard CursorAgentTranscript.isTranscript(url),
              let store = Store(rawValue: SessionPathGuard.ancestor(of: url, levels: 5).lastPathComponent)
        else { return false }
        return SessionPathGuard.isUnlinked(url, belowAnchor: [".grok", store.rawValue, "projects"])
    }

    /// `mtimeNanos` stays a true timestamp (`max(card, body)`), while `size`
    /// carries a 64-bit FNV-1a digest of both files' stats and the resolved
    /// body path so body-source switches and meta-only edits are never missed.
    static func fingerprint(metadata: URL, body: URL?) -> SessionChangeFingerprint? {
        guard isMetadataFile(metadata),
              let card = try? SessionChangeFingerprint.statFingerprint(metadata.path).get()
        else { return nil }
        let bodyFingerprint = body.flatMap { SessionChangeFingerprint.file(at: $0) }
        let latestMtime = max(card.mtimeNanos, bodyFingerprint?.mtimeNanos ?? card.mtimeNanos)
        let bodyIdentity = body.map { SessionPathGuard.pathComponents($0).joined(separator: "/") } ?? ""
        let marker = [
            String(card.mtimeNanos),
            String(card.size),
            bodyIdentity,
            String(bodyFingerprint?.mtimeNanos ?? 0),
            String(bodyFingerprint?.size ?? 0),
        ].joined(separator: "\u{1F}")
        return SessionChangeFingerprint(
            mtimeNanos: latestMtime,
            size: Int64(bitPattern: DevinSessionAdapter.fnv1a64(marker))
        )
    }

    /// True on-disk byte count for refresh-budget admission (distinct from the
    /// hashed `fingerprint.size`).
    static func sourceSize(metadata: URL, body: URL?) -> Int64? {
        guard isMetadataFile(metadata),
              let card = try? SessionChangeFingerprint.statFingerprint(metadata.path).get()
        else { return nil }
        let bodySize = body.flatMap { SessionChangeFingerprint.file(at: $0)?.size } ?? 0
        return card.size + bodySize
    }

    static func directories(in root: URL) -> [String] {
        guard SessionParsing.isRealDirectory(root) else { return [] }
        recordDirectoryEnumeration()
        return ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [])
            .filter { !$0.hasPrefix(".") && SessionPathGuard.resolve(root, [$0], leaf: .directory) != nil }
            .sorted()
    }
}
