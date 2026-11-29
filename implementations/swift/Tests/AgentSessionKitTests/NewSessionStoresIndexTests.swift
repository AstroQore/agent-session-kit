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
