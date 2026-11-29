import SQLite3
import XCTest
@testable import AgentSessionKit

/// The incremental index over the stores added in this release: a new
/// session appears, a changed one is re-read, a removed one is pruned — and
/// a short search can be cancelled.
final class NewSessionStoresIndexTests: XCTestCase {
    private var home: URL!

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory
            .appendingPathComponent("ASKNewStoresIndexTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: home)
    }

    private func line(_ object: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }

    private func makeService(_ adapters: [any SessionProviderAdapter]) throws -> (SessionIndexService, SessionIndexStore) {
        let store = try SessionIndexStore(url: home.appendingPathComponent("index/session_index.sqlite3"))
        let service = SessionIndexService(
            homeDirectory: home.path, store: store,
            registry: SessionProviderRegistry(adapters: adapters), bodyIndexing: { true }
        )
        return (service, store)
    }

    private func dshSession(_ id: String, title: String) throws -> URL {
        let directory = home.appendingPathComponent(".dsh/sessions/--Users-example-p--/\(id)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("session.v4.jsonl")
        let lines = [
            line(["type": "session", "version": 4, "id": id, "cwd": "/Users/example/p", "createdAt": 1_780_000_000_000,
                  "delegationDepth": 0]),
            line(["type": "user/message", "seq": 1, "time": 1_780_000_001_000,
                  "data": ["content": [["type": "text", "text": "quokka habitat survey"]], "source": ["kind": "user"]]]),
            line(["type": "session/title", "seq": 2, "time": 1_780_000_002_000, "data": ["title": title]])
        ]
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    func testDeepSeekHarnessSessionsAreAddedRereadAndPruned() async throws {
        let (service, store) = try makeService([DeepSeekHarnessSessionAdapter()])
        let id = "session-11111111-2222-4333-8444-555555555555"
        let url = try dshSession(id, title: "First")
        await service.refreshIndex()
        var page = try await store.summaryPage(providers: [.deepSeekHarness])
        XCTAssertEqual(page.summaries.map(\.title), ["First"])
        let hits = try await store.search(text: "quokka", providers: [.deepSeekHarness])
        XCTAssertEqual(hits.map(\.summary.sessionID), [id])

        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((line(["type": "session/title", "seq": 3, "time": 1_780_000_003_000,
                                                 "data": ["title": "Renamed"]]) + "\n").utf8))
        try handle.close()
        await service.refreshIndex()
        page = try await store.summaryPage(providers: [.deepSeekHarness])
        XCTAssertEqual(page.summaries.map(\.title), ["Renamed"])

        try FileManager.default.removeItem(at: url.deletingLastPathComponent())
        await service.refreshIndex()
        page = try await store.summaryPage(providers: [.deepSeekHarness])
        XCTAssertEqual(page.totalCount, 0)
    }

    func testADshFormatSwitchLeavesOneRowPointingAtTheNewFile() async throws {
        let (service, store) = try makeService([DeepSeekHarnessSessionAdapter()])
        let id = "session-22222222-2222-4333-8444-555555555555"
        let old = try dshSession(id, title: "Before")
        await service.refreshIndex()
        var page = try await store.summaryPage(providers: [.deepSeekHarness])
        XCTAssertEqual(page.summaries.map { SessionTestPaths.canonical(URL(fileURLWithPath: $0.sourcePath)) }, [SessionTestPaths.canonical(old)])

        // dsh carries the session over and leaves the old file behind.
        let new = old.deletingLastPathComponent().appendingPathComponent("session.v5.jsonl")
        let text = try String(contentsOf: old, encoding: .utf8).replacingOccurrences(of: "Before", with: "After")
        try text.write(to: new, atomically: true, encoding: .utf8)
        await service.refreshIndex()
        page = try await store.summaryPage(providers: [.deepSeekHarness])
        XCTAssertEqual(page.totalCount, 1)
        XCTAssertEqual(page.summaries.first.map { SessionTestPaths.canonical(URL(fileURLWithPath: $0.sourcePath)) }, SessionTestPaths.canonical(new))
        XCTAssertEqual(page.summaries.first?.title, "After")
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.path), "the old file is left alone")
    }

    func testACursorTranscriptGivesWayToAStoreOfTheSameID() async throws {
        let (service, store) = try makeService([CursorSessionAdapter()])
        let id = "abcdef02-2222-4333-8444-555555555555"
        let directory = home.appendingPathComponent(".cursor/projects/Users-example-p/agent-transcripts/\(id)",
                                                    isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let prompt = line(["role": "user", "message": ["content": [["type": "text", "text": "hello"]]]])
        try (prompt + "\n").write(to: directory.appendingPathComponent("\(id).jsonl"), atomically: true, encoding: .utf8)
        await service.refreshIndex()
        var page = try await store.summaryPage(providers: [.cursor])
        XCTAssertEqual(page.totalCount, 1)

        let root = CursorStoreFixture.BlobID(seed: 0x51)
        let storeURL = try CursorStoreFixture.write(
            home: home, agentID: id,
            card: ["agentId": id, "name": "From the store", "latestRootBlobId": root.hex],
            blobs: [CursorStoreFixture.Blob(id: root, message: CursorStoreFixture.userMessage("hello"))]
        )
        await service.refreshIndex()
        page = try await store.summaryPage(providers: [.cursor])
        XCTAssertEqual(page.totalCount, 1)
        XCTAssertEqual(page.summaries.first.map { SessionTestPaths.canonical(URL(fileURLWithPath: $0.sourcePath)) }, SessionTestPaths.canonical(storeURL))
    }

    func testALegacyVibeSessionMovedToTheUnifiedStoreKeepsOneRow() async throws {
        let (service, store) = try makeService([MistralVibeSessionAdapter()])
        let id = "5c0ffee1-7a1b-4c2d-8e3f-0123456789ab"
        let root = home.appendingPathComponent(".vibe/logs/session", isDirectory: true)
        let legacy = root.appendingPathComponent("session_20260101_000000_5c0ffee1", isDirectory: true)
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        try line(["session_id": id, "title": "Legacy"]).write(to: legacy.appendingPathComponent("meta.json"),
                                                               atomically: true, encoding: .utf8)
        try (line(["role": "user", "content": "hi"]) + "\n").write(to: legacy.appendingPathComponent("messages.jsonl"),
                                                                 atomically: true, encoding: .utf8)
        await service.refreshIndex()
        var page = try await store.summaryPage(providers: [.mistralVibe])
        XCTAssertEqual(page.totalCount, 1)

        let unified = root.appendingPathComponent("unified/\(id)", isDirectory: true)
        try FileManager.default.createDirectory(at: unified, withIntermediateDirectories: true)
        try line(["store_format": "mistral.vibe.unified-session-store/v1", "session_id": id,
                  "generation": "0000000000000001"]).write(to: unified.appendingPathComponent("CURRENT"),
                                                          atomically: true, encoding: .utf8)
        try line(["session_id": id, "title": "Unified"]).write(to: unified.appendingPathComponent("meta.json"),
                                                               atomically: true, encoding: .utf8)
        let generation = unified.appendingPathComponent("generations/0000000000000001", isDirectory: true)
        try FileManager.default.createDirectory(at: generation, withIntermediateDirectories: true)
        try line(["generation": "0000000000000001", "projection_state": ["chunks": []],
                  "recovery_journal_segment": ["path": "journal/0000000000000002.jsonl"]])
            .write(to: generation.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
        try line(["snapshot": ["format": "harness.public-session-state/v1",
                               "history": ["entries": [["id": "e1", "type": "message", "role": "user",
                                                        "content": [["type": "text", "text": "hi"]]]]]]])
            .write(to: generation.appendingPathComponent("projection-state.json"), atomically: true, encoding: .utf8)
        await service.refreshIndex()
        page = try await store.summaryPage(providers: [.mistralVibe])
        XCTAssertEqual(page.totalCount, 1)
        XCTAssertEqual(page.summaries.first?.title, "Unified")
        XCTAssertTrue(page.summaries.first?.sourcePath.hasSuffix("/CURRENT") == true)
    }

    func testAWorkBuddyDatabaseRowIsIndexedWithoutABody() async throws {
        let (service, store) = try makeService([WorkBuddySessionAdapter()])
        let directory = home.appendingPathComponent(".workbuddy", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var handle: OpaquePointer?
        sqlite3_open(directory.appendingPathComponent("workbuddy.db").path, &handle)
        sqlite3_exec(handle, """
            CREATE TABLE sessions (id TEXT PRIMARY KEY, cwd TEXT NOT NULL, user_id TEXT NOT NULL, title TEXT,
                custom_title TEXT, created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL);
            INSERT INTO sessions VALUES('s1', '/Users/example/d', 'u', 'Row title', NULL, 1780000000000, 1780000001000);
            """, nil, nil, nil)
        sqlite3_close(handle)
        await service.refreshIndex()
        let page = try await store.summaryPage(providers: [.workBuddy])
        XCTAssertEqual(page.summaries.map(\.title), ["Row title"])
    }

    func testAWorkBuddyRowGivesWayToALogOfTheSameID() async throws {
        let (service, store) = try makeService([WorkBuddySessionAdapter()])
        let id = "22222222-aaaa-4bbb-8ccc-000000000009"
        let directory = home.appendingPathComponent(".workbuddy", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var handle: OpaquePointer?
        sqlite3_open(directory.appendingPathComponent("workbuddy.db").path, &handle)
        sqlite3_exec(handle, """
            CREATE TABLE sessions (id TEXT PRIMARY KEY, cwd TEXT NOT NULL, user_id TEXT NOT NULL, title TEXT,
                custom_title TEXT, created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL);
            INSERT INTO sessions VALUES('\(id)', '/Users/example/d', 'u', 'Row title', NULL, 1780000000000, 1780000001000);
            INSERT INTO sessions VALUES('other', '/Users/example/d', 'u', 'Other row', NULL, 1780000000000, 1780000001000);
            """, nil, nil, nil)
        sqlite3_close(handle)
        await service.refreshIndex()
        var page = try await store.summaryPage(providers: [.workBuddy])
        XCTAssertEqual(Set(page.summaries.map(\.title)), ["Row title", "Other row"])

        // The same session now has a log: discovery lists the log and skips
        // the row, so the index must keep one row for it — the log's.
        let projects = directory.appendingPathComponent("projects/Users-example-d", isDirectory: true)
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        let log = projects.appendingPathComponent("\(id).jsonl")
        let lines = [
            line(["type": "message", "role": "user", "sessionId": id, "cwd": "/Users/example/d",
                  "timestamp": 1_780_000_002_000, "content": "quokka survey"]),
            line(["type": "ai-title", "aiTitle": "From the log", "sessionId": id, "timestamp": 1_780_000_003_000])
        ]
        try (lines.joined(separator: "\n") + "\n").write(to: log, atomically: true, encoding: .utf8)
        await service.refreshIndex()
        page = try await store.summaryPage(providers: [.workBuddy])
        XCTAssertEqual(page.totalCount, 2)
        XCTAssertEqual(Set(page.summaries.map(\.title)), ["From the log", "Other row"])
        let mine = page.summaries.filter { $0.sessionID == id }
        XCTAssertEqual(mine.count, 1)
        XCTAssertEqual(mine.first.map { SessionTestPaths.canonical(URL(fileURLWithPath: $0.sourcePath)) },
                       SessionTestPaths.canonical(log))
    }

    func testABoundedScanStopsAtItsBudgetAndSkipsGiantLines() throws {
        let url = home.appendingPathComponent("scan.jsonl")
        let giant = String(repeating: "g", count: 300_000)
        try ["{\"a\":1}", giant, "{\"b\":2}", String(repeating: "{\"c\":3}\n", count: 1_000)]
            .joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        var lines: [String] = []
        let scan = JSONLLineScanner.scanLines(in: url, maxBytes: 305_000, maxLineBytes: 100_000) { line in
            lines.append(String(decoding: line, as: UTF8.self))
            return true
        }
        XCTAssertTrue(scan.opened)
        XCTAssertFalse(scan.reachedEnd)
        XCTAssertEqual(scan.oversizedLines, 1)
        XCTAssertLessThanOrEqual(scan.bytesRead, 305_000)
        XCTAssertEqual(Array(lines.prefix(2)), ["{\"a\":1}", "{\"b\":2}"])
        XCTAssertFalse(lines.contains { $0.count > 100_000 })
        let whole = JSONLLineScanner.scanLines(in: url, maxBytes: 10_000_000, maxLineBytes: 100_000) { _ in true }
        XCTAssertTrue(whole.reachedEnd)
    }

    func testPathGuardRefusesALinkAtAnyLevel() throws {
        let base = home.appendingPathComponent("base", isDirectory: true)
        let real = home.appendingPathComponent("real/inner", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: real.appendingPathComponent("f"))
        try FileManager.default.createSymbolicLink(at: base.appendingPathComponent("mid"),
                                                   withDestinationURL: real.deletingLastPathComponent())
        XCTAssertNil(SessionPathGuard.resolve(base, ["mid", "inner", "f"]))
        XCTAssertNotNil(SessionPathGuard.resolve(home, ["real", "inner", "f"]))
        XCTAssertNil(SessionPathGuard.resolve(home, ["real", "..", "real", "inner", "f"]))
        XCTAssertFalse(SessionPathGuard.isUnlinked(base.appendingPathComponent("mid/inner/f"), below: base))
        XCTAssertTrue(SessionPathGuard.isUnlinked(real.appendingPathComponent("f"), below: home))
    }

    func testCursorTranscriptsIndexAlongsideStores() async throws {
        let (service, store) = try makeService([CursorSessionAdapter()])
        let id = "abcdef01-2222-4333-8444-555555555555"
        let directory = home.appendingPathComponent(".cursor/projects/Users-example-p/agent-transcripts/\(id)",
                                                    isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let prompt = line(["role": "user", "message": ["content": [["type": "text",
                                                                    "text": "<user_query>\nwombat burrow depth\n</user_query>"]]]])
        try (prompt + "\n").write(to: directory.appendingPathComponent("\(id).jsonl"), atomically: true, encoding: .utf8)
        await service.refreshIndex()
        let hits = try await store.search(text: "wombat", providers: [.cursor])
        XCTAssertEqual(hits.map(\.summary.sessionID), [id])
        XCTAssertEqual(hits.first?.summary.title, "wombat burrow depth")
    }

    func testACancelledShortSearchThrowsInsteadOfScanning() async throws {
        let store = try SessionIndexStore(url: home.appendingPathComponent("index/session_index.sqlite3"))
        let row = try await store.upsertSession(SessionSummary(
            provider: .openCode, sessionID: "ses_a", title: "t", sourcePath: "/Users/example/opencode.db/ses_a"
        ))
        try await store.replaceMessages(sessionRow: row, excerpts: (0..<200).map {
            SessionIndexStore.MessageExcerpt(seq: $0, role: .user, excerpt: "message \($0) zq")
        })
        let uncancelled = try await store.search(text: "zq")
        XCTAssertEqual(uncancelled.count, 1)

        let task = Task { () -> [SessionSearchHit] in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await store.search(text: "zq")
        }
        do {
            _ = try await task.value
            XCTFail("a cancelled search must not return results")
        } catch is CancellationError {
        }
        // The handler is removed afterwards: the next search works.
        let again = try await store.search(text: "zq")
        XCTAssertEqual(again.count, 1)
    }

    func testAStatementInterruptedByCancellationThrowsCancellation() async throws {
        // Cancelled while a statement is running: the progress handler
        // interrupts it, and the caller must see a cancellation, not a store
        // failure.
        let store = try SessionIndexStore(url: home.appendingPathComponent("index/session_index.sqlite3"))
        let task = Task { () -> Int64? in
            try await store.runCancelledMidStatement()
        }
        do {
            _ = try await task.value
            XCTFail("an interrupted statement must not return a value")
        } catch is CancellationError {
        } catch {
            XCTFail("expected CancellationError, got \(error)")
        }
        // The store still works afterwards.
        let count = try await store.sessionCount()
        XCTAssertEqual(count, 0)
    }

    func testAnOversizedWorkspaceMarkerIsIgnored() throws {
        let project = home.appendingPathComponent(".cursor/projects/Users-example-p", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let padding = String(repeating: " ", count: 70 * 1024)
        try ("{\"workspacePath\":\"/Users/example/p\"}" + padding)
            .write(to: project.appendingPathComponent(".workspace-trusted"), atomically: true, encoding: .utf8)
        XCTAssertNil(CursorAgentTranscript.workspacePath(projectDirectory: project))
        try "{\"workspacePath\":\"/Users/example/p\"}"
            .write(to: project.appendingPathComponent(".workspace-trusted"), atomically: true, encoding: .utf8)
        XCTAssertEqual(CursorAgentTranscript.workspacePath(projectDirectory: project), "/Users/example/p")
    }
}

private extension SessionIndexStore {
    /// Cancels the running task from inside `interruptible`, after its
    /// up-front check, then runs a statement long enough for the progress
    /// handler to interrupt it.
    func runCancelledMidStatement() throws -> Int64? {
        try interruptible {
            withUnsafeCurrentTask { $0?.cancel() }
            return try scalarInt(
                "WITH RECURSIVE c(x) AS (VALUES(1) UNION ALL SELECT x + 1 FROM c WHERE x < 10000000) "
                    + "SELECT count(*) FROM c",
                []
            )
        }
    }
}
