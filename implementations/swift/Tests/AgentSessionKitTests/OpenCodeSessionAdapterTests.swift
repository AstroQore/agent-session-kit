import SQLite3
import XCTest
@testable import AgentSessionKit

final class OpenCodeSessionAdapterTests: XCTestCase {
    private var home: URL!
    private let adapter = OpenCodeSessionAdapter()

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory
            .appendingPathComponent("ASKOpenCodeTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: home)
    }

    // MARK: - Fixtures

    private var database: URL { OpenCodeSessionAdapter.databaseURL(homeDirectory: home.path) }

    private static let v1Schema = """
        CREATE TABLE session (id text PRIMARY KEY, project_id text NOT NULL, parent_id text, slug text NOT NULL,
            directory text NOT NULL, title text NOT NULL, version text NOT NULL, time_created integer NOT NULL,
            time_updated integer NOT NULL, time_archived integer, model text);
        CREATE TABLE message (id text PRIMARY KEY, session_id text NOT NULL, time_created integer NOT NULL,
            time_updated integer NOT NULL, data text NOT NULL);
        CREATE TABLE part (id text PRIMARY KEY, message_id text NOT NULL, session_id text NOT NULL,
            time_created integer NOT NULL, time_updated integer NOT NULL, data text NOT NULL);
        CREATE TABLE session_message (id text PRIMARY KEY, session_id text NOT NULL, type text NOT NULL,
            time_created integer NOT NULL, time_updated integer NOT NULL, data text NOT NULL, seq integer NOT NULL);
        """

    private func json(_ object: Any) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }

    private func quoted(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "''") + "'" }

    private func makeDatabase(_ sql: String) throws {
        try FileManager.default.createDirectory(at: database.deletingLastPathComponent(), withIntermediateDirectories: true)
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(database.path, &handle), SQLITE_OK)
        defer { sqlite3_close(handle) }
        var error: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(handle, sql, nil, nil, &error)
        if rc != SQLITE_OK { XCTFail(String(cString: error!)) }
    }

    private func sessionRow(_ id: String, parent: String? = nil, title: String = "Fix login", updated: Int = 1_780_000_090_000) -> String {
        "INSERT INTO session VALUES(\(quoted(id)), 'prj_1', \(parent.map(quoted) ?? "NULL"), 'slug', '/Users/example/web', "
            + "\(quoted(title)), '1.14.28', 1780000000000, \(updated), NULL, \(quoted(json(["id": "claude-sonnet-5", "providerID": "anthropic"]))));"
    }

    private func v1Conversation(session: String) -> String {
        let user = ["role": "user", "time": ["created": 1_780_000_001_000], "agent": "build"] as [String: Any]
        let assistant: [String: Any] = [
            "role": "assistant", "modelID": "claude-sonnet-5", "providerID": "anthropic", "mode": "build",
            "time": ["created": 1_780_000_002_000, "completed": 1_780_000_005_000],
            "tokens": ["input": 10, "output": 20, "reasoning": 5, "cache": ["read": 300, "write": 40], "total": 375],
            "path": ["cwd": "/Users/example/web", "root": "/Users/example/web"]
        ]
        let parts: [(String, String, [String: Any])] = [
            ("prt_01", "msg_01", ["type": "text", "text": "The login form rejects valid passwords"]),
            ("prt_02", "msg_01", ["type": "text", "text": "<system note>", "synthetic": true]),
            ("prt_03", "msg_02", ["type": "step-start"]),
            ("prt_04", "msg_02", ["type": "reasoning", "text": "private"]),
            ("prt_05", "msg_02", ["type": "text", "text": "Let me look."]),
            ("prt_06", "msg_02", ["type": "tool", "tool": "read", "callID": "c1",
                                  "state": ["status": "completed", "input": ["filePath": "login.ts"], "output": "export {}"]]),
            ("prt_07", "msg_02", ["type": "tool", "tool": "bash", "callID": "c2",
                                  "state": ["status": "error", "input": ["command": "npm test"], "error": "exit 1"]]),
            ("prt_08", "msg_02", ["type": "step-finish"]),
            ("prt_09", "msg_03", ["type": "text", "text": "Fixed the trim."])
        ]
        var sql = "INSERT INTO message VALUES('msg_01', \(quoted(session)), 1780000001000, 1780000001000, \(quoted(json(user))));"
        sql += "INSERT INTO message VALUES('msg_02', \(quoted(session)), 1780000002000, 1780000005000, \(quoted(json(assistant))));"
        sql += "INSERT INTO message VALUES('msg_03', \(quoted(session)), 1780000006000, 1780000007000, \(quoted(json(assistant))));"
        sql += "INSERT INTO message VALUES('msg_bad', \(quoted(session)), 1780000008000, 1780000008000, '{not json');"
        for (id, message, data) in parts {
            sql += "INSERT INTO part VALUES(\(quoted(id)), \(quoted(message)), \(quoted(session)), 1, 1, \(quoted(json(data))));"
        }
        return sql
    }

    private func locator(_ id: String) -> URL { OpenCodeSessionAdapter.sessionURL(database: database, sessionID: id) }

    // MARK: - Tests

    func testDiscoveryListsEverySessionRowIncludingSubagents() throws {
        try makeDatabase(Self.v1Schema + sessionRow("ses_parent") + sessionRow("ses_child", parent: "ses_parent", updated: 1_780_000_099_000))
        let found = adapter.discoverSessionFiles(homeDirectory: home.path)
        XCTAssertEqual(found.map(\.lastPathComponent), ["ses_child", "ses_parent"])
        let child = try adapter.extractMetadata(fileURL: locator("ses_child"))
        XCTAssertEqual(child.parentSessionID, "ses_parent")
    }

    func testMetadataFromTheSessionRowAndMessages() throws {
        try makeDatabase(Self.v1Schema + sessionRow("ses_a") + v1Conversation(session: "ses_a"))
        let summary = try adapter.extractMetadata(fileURL: locator("ses_a"))
        XCTAssertEqual(summary.provider, .openCode)
        XCTAssertEqual(summary.title, "Fix login")
        XCTAssertEqual(summary.summary, "Fixed the trim.")
        XCTAssertEqual(summary.projectDir, "/Users/example/web")
        XCTAssertEqual(summary.model, "claude-sonnet-5")
        XCTAssertEqual(summary.createdAt, Date(timeIntervalSince1970: 1_780_000_000))
        XCTAssertEqual(summary.messageCount, 4)
        XCTAssertNil(summary.parentSessionID)
    }

    func testTranscriptAssemblesMessagesAndParts() throws {
        try makeDatabase(Self.v1Schema + sessionRow("ses_a") + v1Conversation(session: "ses_a"))
        let document = try adapter.parseTranscript(fileURL: locator("ses_a"))
        XCTAssertEqual(document.messages.map(\.role), [.user, .assistant, .tool, .tool, .tool, .tool, .assistant])
        XCTAssertEqual(document.messages[0].text, "The login form rejects valid passwords")
        XCTAssertEqual(document.messages[2].text, "[Tool: read]\n{\"filePath\":\"login.ts\"}")
        XCTAssertEqual(document.messages[3].text, "export {}")
        XCTAssertEqual(document.messages[5].text, "exit 1")
        XCTAssertFalse(document.messages.contains { $0.text.contains("private") || $0.text.contains("system note") })
    }

    func testPartsStopBeforeTheRemainingBudgetAndReportTheCut() throws {
        // One message whose parts together outrun the budget: the lookup must
        // stop collecting before it is spent, and the read must say so.
        let user = ["role": "user", "time": ["created": 1_780_000_001_000]] as [String: Any]
        var sql = Self.v1Schema + sessionRow("ses_big")
        sql += "INSERT INTO message VALUES('msg_01', 'ses_big', 1780000001000, 1780000001000, \(quoted(json(user))));"
        for index in 0..<8 {
            let part = ["type": "text", "text": "part \(index) " + String(repeating: "z", count: 1_000)]
            sql += "INSERT INTO part VALUES('prt_\(index)', 'msg_01', 'ses_big', 1, 1, \(quoted(json(part))));"
        }
        try makeDatabase(sql)
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(database.path, &handle, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close(handle) }
        let budget = 3_500
        let read = try OpenCodeSessionAdapter.messages(handle!, sessionID: "ses_big", withParts: true, byteBudget: budget)
        XCTAssertTrue(read.cut)
        let kept = read.messages.flatMap(\.pieces)
        XCTAssertFalse(kept.isEmpty)
        XCTAssertLessThan(kept.count, 8)
        XCTAssertLessThanOrEqual(kept.reduce(0) { $0 + $1.1.utf8.count } + read.messages.reduce(0) { $0 + $1.bytes }, budget)
    }

    func testUsagePerAssistantMessage() throws {
        try makeDatabase(Self.v1Schema + sessionRow("ses_a") + v1Conversation(session: "ses_a"))
        let usage = try adapter.tokenUsage(fileURL: locator("ses_a"))
        XCTAssertEqual(usage.count, 2)
        XCTAssertEqual(usage[0].model, "claude-sonnet-5")
        XCTAssertEqual(usage[0].modelProvider, "anthropic")
        XCTAssertEqual(usage[0].inputTokens, 10)
        XCTAssertEqual(usage[0].outputTokens, 20)
        XCTAssertEqual(usage[0].reasoningTokens, 5)
        XCTAssertEqual(usage[0].cacheReadTokens, 300)
        XCTAssertEqual(usage[0].cacheWriteTokens, 40)
        XCTAssertEqual(usage[0].totalTokens, 375)
        XCTAssertEqual(usage[0].requestID, "msg_02")
    }

    func testOpenCode2MessagesAndSessionV2Rows() throws {
        let v2 = """
            CREATE TABLE session_v2 (id text PRIMARY KEY, parent_id text, directory text, title text,
                time_created integer NOT NULL, time_updated integer NOT NULL);
            INSERT INTO session_v2 VALUES('ses_a', NULL, '/Users/example/v2', NULL, 1780000000000, 1780000095000);
            """
        let assistant: [String: Any] = [
            "model": ["id": "gpt-6", "providerID": "openai"],
            "content": [["type": "text", "text": "Done in v2."],
                        ["type": "tool", "name": "edit", "state": ["input": ["path": "a"], "content": [["type": "text", "text": "ok"]]]]],
            "tokens": ["input": 7, "output": 8, "reasoning": 0, "cache": ["read": 1, "write": 0]],
            "time": ["created": 1_780_000_003_000]
        ]
        let sql = Self.v1Schema + v2 + sessionRow("ses_a", title: "Old title")
            + "INSERT INTO session_message VALUES('sm1', 'ses_a', 'user', 1, 1, \(quoted(json(["text": "Port it to v2"]))), 1);"
            + "INSERT INTO session_message VALUES('sm2', 'ses_a', 'compaction', 1, 1, '{}', 2);"
            + "INSERT INTO session_message VALUES('sm3', 'ses_a', 'assistant', 1, 1, \(quoted(json(assistant))), 3);"
        try makeDatabase(sql)
        XCTAssertEqual(adapter.discoverSessionFiles(homeDirectory: home.path).count, 1, "one id, listed once")
        let summary = try adapter.extractMetadata(fileURL: locator("ses_a"))
        XCTAssertEqual(summary.title, "Port it to v2", "a null v2 title falls back to the first prompt")
        XCTAssertEqual(summary.projectDir, "/Users/example/v2")
        XCTAssertEqual(summary.model, "gpt-6")
        let document = try adapter.parseTranscript(fileURL: locator("ses_a"))
        XCTAssertEqual(document.messages.map(\.role), [.user, .assistant, .tool, .tool])
        XCTAssertEqual(try adapter.tokenUsage(fileURL: locator("ses_a")).first?.model, "gpt-6")
    }

    func testMissingTablesDegradeToAListOnly() throws {
        try makeDatabase("""
            CREATE TABLE session (id text PRIMARY KEY, parent_id text, directory text NOT NULL, title text NOT NULL,
                time_created integer NOT NULL, time_updated integer NOT NULL);
            INSERT INTO session VALUES('ses_a', NULL, '/Users/example/web', 'Only a row', 1780000000000, 1780000001000);
            """)
        let summary = try adapter.extractMetadata(fileURL: locator("ses_a"))
        XCTAssertEqual(summary.title, "Only a row")
        XCTAssertNil(summary.model)
        XCTAssertEqual(try adapter.parseTranscript(fileURL: locator("ses_a")).messages.count, 0)
        XCTAssertEqual(try adapter.tokenUsage(fileURL: locator("ses_a")), [])
    }

    func testNoDatabaseOrNoSessionTable() throws {
        XCTAssertEqual(adapter.discoverSessionFiles(homeDirectory: home.path), [])
        try makeDatabase("CREATE TABLE other(x);")
        XCTAssertEqual(adapter.discoverSessionFiles(homeDirectory: home.path), [])
        XCTAssertThrowsError(try adapter.extractMetadata(fileURL: locator("ses_missing")))
    }

    func testASymlinkedDatabaseIsIgnored() throws {
        let real = home.appendingPathComponent("real.db")
        var handle: OpaquePointer?
        sqlite3_open(real.path, &handle)
        sqlite3_exec(handle, Self.v1Schema + sessionRow("ses_a"), nil, nil, nil)
        sqlite3_close(handle)
        try FileManager.default.createDirectory(at: database.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: database, withDestinationURL: real)
        XCTAssertEqual(adapter.discoverSessionFiles(homeDirectory: home.path), [])
    }

    func testALinkedStoreDirectoryIsIgnored() throws {
        try makeDatabase(Self.v1Schema + sessionRow("ses_a"))
        let directory = database.deletingLastPathComponent()
        let outside = home.appendingPathComponent("outside-opencode")
        try FileManager.default.moveItem(at: directory, to: outside)
        try FileManager.default.createSymbolicLink(at: directory, withDestinationURL: outside)
        XCTAssertEqual(adapter.discoverSessionFiles(homeDirectory: home.path), [])
    }

    func testFingerprintMovesOnlyForTheSessionThatChanged() throws {
        try makeDatabase(Self.v1Schema + sessionRow("ses_a") + sessionRow("ses_b") + v1Conversation(session: "ses_a"))
        let a = adapter.changeFingerprint(fileURL: locator("ses_a"))
        let b = adapter.changeFingerprint(fileURL: locator("ses_b"))
        XCTAssertNotNil(a)
        var handle: OpaquePointer?
        sqlite3_open(database.path, &handle)
        sqlite3_exec(handle, "INSERT INTO part VALUES('prt_99', 'msg_03', 'ses_a', 1, 9, '{\"type\":\"text\",\"text\":\"more\"}');", nil, nil, nil)
        sqlite3_close(handle)
        XCTAssertNotEqual(a, adapter.changeFingerprint(fileURL: locator("ses_a")))
        XCTAssertEqual(b, adapter.changeFingerprint(fileURL: locator("ses_b")))
    }

    func testReadOnlyAndResume() throws {
        try makeDatabase(Self.v1Schema + sessionRow("ses_a"))
        let summary = try adapter.extractMetadata(fileURL: locator("ses_a"))
        XCTAssertThrowsError(try adapter.deletionPlan(for: summary, homeDirectory: home.path))
        XCTAssertEqual(try SessionResumeCommandBuilder.command(provider: .openCode, sessionID: "ses_a"),
                       "opencode --session ses_a")
    }

    func testTheIndexListsSearchesAndPrunesOpenCodeRows() async throws {
        try makeDatabase(Self.v1Schema + sessionRow("ses_a") + sessionRow("ses_b", title: "Second") + v1Conversation(session: "ses_a"))
        let indexURL = home.appendingPathComponent("index/session_index.sqlite3")
        let store = try SessionIndexStore(url: indexURL)
        let service = SessionIndexService(
            homeDirectory: home.path, store: store,
            registry: SessionProviderRegistry(adapters: [adapter]), bodyIndexing: { true }
        )
        await service.refreshIndex()
        let page = try await store.summaryPage(providers: [.openCode], limit: 10)
        XCTAssertEqual(page.totalCount, 2)
        let hits = try await store.search(text: "passwords", providers: [.openCode])
        XCTAssertEqual(hits.map(\.summary.sessionID), ["ses_a"])

        var handle: OpaquePointer?
        sqlite3_open(database.path, &handle)
        sqlite3_exec(handle, "DELETE FROM session WHERE id = 'ses_b';", nil, nil, nil)
        sqlite3_close(handle)
        await service.refreshIndex()
        let after = try await store.summaryPage(providers: [.openCode], limit: 10)
        XCTAssertEqual(after.summaries.map(\.sessionID), ["ses_a"])
    }
}
