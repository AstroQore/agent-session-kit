import Darwin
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

    struct DiscoveryResult: Sendable {
        let files: [URL]
        let truncated: Bool
    }

    struct ScanLimits: Sendable {
        let maxProjects: Int
        let maxSessions: Int

        static let `default` = ScanLimits(
            maxProjects: GrokHostSessionReader.maxProjects,
            maxSessions: GrokHostSessionReader.maxSessions
        )
    }

    struct BoundedDirectoryList: Sendable {
        let names: [String]
        let truncated: Bool
    }

    /// One-pass mapping from session id to its unique transcript export under
    /// `~/.grok/<store>/projects/*/agent-transcripts/<id>/<id>.jsonl`.
    struct TranscriptMap: Sendable {
        enum LookupResult: Equatable, Sendable {
            case unique(URL)
            case partial(URL)
            case ambiguous
            case missing
            case unknown

            var readableURL: URL? {
                switch self {
                case let .unique(url), let .partial(url): return url
                case .ambiguous, .missing, .unknown: return nil
                }
            }

            var isScanIncomplete: Bool {
                switch self {
                case .partial, .unknown: return true
                case .unique, .ambiguous, .missing: return false
                }
            }
        }

        fileprivate enum Entry: Sendable {
            case unique(URL)
            case ambiguous
        }

        private let entries: [String: Entry]
        let truncated: Bool

        static let empty = TranscriptMap(entries: [:], truncated: false)

        fileprivate init(entries: [String: Entry], truncated: Bool) {
            self.entries = entries
            self.truncated = truncated
        }

        /// Returns the unique transcript export URL only when the scan completed
        /// without truncation. When `truncated` is true, an unscanned project
        /// could contain another export for the same session id, so uniqueness
        /// is unknown and this returns `nil` for every session.
        func url(forSessionID id: String) -> URL? {
            guard !truncated else { return nil }
            if case let .unique(url) = entries[id] { return url }
            return nil
        }

        func url(forMetadata metadata: URL) -> URL? {
            guard GrokHostSessionReader.isMetadataFile(metadata) else { return nil }
            let id = metadata.deletingLastPathComponent().lastPathComponent
            return url(forSessionID: id)
        }

        func lookup(forSessionID id: String) -> LookupResult {
            switch entries[id] {
            case let .unique(url):
                return truncated ? .partial(url) : .unique(url)
            case .ambiguous:
                return .ambiguous
            case nil:
                return truncated ? .unknown : .missing
            }
        }

        func lookup(forMetadata metadata: URL) -> LookupResult {
            guard GrokHostSessionReader.isMetadataFile(metadata) else { return .missing }
            let id = metadata.deletingLastPathComponent().lastPathComponent
            return lookup(forSessionID: id)
        }
    }

    /// Per-round scan snapshot shared across discovery, fingerprinting,
    /// candidate refresh, and migration pruning so a refresh enumerates
    /// project directories once instead of once per session.
    struct ScanContext: Sendable {
        let cliTranscripts: TranscriptMap
        let desktopTranscripts: TranscriptMap
        let desktopFallbackLegacy: [String: URL]
        let desktopMigrationReplacements: [[String]: URL]
        let desktopFallbackTruncated: Bool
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

    static func discover(
        home: URL,
        store: Store,
        maxSessions: Int = maxSessions
    ) -> DiscoveryResult {
        guard maxSessions > 0, let root = store.sessionsRoot(home: home),
              SessionParsing.isRealDirectory(root)
        else { return DiscoveryResult(files: [], truncated: false) }
        recordDirectoryEnumeration()
        guard let dir = opendir(root.path) else {
            return DiscoveryResult(files: [], truncated: false)
        }
        defer { closedir(dir) }

        var out: [URL] = []
        var truncated = false
        while let entry = readdir(dir) {
            guard let name = directoryEntryName(entry), !name.hasPrefix(".") else { continue }
            guard let file = SessionPathGuard.resolve(root, [name, metadataName]) else { continue }
            if out.count >= maxSessions {
                truncated = true
                break
            }
            out.append(file)
        }
        out.sort { $0.path < $1.path }
        return DiscoveryResult(files: out, truncated: truncated)
    }

    static func buildTranscriptMap(
        home: URL,
        store: Store,
        maxProjects: Int = maxProjects,
        maxSessions: Int = maxSessions
    ) -> TranscriptMap {
        guard maxProjects > 0, maxSessions > 0,
              let projects = SessionPathGuard.resolve(
                  home, [".grok", store.rawValue, "projects"], leaf: .directory
              )
        else { return .empty }
        let projectList = directories(in: projects, limit: maxProjects)
        var entries: [String: TranscriptMap.Entry] = [:]
        var seen = 0
        var truncated = projectList.truncated
        for project in projectList.names {
            guard let transcriptsDir = SessionPathGuard.resolve(
                projects, [project, "agent-transcripts"], leaf: .directory
            ) else { continue }
            guard SessionParsing.isRealDirectory(transcriptsDir) else { continue }
            recordDirectoryEnumeration()
            guard let dir = opendir(transcriptsDir.path) else { continue }
            defer { closedir(dir) }
            while let entry = readdir(dir) {
                guard let id = directoryEntryName(entry), !id.hasPrefix(".") else { continue }
                guard let file = SessionPathGuard.resolve(
                    transcriptsDir, [id, id + ".jsonl"]
                ) else { continue }
                if seen >= maxSessions {
                    truncated = true
                    return TranscriptMap(entries: entries, truncated: true)
                }
                if entries[id] != nil {
                    entries[id] = .ambiguous
                } else {
                    entries[id] = .unique(file)
                }
                seen += 1
            }
        }
        return TranscriptMap(entries: entries, truncated: truncated)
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

    /// True only when `url` is a readable host `meta.json` card whose decoded
    /// `sessionId` explicitly disagrees with its parent directory name.
    static func hasConfirmedSessionIDMismatch(at url: URL) -> Bool {
        guard isMetadataFile(url), let handle = try? FileHandle(forReadingFrom: url) else {
            return false
        }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: maxMetadataBytes + 1),
              !data.isEmpty, data.count <= maxMetadataBytes,
              let card = try? JSONDecoder().decode(Card.self, from: data),
              card.schemaVersion == 1, !card.origin.isEmpty, !card.latestRootBlobIdHex.isEmpty
        else { return false }
        return card.sessionId != url.deletingLastPathComponent().lastPathComponent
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

    static func transcriptLookup(
        for metadata: URL,
        maxProjects: Int = maxProjects
    ) -> TranscriptMap.LookupResult {
        guard let store = store(of: metadata), isMetadataFile(metadata) else { return .missing }
        let home = SessionPathGuard.ancestor(of: metadata, levels: 5)
        guard let projects = SessionPathGuard.resolve(
            home, [".grok", store.rawValue, "projects"], leaf: .directory
        ) else { return .missing }
        let id = metadata.deletingLastPathComponent().lastPathComponent
        let projectList = directories(in: projects, limit: maxProjects)
        var match: URL?
        for project in projectList.names {
            guard let file = SessionPathGuard.resolve(
                projects, [project, "agent-transcripts", id, id + ".jsonl"]
            ) else { continue }
            // A duplicate export does not establish which project's log is authoritative.
            guard match == nil else { return .ambiguous }
            match = file
        }
        if let match {
            return projectList.truncated ? .partial(match) : .unique(match)
        }
        return projectList.truncated ? .unknown : .missing
    }

    static func transcriptURL(for metadata: URL, maxProjects: Int = maxProjects) -> URL? {
        transcriptLookup(for: metadata, maxProjects: maxProjects).readableURL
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

    /// Streams direct child directory names via `opendir`/`readdir`, stopping
    /// once `limit` real (non-hidden, non-symlink) child directories are
    /// collected (plus one lookahead to detect truncation), then sorts only
    /// the collected subset.
    static func directories(in root: URL, limit: Int = Int.max) -> BoundedDirectoryList {
        guard limit > 0, SessionParsing.isRealDirectory(root) else {
            return BoundedDirectoryList(names: [], truncated: false)
        }
        recordDirectoryEnumeration()
        guard let dir = opendir(root.path) else {
            return BoundedDirectoryList(names: [], truncated: false)
        }
        defer { closedir(dir) }

        var names: [String] = []
        var truncated = false
        while let entry = readdir(dir) {
            guard let name = directoryEntryName(entry), !name.hasPrefix(".") else { continue }
            guard SessionPathGuard.resolve(root, [name], leaf: .directory) != nil else { continue }
            if names.count >= limit {
                truncated = true
                break
            }
            names.append(name)
        }
        names.sort()
        return BoundedDirectoryList(names: names, truncated: truncated)
    }

    static func directoryEntryName(_ entry: UnsafeMutablePointer<dirent>) -> String? {
        let name = withUnsafePointer(to: entry.pointee.d_name) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: Int(NAME_MAX) + 1) {
                String(cString: $0)
            }
        }
        return name.isEmpty ? nil : name
    }
}
