import Foundation

/// Metadata and main JSONL exports written by both Grok Build hosts.
enum GrokHostSessionReader {
    enum Store: String {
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

    static let activeVariant = "grok-host:active"
    static let archivedVariant = "grok-host:archived"
    static let metadataName = "meta.json"
    private static let maxMetadataBytes = 64 * 1024

    static func discover(home: URL, store: Store) -> [URL] {
        guard let root = store.sessionsRoot(home: home) else { return [] }
        return directories(in: root).compactMap {
            SessionPathGuard.resolve(root, [$0, metadataName])
        }
    }

    static func store(of url: URL) -> Store? {
        guard url.isFileURL, !url.pathComponents.contains(".."),
              url.lastPathComponent == metadataName,
              SessionPathGuard.ancestor(of: url, levels: 2).lastPathComponent == "sessions",
              SessionPathGuard.ancestor(of: url, levels: 4).lastPathComponent == ".grok"
        else { return nil }
        return Store(rawValue: SessionPathGuard.ancestor(of: url, levels: 3).lastPathComponent)
    }

    private static func isMetadataFile(_ url: URL) -> Bool {
        guard let store = store(of: url) else { return false }
        return SessionPathGuard.isUnlinked(url, belowAnchor: [".grok", store.rawValue, "sessions"])
    }

    static func card(at url: URL) throws -> Card {
        guard isMetadataFile(url), let handle = try? FileHandle(forReadingFrom: url)
        else { throw SessionParseError.unreadable(url.lastPathComponent) }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: maxMetadataBytes + 1),
              data.count <= maxMetadataBytes,
              let card = try? JSONDecoder().decode(Card.self, from: data),
              card.schemaVersion == 1, !card.origin.isEmpty, !card.latestRootBlobIdHex.isEmpty,
              card.sessionId == url.deletingLastPathComponent().lastPathComponent
        else { throw SessionParseError.invalidFormat(url.lastPathComponent) }
        return card
    }

    static func summary(at url: URL, provider: SessionProvider) throws -> SessionSummary {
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
            sizeBytes: SessionParsing.fileSize(url) + (transcriptURL(for: url).map(SessionParsing.fileSize) ?? 0)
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
        for project in directories(in: projects) {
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

    static func fingerprint(metadata: URL, body: URL?) -> SessionChangeFingerprint? {
        guard isMetadataFile(metadata),
              let card = try? SessionChangeFingerprint.statFingerprint(metadata.path).get()
        else { return nil }
        guard let body, let transcript = try? SessionChangeFingerprint.statFingerprint(body.path).get() else { return card }
        return SessionChangeFingerprint(mtimeNanos: card.mtimeNanos &+ transcript.mtimeNanos,
                                        size: card.size &+ transcript.size)
    }

    static func directories(in root: URL) -> [String] {
        guard SessionParsing.isRealDirectory(root) else { return [] }
        return ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [])
            .filter { !$0.hasPrefix(".") && SessionPathGuard.resolve(root, [$0], leaf: .directory) != nil }
            .sorted()
    }
}
