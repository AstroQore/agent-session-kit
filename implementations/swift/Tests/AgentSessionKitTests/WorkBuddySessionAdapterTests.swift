import SQLite3
import XCTest
@testable import AgentSessionKit

/// Every fixture here is synthetic. The SQLite schema mirrors the real
/// `workbuddy.db` (whose tables were empty wherever it was examined); the
/// JSONL lines follow the documented OpenAI Agents SDK item shapes and are
/// not validated against a real WorkBuddy log.
final class WorkBuddySessionAdapterTests: XCTestCase {
    private var home: URL!
    private let adapter = WorkBuddySessionAdapter()

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory
            .appendingPathComponent("ASKWorkBuddyTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: home)
    }

    // MARK: - Fixtures

    private static let schema = """
        CREATE TABLE sessions (id TEXT PRIMARY KEY, cwd TEXT NOT NULL, user_id TEXT NOT NULL, title TEXT,
            custom_title TEXT, status TEXT NOT NULL DEFAULT 'Pending', created_at INTEGER NOT NULL,
            updated_at INTEGER NOT NULL, last_activity_at INTEGER, deleted_at INTEGER, model TEXT,
            transport TEXT NOT NULL DEFAULT 'local');
        CREATE TABLE session_usage (session_id TEXT PRIMARY KEY, used INTEGER NOT NULL, size INTEGER NOT NULL,
            updated_at INTEGER NOT NULL, credit_json TEXT);
        """

    @discardableResult
    private func database(_ sql: String, folder: String = ".workbuddy") throws -> URL {
        let directory = home.appendingPathComponent(folder, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("workbuddy.db")
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &handle), SQLITE_OK)
        defer { sqlite3_close(handle) }
        var error: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(handle, sql, nil, nil, &error) != SQLITE_OK { XCTFail(String(cString: error!)) }
        return url
    }

    private func row(_ id: String, title: String? = "Weekly report", custom: String? = nil, deleted: Int = -1) -> String {
        "INSERT INTO sessions(id, cwd, user_id, title, custom_title, created_at, updated_at, last_activity_at, deleted_at, model) "
            + "VALUES('\(id)', '/Users/example/docs', 'user-1', \(title.map { "'\($0)'" } ?? "NULL"), "
            + "\(custom.map { "'\($0)'" } ?? "NULL"), 1780000000000, 1780000050000, 1780000060000, \(deleted), 'hunyuan-t2');"
    }

    private func line(_ object: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }

    @discardableResult
    private func log(_ folder: String = ".workbuddy", id: String = "22222222-aaaa-4bbb-8ccc-000000000001",
                     lines: [String]? = nil, meta: [String: Any]? = nil) throws -> URL {
        let directory = home.appendingPathComponent("\(folder)/projects/Users-example-docs", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("\(id).jsonl")
        try ((lines ?? conversation(id)).joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        if let meta {
            try line(meta).write(to: directory.appendingPathComponent("\(id).meta.json"), atomically: true, encoding: .utf8)
        }
        return url
    }

    private func conversation(_ id: String) -> [String] {
        let base: [String: Any] = ["sessionId": id, "cwd": "/Users/example/docs"]
        func item(_ extra: [String: Any]) -> String { line(base.merging(extra) { $1 }) }
        return [
            item(["type": "message", "role": "user", "timestamp": 1_780_000_001_000, "content": [
                ["type": "input_text", "text": "<system-reminder>context</system-reminder>"],
                ["type": "input_text", "text": "@scene:writing"],
                ["type": "input_text", "text": "<system-reminder>x</system-reminder><user_query>Draft the weekly report</user_query>"]
            ]]),
            item(["type": "reasoning", "timestamp": 1_780_000_002_000, "content": [["type": "text", "text": "private"]]]),
            item(["type": "function_call", "name": "read_file", "callId": "c1", "arguments": "{\"path\":\"notes.md\"}",
                  "timestamp": 1_780_000_003_000,
                  "providerData": ["messageId": "m1", "model": "hunyuan-t2",
                                   "usage": ["inputTokens": 1_000, "outputTokens": 10,
                                             "inputTokensDetails": [["cached_tokens": 600]]]]]),
            item(["type": "function_call_result", "callId": "c1", "output": ["type": "text", "text": "- shipped"],
                  "timestamp": 1_780_000_004_000]),
            item(["type": "message", "role": "assistant", "timestamp": 1_780_000_005_000,
                  "content": [["type": "output_text", "text": "Here is the draft."]],
                  "providerData": ["messageId": "m1", "model": "hunyuan-t2",
                                   "usage": ["inputTokens": 1_200, "outputTokens": 80,
                                             "inputTokensDetails": [["cached_tokens": 700]], "cacheCreationTokens": 100]]]),
            item(["type": "ai-title", "aiTitle": "Weekly report draft", "timestamp": 1_780_000_006_000]),
            "{torn"
        ]
    }

    // MARK: - SQLite listing

    func testDatabaseRowsListWithTitleCwdAndModel() throws {
        let db = try database(Self.schema + row("s1", custom: "Q4 plan") + row("s2") + row("s3", deleted: 1_780_000_070_000))
        let found = adapter.discoverSessionFiles(homeDirectory: home.path)
        XCTAssertEqual(Set(found.map(\.lastPathComponent)), ["s1", "s2"], "a deleted row is not listed")
        let summary = try adapter.extractMetadata(fileURL: db.appendingPathComponent("s1"))
        XCTAssertEqual(summary.provider, .workBuddy)
        XCTAssertEqual(summary.harness, Harness.workBuddy)
        XCTAssertEqual(summary.providerVariant, WorkBuddySessionAdapter.workBuddyVariant)
        XCTAssertEqual(summary.title, "Q4 plan", "the user's own title wins")
        XCTAssertEqual(summary.projectDir, "/Users/example/docs")
        XCTAssertEqual(summary.model, "hunyuan-t2")
        XCTAssertEqual(summary.createdAt, Date(timeIntervalSince1970: 1_780_000_000))
        XCTAssertEqual(summary.lastActiveAt, Date(timeIntervalSince1970: 1_780_000_060))
        XCTAssertThrowsError(try adapter.parseTranscript(fileURL: db.appendingPathComponent("s1"))) { error in
            guard case SessionParseError.unsupportedVersion = error else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(try adapter.tokenUsage(fileURL: db.appendingPathComponent("s1")), [])
        XCTAssertThrowsError(try adapter.extractMetadata(fileURL: db.appendingPathComponent("s3")))
    }

    func testAnEmptyDatabaseOrOneWithoutTheTableListsNothing() throws {
        try database(Self.schema)
        XCTAssertEqual(adapter.discoverSessionFiles(homeDirectory: home.path), [])
        let other = try database("CREATE TABLE unrelated(x);", folder: ".workbuddy-ai")
        XCTAssertEqual(adapter.discoverSessionFiles(homeDirectory: home.path), [])
        XCTAssertThrowsError(try adapter.extractMetadata(fileURL: other.appendingPathComponent("s1")))
    }

    // MARK: - JSONL logs

    func testALogListsAndWinsOverTheRowOfTheSameID() throws {
        let id = "22222222-aaaa-4bbb-8ccc-000000000001"
        try database(Self.schema + row(id) + row("only-row"))
        let url = try log(id: id)
        let found = adapter.discoverSessionFiles(homeDirectory: home.path).map(\.lastPathComponent)
        XCTAssertEqual(Set(found), ["\(id).jsonl", "only-row"])
        let summary = try adapter.extractMetadata(fileURL: url)
        XCTAssertEqual(summary.title, "Weekly report draft")
        XCTAssertEqual(summary.summary, "Here is the draft.")
        XCTAssertEqual(summary.model, "hunyuan-t2")
        XCTAssertEqual(summary.projectDir, "/Users/example/docs")
        XCTAssertEqual(summary.createdAt, Date(timeIntervalSince1970: 1_780_000_001))
    }

    func testTitleFallsBackToWhatWasTypedAndCwdToTheMetaFile() throws {
        let id = "33333333-aaaa-4bbb-8ccc-000000000002"
        let lines = conversation(id).filter { !$0.contains("ai-title") }
            .map { $0.replacingOccurrences(of: "\"cwd\":\"\\/Users\\/example\\/docs\",", with: "") }
        let url = try log(id: id, lines: lines, meta: ["cwd": "/Users/example/from-meta", "createdAt": 1_780_000_000_000])
        let summary = try adapter.extractMetadata(fileURL: url)
        XCTAssertEqual(summary.title, "Draft the weekly report")
        XCTAssertEqual(summary.projectDir, "/Users/example/from-meta")
    }

    func testTranscriptMapsItems() throws {
        let document = try adapter.parseTranscript(fileURL: try log())
        XCTAssertEqual(document.messages.map(\.role), [.user, .tool, .tool, .assistant])
        XCTAssertEqual(document.messages[0].text, "Draft the weekly report")
        XCTAssertEqual(document.messages[1].text, "[Tool: read_file]\n{\"path\":\"notes.md\"}")
        XCTAssertEqual(document.messages[2].text, "- shipped")
        XCTAssertFalse(document.messages.contains { $0.text.contains("private") })
    }

    func testUsageKeepsTheLastLineOfEachReplyAndSplitsTheCache() throws {
        let usage = try adapter.tokenUsage(fileURL: try log())
        XCTAssertEqual(usage.count, 1)
        XCTAssertEqual(usage[0].requestID, "m1")
        XCTAssertEqual(usage[0].inputTokens, 400)
        XCTAssertEqual(usage[0].cacheReadTokens, 700)
        XCTAssertEqual(usage[0].cacheWriteTokens, 100)
        XCTAssertEqual(usage[0].outputTokens, 80)
        XCTAssertEqual(usage[0].model, "hunyuan-t2")
    }

    func testAUsageWithoutAModelTakesOnlyItsOwnRepliesModel() throws {
        let id = "44444444-aaaa-4bbb-8ccc-000000000003"
        let lines = [
            line(["type": "message", "role": "assistant", "content": "a",
                  "providerData": ["messageId": "m1", "model": "model-a", "usage": ["inputTokens": 10, "outputTokens": 1]]]),
            // Another reply, no model anywhere on it: unknown, not model-a.
            line(["type": "function_call", "name": "x", "callId": "c",
                  "providerData": ["messageId": "m2", "usage": ["inputTokens": 20, "outputTokens": 2]]]),
            // A third reply whose model is named on a later line of the same reply.
            line(["type": "function_call", "name": "y", "callId": "d",
                  "providerData": ["messageId": "m3", "usage": ["inputTokens": 30, "outputTokens": 3]]]),
            line(["type": "message", "role": "assistant", "content": "c",
                  "providerData": ["messageId": "m3", "requestModelId": "model-c"]])
        ]
        let usage = try adapter.tokenUsage(fileURL: try log(id: id, lines: lines))
        XCTAssertEqual(usage.map(\.requestID), ["m1", "m2", "m3"])
        XCTAssertEqual(usage.map(\.model), ["model-a", nil, "model-c"])
    }

    func testALinkedLogOrDatabaseIsNotRead() throws {
        let url = try log()
        let outside = home.appendingPathComponent("outside.jsonl")
        try FileManager.default.moveItem(at: url, to: outside)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: outside)
        XCTAssertEqual(adapter.discoverSessionFiles(homeDirectory: home.path), [])
        XCTAssertThrowsError(try adapter.parseTranscript(fileURL: url))
        let db = try database(Self.schema + row("s1"))
        let movedDB = home.appendingPathComponent("outside.db")
        try FileManager.default.moveItem(at: db, to: movedDB)
        try FileManager.default.createSymbolicLink(at: db, withDestinationURL: movedDB)
        XCTAssertEqual(adapter.discoverSessionFiles(homeDirectory: home.path), [])
    }

    func testALinkedProjectsDirectoryIsNotFollowed() throws {
        let url = try log()
        let projects = url.deletingLastPathComponent().deletingLastPathComponent()
        let outside = home.appendingPathComponent("outside-projects")
        try FileManager.default.moveItem(at: projects, to: outside)
        try FileManager.default.createSymbolicLink(at: projects, withDestinationURL: outside)
        XCTAssertEqual(adapter.discoverSessionFiles(homeDirectory: home.path), [])
    }

    func testCodeBuddyLogsAreTheirOwnHarnessAndSubagentsAreNotListed() throws {
        let url = try log(".codebuddy", id: "0c0debdd-0000-4000-8000-00000000c0de")
        let sub = url.deletingPathExtension().appendingPathComponent("subagents", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try conversation("child").joined(separator: "\n").write(to: sub.appendingPathComponent("child.jsonl"),
                                                                atomically: true, encoding: .utf8)
        let found = adapter.discoverSessionFiles(homeDirectory: home.path)
        XCTAssertEqual(found.map(\.lastPathComponent), ["0c0debdd-0000-4000-8000-00000000c0de.jsonl"])
        let summary = try adapter.extractMetadata(fileURL: url)
        XCTAssertEqual(summary.harness, Harness.codeBuddy)
        XCTAssertEqual(summary.providerVariant, WorkBuddySessionAdapter.codeBuddyVariant)
    }

    func testALinkedFolderIsNotReadTwice() throws {
        try log()
        try FileManager.default.createSymbolicLink(
            at: home.appendingPathComponent(".workbuddy-ai"),
            withDestinationURL: home.appendingPathComponent(".workbuddy")
        )
        XCTAssertEqual(adapter.discoverSessionFiles(homeDirectory: home.path).count, 1)
    }

    func testNoFoldersNoSessions() {
        XCTAssertEqual(adapter.discoverSessionFiles(homeDirectory: home.path), [])
    }

    func testReadOnlyWithoutResume() throws {
        let summary = try adapter.extractMetadata(fileURL: try log())
        XCTAssertThrowsError(try adapter.deletionPlan(for: summary, homeDirectory: home.path))
        XCTAssertThrowsError(try SessionResumeCommandBuilder.command(provider: .workBuddy, sessionID: "s1"))
    }
}
