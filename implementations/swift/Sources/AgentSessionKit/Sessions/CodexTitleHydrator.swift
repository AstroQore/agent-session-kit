import Foundation
import SQLite3

/// Resolves Codex thread titles, which live outside the rollout files.
///
/// Two sources, merged in this order (later wins):
///
/// 1. `~/.codex/session_index.jsonl` — one `{id, thread_name}` object
///    per thread, cheap to read and present on older installs.
/// 2. Codex's own state database. The `threads` table lives at
///    `~/.codex/sqlite/state_<N>.sqlite`, with `~/.codex/state_<N>.sqlite`
///    as the legacy location. Columns used: `id`, `title`, `cwd`.
///
/// Hydration is best-effort. A missing index, a locked database, or a
/// schema that has moved on again all degrade to "no titles" — never to
/// a thrown error, because a session list without titles is still a
/// usable session list.
///
/// The merge is cached and follows its sources: at most once per
/// `revalidationInterval` a lookup re-stats the side index and the state
/// database (with its `-wal`), and reloads the merge only when one of them
/// moved. A thread Codex named after the cache was filled therefore gets
/// its title on a later lookup, without re-reading either source per call.
public final class CodexTitleHydrator: @unchecked Sendable {
    public struct Thread: Hashable, Sendable {
        public let id: String
        public let title: String?
        public let cwd: String?
    }

    /// What a reload read, compared before the next one. `nil` members
    /// are sources that were absent.
    struct SourceSignature: Equatable {
        let sessionIndex: SessionChangeFingerprint?
        let stateDatabase: URL?
        let stateFingerprint: SessionChangeFingerprint?
    }

    /// How long a loaded merge is served before its sources are stat'ed
    /// again. A session indexed inside this window may keep its fallback
    /// title until its rollout next changes.
    public static let defaultRevalidationInterval: TimeInterval = 5

    private let homeDirectory: String
    private let revalidationInterval: TimeInterval
    private let lock = NSLock()
    private var cache: [String: Thread]?
    private var cacheSignature: SourceSignature?
    /// The state database's rows as last read successfully. A reload that
    /// cannot read the database merges these again, so the database keeps
    /// its precedence over the side index.
    private var stateRows: [Thread] = []
    private var lastValidated: TimeInterval?

    public init(
        homeDirectory: String = RealHomeDirectory.path,
        revalidationInterval: TimeInterval = CodexTitleHydrator.defaultRevalidationInterval
    ) {
        self.homeDirectory = homeDirectory
        self.revalidationInterval = max(0, revalidationInterval)
    }

    /// Thread record for a session id, loading both sources on first
    /// use and caching the merge.
    public func thread(for sessionID: String) -> Thread? {
        threads()[sessionID.lowercased()]
    }

    public func threads() -> [String: Thread] {
        lock.lock()
        defer { lock.unlock() }
        let now = ProcessInfo.processInfo.systemUptime
        if let cache, let lastValidated, now - lastValidated < revalidationInterval {
            return cache
        }
        let signature = Self.signature(homeDirectory: homeDirectory)
        lastValidated = now
        if let cache, signature == cacheSignature { return cache }
        // A reload adds to what this process already knew. A source that
        // could not be read this time (Codex holds the database, the file
        // is mid-rewrite) must not take a title off the list, and must not
        // hand the database's precedence to an older side-index name.
        let read = signature.stateDatabase.flatMap(Self.readStateThreads(at:))
        let databaseFailed = signature.stateDatabase != nil && read == nil
        if let read { stateRows = read }
        // No database is not a failed read: it is no longer a source.
        if signature.stateDatabase == nil { stateRows = [] }
        let loaded = Self.merge(
            sessionIndex: Self.sessionIndexThreads(homeDirectory: homeDirectory),
            state: stateRows
        )
        let merged = (cache ?? [:]).merging(loaded) { _, fresh in fresh }
        cache = merged
        // A failed read is not remembered as read: the next check, one
        // interval on, tries the database again even if nothing moved.
        cacheSignature = databaseFailed ? nil : signature
        return merged
    }

    /// Drop the cached merge so a later call re-reads both sources.
    public func invalidate() {
        lock.lock()
        cache = nil
        cacheSignature = nil
        stateRows = []
        lastValidated = nil
        lock.unlock()
    }

    /// Apply hydrated titles (and cwd, where the rollout header had
    /// none) to a batch of summaries.
    public func hydrate(_ summaries: [SessionSummary]) -> [SessionSummary] {
        let map = threads()
        guard !map.isEmpty else { return summaries }
        return summaries.map { summary in
            guard let thread = map[summary.sessionID.lowercased()] else { return summary }
            let title = SessionParsing.display(thread.title, limit: SessionParsing.titleLimit) ?? summary.title
            return summary.withTitle(title, projectDir: summary.projectDir ?? thread.cwd)
        }
    }

    // MARK: - Loading

    static func sessionIndexURL(homeDirectory: String) -> URL {
        URL(fileURLWithPath: homeDirectory).appendingPathComponent(".codex/session_index.jsonl")
    }

    /// Three `stat`s and two short directory listings; no file is opened.
    static func signature(homeDirectory: String) -> SourceSignature {
        let database = stateDatabaseURL(homeDirectory: homeDirectory)
        return SourceSignature(
            sessionIndex: try? SessionChangeFingerprint.statFingerprint(
                sessionIndexURL(homeDirectory: homeDirectory).path
            ).get(),
            stateDatabase: database,
            stateFingerprint: database.flatMap(SessionChangeFingerprint.file(at:))
        )
    }

    static func load(homeDirectory: String) -> [String: Thread] {
        load(homeDirectory: homeDirectory, stateDatabase: stateDatabaseURL(homeDirectory: homeDirectory))
    }

    static func load(homeDirectory: String, stateDatabase: URL?) -> [String: Thread] {
        merge(
            sessionIndex: sessionIndexThreads(homeDirectory: homeDirectory),
            state: stateDatabase.map(stateThreads(at:)) ?? []
        )
    }

    /// The side index, overlaid by the state database's rows.
    static func merge(sessionIndex: [String: Thread], state: [Thread]) -> [String: Thread] {
        var merged = sessionIndex
        for thread in state {
            let key = thread.id.lowercased()
            merged[key] = Thread(
                id: thread.id,
                title: thread.title ?? merged[key]?.title,
                cwd: thread.cwd ?? merged[key]?.cwd
            )
        }
        return merged
    }

    static func sessionIndexThreads(homeDirectory: String) -> [String: Thread] {
        let url = sessionIndexURL(homeDirectory: homeDirectory)
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        var out: [String: Thread] = [:]
        _ = JSONLLineScanner.forEachLine(in: url) { lineData in
            guard let obj = SessionParsing.json(lineData),
                  let id = SessionParsing.string(obj["id"])
            else { return }
            let name = SessionParsing.firstString(obj["thread_name"], obj["title"])
            guard name != nil else { return }
            out[id.lowercased()] = Thread(id: id, title: name, cwd: SessionParsing.string(obj["cwd"]))
        }
        return out
    }

    /// Highest-numbered `state_<N>.sqlite`. Codex moved the state store
    /// into a `sqlite/` subdirectory, so that location wins outright
    /// when it holds any candidate; the flat legacy path is only
    /// consulted when it does not.
    static func stateDatabaseURL(homeDirectory: String) -> URL? {
        let codex = URL(fileURLWithPath: homeDirectory).appendingPathComponent(".codex")
        let preferred = highestVersionedState(in: codex.appendingPathComponent("sqlite"))
        return preferred ?? highestVersionedState(in: codex)
    }

    private static func highestVersionedState(in directory: URL) -> URL? {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else {
            return nil
        }
        var best: (version: Int, url: URL)?
        for name in names {
            guard let version = stateFileVersion(name) else { continue }
            if best == nil || version > best!.version {
                best = (version, directory.appendingPathComponent(name))
            }
        }
        return best?.url
    }

    static func stateFileVersion(_ name: String) -> Int? {
        guard name.hasPrefix("state_"), name.hasSuffix(".sqlite") else { return nil }
        let start = name.index(name.startIndex, offsetBy: "state_".count)
        let end = name.index(name.endIndex, offsetBy: -".sqlite".count)
        guard start < end else { return nil }
        return Int(name[start..<end])
    }

    static func stateThreads(at file: URL) -> [Thread] {
        readStateThreads(at: file) ?? []
    }

    /// `nil` when the database could not be opened or queried, as opposed
    /// to a database that holds no titled thread.
    static func readStateThreads(at file: URL) -> [Thread]? {
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(file.path, &db, flags, nil) == SQLITE_OK, let db else {
            if db != nil { sqlite3_close_v2(db) }
            return nil
        }
        defer { sqlite3_close_v2(db) }
        // Codex writes to this database while the CLI runs; a short
        // busy timeout keeps a concurrent write from turning into an
        // empty title list.
        sqlite3_busy_timeout(db, 250)

        var statement: OpaquePointer?
        let sql = "SELECT id, title, cwd FROM threads WHERE title <> ''"
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            if statement != nil { sqlite3_finalize(statement) }
            return nil
        }
        defer { sqlite3_finalize(statement) }

        var out: [Thread] = []
        var step = sqlite3_step(statement)
        while step == SQLITE_ROW {
            if let idText = sqlite3_column_text(statement, 0) {
                let id = String(cString: idText)
                if !id.isEmpty {
                    let title = sqlite3_column_text(statement, 1).map { String(cString: $0) }
                    let cwd = sqlite3_column_text(statement, 2).map { String(cString: $0) }
                    out.append(Thread(
                        id: id,
                        title: SessionParsing.string(title),
                        cwd: SessionParsing.string(cwd)
                    ))
                }
            }
            step = sqlite3_step(statement)
        }
        // Anything but a clean end (a lock that outlasted the busy timeout,
        // a corrupt page) is a failed read, not a short list.
        return step == SQLITE_DONE ? out : nil
    }
}
