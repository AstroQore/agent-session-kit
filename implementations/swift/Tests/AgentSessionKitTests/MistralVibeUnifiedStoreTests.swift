import CryptoKit
import XCTest
@testable import AgentSessionKit

final class MistralVibeUnifiedStoreTests: XCTestCase {
    private var home: URL!
    private let adapter = MistralVibeSessionAdapter()
    private let sessionID = "7e57ab1e-0000-4000-8000-00000000c0de"
    private let parentID = "9a9a9a9a-0000-4000-8000-000000000001"

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory
            .appendingPathComponent("ASKMistralUnifiedTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: home)
    }

    // MARK: - Fixtures

    private var root: URL { home.appendingPathComponent(".vibe/logs/session", isDirectory: true) }

    private func json(_ object: Any) -> Data {
        try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    private func sha(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private var entries: [[String: Any]] {
        [
            ["id": "e1", "type": "message", "role": "user", "source": "turn_start", "createdAt": 1_780_000_000_000,
             "content": [["type": "text", "text": "Find the flaky test"]], "turnId": "t1"],
            ["id": "e2", "type": "reasoning", "text": "private", "createdAt": 1_780_000_001_000, "turnId": "t1"],
            ["id": "e3", "type": "effect", "title": "Searched", "text": "grep flaky",
             "detail": ["kind": "tool", "toolName": "grep"], "state": ["outputText": "a.swift:3"],
             "createdAt": 1_780_000_002_000, "turnId": "t1"],
            ["id": "e4", "type": "message", "role": "assistant", "createdAt": 1_780_000_003_000,
             "content": [["type": "text", "text": "It is a.swift."]], "turnId": "t1"]
        ]
    }

    @discardableResult
    private func writeSession(
        id: String? = nil,
        storeFormat: String = "mistral.vibe.unified-session-store/v1",
        parent: String? = nil,
        meta: [String: Any]? = nil,
        journal: [[String: Any]] = [],
        tamperChunk: Bool = false
    ) throws -> URL {
        let id = id ?? sessionID
        let directory = root.appendingPathComponent("unified/\(id)", isDirectory: true)
        let generation = directory.appendingPathComponent("generations/0000000000000020", isDirectory: true)
        let chunks = directory.appendingPathComponent("chunks", isDirectory: true)
        let journalDirectory = directory.appendingPathComponent("journal", isDirectory: true)
        for url in [generation, chunks, journalDirectory] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        let chunk = json(entries)
        let reference = sha(chunk)
        try (tamperChunk ? json([["id": "x"]]) : chunk).write(to: chunks.appendingPathComponent("\(reference).json"))
        try json([
            "session_id": id, "generation": "0000000000000020", "snapshot_sequence": 20,
            "manifest_version": 1, "created_at": "2026-11-01T00:00:00Z", "execution_state": "quiescent",
            "projection_state": ["path": "generations/0000000000000020/projection-state.json", "sha256": "x",
                                 "chunks": [reference]],
            "checkpoint": ["path": "generations/0000000000000020/checkpoint.json", "sha256": "x", "chunks": []],
            "runtime_state": ["path": "generations/0000000000000020/runtime-state.json", "sha256": "x", "chunks": NSNull()],
            "recovery_journal_segment": ["path": "journal/0000000000000021.jsonl", "first_sequence": 21]
        ]).write(to: generation.appendingPathComponent("manifest.json"))
        try json([
            "projection_state_version": 1, "session_id": id,
            "snapshot": [
                "format": "harness.public-session-state/v1",
                "history": ["entries": [], "range": "latest", "cursor": ["after": NSNull(), "before": NSNull()]],
                "session": [
                    "id": id, "title": NSNull(), "titleSource": "auto", "preview": "Find the flaky test",
                    "createdAt": 1_780_000_000_000, "updatedAt": 1_780_000_009_000,
                    "parentSessionId": (parent as Any?) ?? NSNull(), "rootSessionId": parent ?? id,
                    "status": ["type": "idle"],
                    "tokenUsage": ["inputTokens": 1_000, "cachedInputTokens": 400, "outputTokens": 50, "totalTokens": 1_050]
                ]
            ]
        ]).write(to: generation.appendingPathComponent("projection-state.json"))
        try json([
            "runtime_state_version": 3, "session_id": id,
            "identity": ["session_id": id, "parent_session_id": (parent as Any?) ?? NSNull(), "depth": parent == nil ? 0 : 1, "kind": "root"],
            "session_metadata": ["cwd": "/Users/example/proj", "active_model": "mistral-medium-3.5"]
        ]).write(to: generation.appendingPathComponent("runtime-state.json"))
        let lines = journal.map { String(decoding: json($0), as: UTF8.self) }.joined(separator: "\n")
        try (lines.isEmpty ? "" : lines + "\n").write(
            to: journalDirectory.appendingPathComponent("0000000000000021.jsonl"), atomically: true, encoding: .utf8
        )
        if let meta { try json(meta).write(to: directory.appendingPathComponent("meta.json")) }
        let current = directory.appendingPathComponent("CURRENT")
        try json([
            "store_format": storeFormat, "store_format_minor": 4, "session_id": id,
            "generation": "0000000000000020", "snapshot_sequence": 20, "manifest_sha256": "x"
        ]).write(to: current)
        return current
    }

    // MARK: - Tests

    func testDiscoveryListsLegacyAndUnifiedSessionsSideBySide() throws {
        let current = try writeSession()
        let legacy = root.appendingPathComponent("session_20260101_000000_5c0ffee1", isDirectory: true)
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        try json(["session_id": "5c0ffee1-7a1b-4c2d-8e3f-0123456789ab"]).write(to: legacy.appendingPathComponent("meta.json"))
        try Data("{\"role\":\"user\",\"content\":\"hi\"}\n".utf8).write(to: legacy.appendingPathComponent("messages.jsonl"))
        let found = adapter.discoverSessionFiles(homeDirectory: home.path)
        XCTAssertEqual(found.map(\.lastPathComponent).sorted(), ["CURRENT", "messages.jsonl"])
        XCTAssertTrue(found.map(SessionTestPaths.canonical).contains(SessionTestPaths.canonical(current)))
        XCTAssertEqual(adapter.discoverSessions(homeDirectory: home.path).count, 2)
    }

    func testMetadataFromTheSnapshotAndRuntimeState() throws {
        let summary = try adapter.extractMetadata(fileURL: try writeSession())
        XCTAssertEqual(summary.sessionID, sessionID)
        XCTAssertEqual(summary.title, "Find the flaky test")
        XCTAssertEqual(summary.summary, "It is a.swift.")
        XCTAssertEqual(summary.projectDir, "/Users/example/proj")
        XCTAssertNil(summary.model, "an alias is not a model id")
        XCTAssertNil(summary.parentSessionID)
        XCTAssertEqual(summary.messageCount, 3)
        XCTAssertEqual(summary.createdAt, Date(timeIntervalSince1970: 1_780_000_000))
        XCTAssertEqual(summary.lastActiveAt, Date(timeIntervalSince1970: 1_780_000_009))
    }

    func testMetaJSONWinsAndNamesTheModelAndParent() throws {
        let current = try writeSession(parent: parentID, meta: [
            "session_id": sessionID, "title": "Flaky hunt", "parent_session_id": parentID,
            "start_time": "2026-01-01T00:00:00.250000+00:00",
            "environment": ["working_directory": "/Users/example/other"],
            "config": ["active_model": "mistral-large-4-0", "model_name": "mistral-large-4-0"]
        ])
        let summary = try adapter.extractMetadata(fileURL: current)
        XCTAssertEqual(summary.title, "Flaky hunt")
        XCTAssertEqual(summary.model, "mistral-large-4-0")
        XCTAssertEqual(summary.projectDir, "/Users/example/other")
        XCTAssertEqual(summary.parentSessionID, parentID)
        XCTAssertEqual(summary.providerVariant, "subagent:\(parentID)")
    }

    func testTranscriptFromHistoryPlusTheInFlightJournal() throws {
        let current = try writeSession(journal: [
            ["sequence": 19, "type": "projection_delta",
             "payload": ["delta": [["op": "append_entry", "entry": ["id": "old", "type": "message", "role": "user",
                                                                     "content": [["type": "text", "text": "stale"]]]]]]],
            ["sequence": 21, "type": "projection_delta",
             "payload": ["delta": [
                ["op": "append_entry", "entry": ["id": "e4", "type": "message", "role": "assistant",
                                                  "content": [["type": "text", "text": "duplicate"]]]],
                ["op": "append_entry", "entry": ["id": "e5", "type": "message", "role": "user",
                                                  "content": [["type": "text", "text": "And fix it"]]]],
                ["op": "set_envelope", "state": [:]]
             ]]],
            ["sequence": 22, "type": "core_input", "payload": [:]]
        ])
        let document = try adapter.parseTranscript(fileURL: current)
        XCTAssertEqual(document.messages.map(\.role), [.user, .tool, .assistant, .user])
        XCTAssertEqual(document.messages.map(\.text).last, "And fix it")
        XCTAssertTrue(document.messages[1].text.hasPrefix("[Tool: grep]\ngrep flaky\na.swift:3"))
        XCTAssertEqual(document.messages[2].text, "It is a.swift.", "an entry id is read once")
        XCTAssertNotNil(document.messages[0].timestamp)
    }

    func testATamperedChunkIsSkipped() throws {
        let document = try adapter.parseTranscript(fileURL: try writeSession(tamperChunk: true))
        XCTAssertTrue(document.messages.isEmpty)
    }

    func testAnUnknownStoreFormatListsButRefusesTheTranscript() throws {
        let current = try writeSession(
            storeFormat: "mistral.vibe.unified-session-store/v2",
            meta: ["session_id": sessionID, "title": "Still listed"]
        )
        let summary = try adapter.extractMetadata(fileURL: current)
        XCTAssertEqual(summary.title, "Still listed")
        XCTAssertEqual(summary.messageCount, SessionSummary.unknownMessageCount)
        XCTAssertThrowsError(try adapter.parseTranscript(fileURL: current)) { error in
            guard case SessionParseError.unsupportedVersion = error else {
                return XCTFail("expected unsupportedVersion, got \(error)")
            }
        }
        XCTAssertThrowsError(try adapter.tokenUsage(fileURL: current))
    }

    func testAPointerForAnotherSessionIsInvalid() throws {
        let current = try writeSession()
        try json(["store_format": "mistral.vibe.unified-session-store/v1", "session_id": parentID,
                  "generation": "0000000000000020"]).write(to: current)
        XCTAssertThrowsError(try adapter.extractMetadata(fileURL: current))
    }

    func testACorruptPointerIsUnreadable() throws {
        let current = try writeSession()
        try Data("{trunc".utf8).write(to: current)
        XCTAssertThrowsError(try adapter.extractMetadata(fileURL: current))
    }

    func testAGenerationOutsideTheStoreIsNotFollowed() throws {
        let current = try writeSession()
        try json(["store_format": "mistral.vibe.unified-session-store/v1", "session_id": sessionID,
                  "generation": "../../x"]).write(to: current)
        XCTAssertThrowsError(try adapter.parseTranscript(fileURL: current))
        XCTAssertEqual(try adapter.extractMetadata(fileURL: current).messageCount, SessionSummary.unknownMessageCount)
    }

    func testUsageIsTheSessionTotalWithCacheSplitOut() throws {
        let usage = try adapter.tokenUsage(fileURL: try writeSession())
        XCTAssertEqual(usage.count, 1)
        XCTAssertEqual(usage[0].inputTokens, 600)
        XCTAssertEqual(usage[0].cacheReadTokens, 400)
        XCTAssertEqual(usage[0].outputTokens, 50)
        XCTAssertTrue(usage[0].isSessionTotal)
    }

    func testFingerprintMovesWithTheJournal() throws {
        let current = try writeSession()
        let before = adapter.changeFingerprint(fileURL: current)
        let segment = current.deletingLastPathComponent().appendingPathComponent("journal/0000000000000021.jsonl")
        try Data("{\"sequence\":21}\n{\"sequence\":22}\n".utf8).write(to: segment)
        XCTAssertNotEqual(before, adapter.changeFingerprint(fileURL: current))
    }

    func testLinkedUnifiedAndChunkDirectoriesAreNotFollowed() throws {
        let current = try writeSession()
        let chunks = current.deletingLastPathComponent().appendingPathComponent("chunks")
        let outside = home.appendingPathComponent("outside-chunks")
        try FileManager.default.moveItem(at: chunks, to: outside)
        try FileManager.default.createSymbolicLink(at: chunks, withDestinationURL: outside)
        XCTAssertEqual(try adapter.parseTranscript(fileURL: current).messages, [])

        let unified = root.appendingPathComponent("unified")
        let moved = home.appendingPathComponent("outside-unified")
        try FileManager.default.moveItem(at: unified, to: moved)
        try FileManager.default.createSymbolicLink(at: unified, withDestinationURL: moved)
        XCTAssertEqual(adapter.discoverSessionFiles(homeDirectory: home.path), [])
    }

    /// `lstat` on a joined path only sees its last component; every one
    /// from the store root down must be checked on its own.
    func testLinksAnywhereInsideASessionAreNotFollowed() throws {
        let fm = FileManager.default
        func moveAndLink(_ url: URL, _ name: String) throws {
            let outside = home.appendingPathComponent(name)
            try fm.moveItem(at: url, to: outside)
            try fm.createSymbolicLink(at: url, withDestinationURL: outside)
        }
        // `generations` itself a link: no snapshot, no runtime state, no history.
        var current = try writeSession()
        var directory = current.deletingLastPathComponent()
        try moveAndLink(directory.appendingPathComponent("generations"), "outside-generations")
        var summary = try adapter.extractMetadata(fileURL: current)
        XCTAssertNil(summary.projectDir)
        XCTAssertEqual(summary.messageCount, SessionSummary.unknownMessageCount)
        XCTAssertThrowsError(try adapter.parseTranscript(fileURL: current))
        XCTAssertEqual(try adapter.tokenUsage(fileURL: current), [])

        // `generations/<N>` a link.
        try fm.removeItem(at: root)
        current = try writeSession()
        directory = current.deletingLastPathComponent()
        try moveAndLink(directory.appendingPathComponent("generations/0000000000000020"), "outside-generation")
        summary = try adapter.extractMetadata(fileURL: current)
        XCTAssertNil(summary.projectDir)
        XCTAssertThrowsError(try adapter.parseTranscript(fileURL: current))

        // A journal segment that is a link is not read.
        try fm.removeItem(at: root)
        current = try writeSession(journal: [["sequence": 21, "type": "projection_delta", "payload": ["delta": [
            ["op": "append_entry", "entry": ["id": "e9", "type": "message", "role": "user",
                                              "content": [["type": "text", "text": "from the journal"]]]]
        ]]]])
        directory = current.deletingLastPathComponent()
        XCTAssertTrue(try adapter.parseTranscript(fileURL: current).messages.contains { $0.text == "from the journal" })
        try moveAndLink(directory.appendingPathComponent("journal/0000000000000021.jsonl"), "outside-journal.jsonl")
        XCTAssertFalse(try adapter.parseTranscript(fileURL: current).messages.contains { $0.text == "from the journal" })
    }

    func testAListRowReadsOnlyABoundedSliceOfTheHistory() throws {
        // A journal far past the list-row budget.
        let big = String(repeating: "x", count: 64 * 1024)
        let records: [[String: Any]] = (0..<40).map { index in
            ["sequence": 21 + index, "type": "projection_delta", "payload": ["delta": [
                ["op": "append_entry", "entry": ["id": "j\(index)", "type": "message", "role": "assistant",
                                                  "content": [["type": "text", "text": big]]]]
            ]]]
        }
        let current = try writeSession(journal: records)
        let summary = try adapter.extractMetadata(fileURL: current)
        XCTAssertEqual(summary.title, "Find the flaky test", "pointer, meta and snapshot still answer")
        XCTAssertEqual(summary.messageCount, SessionSummary.unknownMessageCount)
        XCTAssertNil(summary.summary)
        let pointer = try MistralVibeUnifiedStore.pointer(current)
        let slice = try MistralVibeUnifiedStore.history(
            sessionDirectory: current.deletingLastPathComponent(), pointer: pointer,
            budget: MistralVibeUnifiedStore.metadataHistoryBytes
        )
        XCTAssertLessThanOrEqual(slice.bytes, MistralVibeUnifiedStore.metadataHistoryBytes)
        XCTAssertTrue(slice.cut)
        // The transcript reads the whole journal.
        XCTAssertEqual(try adapter.parseTranscript(fileURL: current).messages.count, 43)
    }

    func testANewlineFreeGiantJournalRecordIsSkippedNotBuffered() throws {
        let current = try writeSession()
        let segment = current.deletingLastPathComponent().appendingPathComponent("journal/0000000000000021.jsonl")
        let handle = try FileHandle(forWritingTo: segment)
        let block = Data(repeating: UInt8(ascii: "a"), count: 1 << 20)
        for _ in 0..<(MistralVibeUnifiedStore.maxJournalLineBytes / (1 << 20) + 2) { try handle.write(contentsOf: block) }
        try handle.close()
        let document = try adapter.parseTranscript(fileURL: current)
        XCTAssertEqual(document.messages.count, 3, "the snapshot's history is kept")
        XCTAssertTrue(document.truncated)
    }

    func testASymlinkedSessionDirectoryIsNotListed() throws {
        let current = try writeSession()
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("unified/0000aaaa-0000-4000-8000-000000000000"),
            withDestinationURL: current.deletingLastPathComponent()
        )
        XCTAssertEqual(adapter.discoverSessionFiles(homeDirectory: home.path).map(SessionTestPaths.canonical), [SessionTestPaths.canonical(current)])
    }
}
