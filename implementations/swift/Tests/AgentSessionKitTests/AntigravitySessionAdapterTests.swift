import XCTest
import SQLite3
@testable import AgentSessionKit

/// Test-only protobuf writer, mirroring the wire format the AntiGravity
/// databases store in `steps.step_payload` and `gen_metadata.data`.
enum AntigravityProtoFixture {
    static func varint(_ value: UInt64) -> [UInt8] {
        var bytes: [UInt8] = []
        var remaining = value
        while remaining > 0x7F {
            bytes.append(UInt8(remaining & 0x7F) | 0x80)
            remaining >>= 7
        }
        bytes.append(UInt8(remaining & 0x7F))
        return bytes
    }

    static func tag(_ field: UInt64, _ wire: UInt64) -> [UInt8] {
        varint((field << 3) | wire)
    }

    static func varintField(_ field: UInt64, _ value: UInt64) -> [UInt8] {
        tag(field, 0) + varint(value)
    }

    static func message(_ field: UInt64, _ payload: [UInt8]) -> [UInt8] {
        tag(field, 2) + varint(UInt64(payload.count)) + payload
    }

    static func string(_ field: UInt64, _ value: String) -> [UInt8] {
        message(field, [UInt8](value.utf8))
    }

    /// A user step's payload as the real database writes it: the prompt at
    /// field 19, sub-field 2, with the usual id noise around it.
    static func userStepPayload(_ prompt: String, noise: [String] = defaultNoise) -> Data {
        var out: [UInt8] = varintField(1, 14)
        for text in noise { out += string(3, text) }
        out += message(19, string(2, prompt) + message(3, string(1, prompt)))
        return Data(out)
    }

    /// A step payload shaped like the real thing: a couple of scalar
    /// fields, some id / field-name noise, and the readable content one
    /// level down inside a nested message.
    static func stepPayload(texts: [String], noise: [String] = defaultNoise) -> Data {
        var nested: [UInt8] = []
        for (offset, text) in texts.enumerated() {
            nested += string(UInt64(offset + 1), text)
        }
        for (offset, junk) in noise.enumerated() {
            nested += string(UInt64(offset + 20), junk)
        }
        var outer = varintField(1, 42)
        outer += string(2, "sessionID")
        outer += message(3, nested)
        return Data(outer)
    }

    static let defaultNoise = [
        "e702954a-f739-425f-b5d3-565dafc7882e",
        "$115b8202-1278-45f4-ba9c-add45ae32d63",
        "/Users/example/proj/scratch/chunk_7.json",
        "dGhpc2lzYmFzZTY0bm9pc2VBQkNERUZHSA==",
        "toolSummary"
    ]

    /// `gen_metadata.data` as agy >= ~1.1.18 writes it: no wall clock at
    /// 9.4 — instead a `UInt64.max` sentinel at 9.2 and the elapsed
    /// offset (milliseconds since the trajectory started) at 9.10.1,
    /// beside the constant 9.10.4 those builds also write.
    static func relativeTurnBlob(
        elapsedMilliseconds: UInt64?,
        input: UInt64,
        output: UInt64,
        model: String? = "gemini-3-flash-a"
    ) -> Data {
        var usage = varintField(1, 1132)
        usage += varintField(2, input)
        usage += varintField(3, output)
        usage += string(11, "req-fixture")
        var relative: [UInt8] = []
        if let elapsedMilliseconds {
            relative += varintField(1, elapsedMilliseconds)
        }
        relative += varintField(4, 256_000)
        let system = varintField(2, UInt64.max) + message(10, relative)
        var outer = message(4, usage) + message(9, system)
        if let model { outer += string(19, model) }
        return Data(message(1, outer))
    }

    /// `trajectory_metadata_blob.data`: the trajectory's own start clock
    /// as a Timestamp at path 2.
    static func trajectoryBaseBlob(seconds: UInt64) -> Data {
        Data(message(2, varintField(1, seconds) + varintField(2, 0)))
    }

    /// `gen_metadata.data`: outer message 1, per-turn usage under 4,
    /// wall clock under 9.4, routed model under 19.
    static func turnBlob(
        seconds: UInt64,
        input: UInt64,
        output: UInt64,
        model: String? = "gemini-3-flash-a"
    ) -> Data {
        var usage = varintField(1, 1132)
        usage += varintField(2, input)
        usage += varintField(3, output)
        usage += string(11, "req-fixture")
        let timeBlock = varintField(1, seconds) + varintField(2, 0)
        var outer = message(4, usage) + message(9, message(4, timeBlock))
        if let model { outer += string(19, model) }
        return Data(message(1, outer))
    }
}

/// Writes a conversation database with just the tables the session
/// adapter reads.
enum AntigravityDBFixture {
    struct Step {
        let idx: Int
        let type: Int
        let payload: Data?
    }

    struct Turn {
        let idx: Int
        let blob: Data
    }

    @discardableResult
    static func write(
        at url: URL,
        steps: [Step],
        turns: [Turn] = [],
        trajectoryBase: Data? = nil,
        walMode: Bool = false,
        keepOpen: Bool = false
    ) throws -> OpaquePointer? {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        var db: OpaquePointer?
        guard sqlite3_open_v2(
            url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil
        ) == SQLITE_OK, let db else {
            throw CocoaError(.fileWriteUnknown)
        }
        if walMode {
            sqlite3_exec(db, "PRAGMA journal_mode=WAL", nil, nil, nil)
        }
        let schema = """
            CREATE TABLE `steps` (`idx` integer, `step_type` integer NOT NULL DEFAULT 0,
                `status` integer NOT NULL DEFAULT 0, `metadata` blob, `render_info` blob,
                `step_payload` blob, PRIMARY KEY (`idx`));
            CREATE TABLE `gen_metadata` (`idx` integer, `data` blob,
                `size` integer NOT NULL DEFAULT 0, PRIMARY KEY (`idx`));
            CREATE TABLE `trajectory_meta` (`trajectory_id` text, PRIMARY KEY (`trajectory_id`));
            CREATE TABLE `trajectory_metadata_blob` (`id` integer, `data` blob, PRIMARY KEY (`id`));
            """
        guard sqlite3_exec(db, schema, nil, nil, nil) == SQLITE_OK else {
            sqlite3_close_v2(db)
            throw CocoaError(.fileWriteUnknown)
        }

        for step in steps {
            var statement: OpaquePointer?
            let sql = "INSERT INTO steps(idx, step_type, step_payload) VALUES (?, ?, ?)"
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
                sqlite3_close_v2(db)
                throw CocoaError(.fileWriteUnknown)
            }
            sqlite3_bind_int64(statement, 1, sqlite3_int64(step.idx))
            sqlite3_bind_int64(statement, 2, sqlite3_int64(step.type))
            if let payload = step.payload {
                _ = payload.withUnsafeBytes { raw in
                    sqlite3_bind_blob(statement, 3, raw.baseAddress, Int32(payload.count),
                                      unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                }
            } else {
                sqlite3_bind_null(statement, 3)
            }
            let stepped = sqlite3_step(statement)
            sqlite3_finalize(statement)
            guard stepped == SQLITE_DONE else {
                sqlite3_close_v2(db)
                throw CocoaError(.fileWriteUnknown)
            }
        }

        for turn in turns {
            var statement: OpaquePointer?
            let sql = "INSERT INTO gen_metadata(idx, data, size) VALUES (?, ?, ?)"
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
                sqlite3_close_v2(db)
                throw CocoaError(.fileWriteUnknown)
            }
            sqlite3_bind_int64(statement, 1, sqlite3_int64(turn.idx))
            _ = turn.blob.withUnsafeBytes { raw in
                sqlite3_bind_blob(statement, 2, raw.baseAddress, Int32(turn.blob.count),
                                  unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
            sqlite3_bind_int64(statement, 3, sqlite3_int64(turn.blob.count))
            let stepped = sqlite3_step(statement)
            sqlite3_finalize(statement)
            guard stepped == SQLITE_DONE else {
                sqlite3_close_v2(db)
                throw CocoaError(.fileWriteUnknown)
            }
        }

        if let trajectoryBase {
            var statement: OpaquePointer?
            let sql = "INSERT INTO trajectory_metadata_blob(id, data) VALUES (1, ?)"
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
                sqlite3_close_v2(db)
                throw CocoaError(.fileWriteUnknown)
            }
            _ = trajectoryBase.withUnsafeBytes { raw in
                sqlite3_bind_blob(statement, 1, raw.baseAddress, Int32(trajectoryBase.count),
                                  unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
            let stepped = sqlite3_step(statement)
            sqlite3_finalize(statement)
            guard stepped == SQLITE_DONE else {
                sqlite3_close_v2(db)
                throw CocoaError(.fileWriteUnknown)
            }
        }

        if keepOpen { return db }
        sqlite3_close_v2(db)
        return nil
    }

    /// A `conversation_summaries` row set, as written by the CLI.
    static func writeSummaries(
        at url: URL,
        rows: [(id: String, title: String, preview: String, workspaces: String)]
    ) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        var db: OpaquePointer?
        guard sqlite3_open_v2(
            url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil
        ) == SQLITE_OK, let db else {
            throw CocoaError(.fileWriteUnknown)
        }
        defer { sqlite3_close_v2(db) }
        let schema = """
            CREATE TABLE `conversation_summaries` (`conversation_id` text,
                `title` text NOT NULL DEFAULT "", `preview` text NOT NULL DEFAULT "",
                `step_count` integer NOT NULL DEFAULT 0, `last_modified_time` datetime NOT NULL,
                `workspace_uris` text NOT NULL, `status` text NOT NULL DEFAULT "",
                `agent_name` text NOT NULL DEFAULT "", PRIMARY KEY (`conversation_id`));
            """
        guard sqlite3_exec(db, schema, nil, nil, nil) == SQLITE_OK else {
            throw CocoaError(.fileWriteUnknown)
        }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for row in rows {
            var statement: OpaquePointer?
            let sql = """
                INSERT INTO conversation_summaries
                    (conversation_id, title, preview, step_count, last_modified_time,
                     workspace_uris, status, agent_name)
                VALUES (?, ?, ?, 4, '2026-07-16 08:18:19.171238+00:00', ?, 'DONE', 'agy')
                """
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
                throw CocoaError(.fileWriteUnknown)
            }
            sqlite3_bind_text(statement, 1, row.id, -1, transient)
            sqlite3_bind_text(statement, 2, row.title, -1, transient)
            sqlite3_bind_text(statement, 3, row.preview, -1, transient)
            sqlite3_bind_text(statement, 4, row.workspaces, -1, transient)
            let stepped = sqlite3_step(statement)
            sqlite3_finalize(statement)
            guard stepped == SQLITE_DONE else { throw CocoaError(.fileWriteUnknown) }
        }
    }
}

final class AntigravitySessionAdapterTests: XCTestCase {
    private var home: URL!
    private let adapter = AntigravitySessionAdapter()
    private let conversationID = "6529ee47-c850-4306-a253-95704c871de0"
    private let base: UInt64 = 1_779_434_400

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory
            .appendingPathComponent("ASKAntigravitySessionTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: home)
    }

    // MARK: - Fixtures

    private func conversationsDirectory(surface: String) -> URL {
        home
            .appendingPathComponent(".gemini", isDirectory: true)
            .appendingPathComponent(surface, isDirectory: true)
            .appendingPathComponent("conversations", isDirectory: true)
    }

    private var defaultSteps: [AntigravityDBFixture.Step] {
        [
            AntigravityDBFixture.Step(
                idx: 0, type: 14,
                payload: AntigravityProtoFixture.stepPayload(
                    texts: ["You are a translation worker for this workspace."]
                )
            ),
            AntigravityDBFixture.Step(
                idx: 1, type: 15,
                payload: AntigravityProtoFixture.stepPayload(
                    texts: ["Reading the input chunk before translating it."]
                )
            ),
            AntigravityDBFixture.Step(
                idx: 2, type: 33,
                payload: AntigravityProtoFixture.stepPayload(
                    texts: ["Searching the web for release notes."]
                )
            ),
            AntigravityDBFixture.Step(
                idx: 3, type: 999,
                payload: AntigravityProtoFixture.stepPayload(
                    texts: ["An unrecognized step still shows its text."]
                )
            )
        ]
    }

    @discardableResult
    private func writeConversation(
        surface: String = "antigravity",
        id: String? = nil,
        steps: [AntigravityDBFixture.Step]? = nil,
        turns: [AntigravityDBFixture.Turn] = []
    ) throws -> URL {
        let url = conversationsDirectory(surface: surface)
            .appendingPathComponent("\(id ?? conversationID).db")
        try AntigravityDBFixture.write(at: url, steps: steps ?? defaultSteps, turns: turns)
        return url
    }

    private func writeHistory(_ lines: [String], surface: String = "antigravity-cli") throws {
        let url = home
            .appendingPathComponent(".gemini", isDirectory: true)
            .appendingPathComponent(surface, isDirectory: true)
            .appendingPathComponent("history.jsonl")
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    private var defaultTurns: [AntigravityDBFixture.Turn] {
        [
            AntigravityDBFixture.Turn(
                idx: 1, blob: AntigravityProtoFixture.turnBlob(seconds: base, input: 1_000, output: 200)
            ),
            AntigravityDBFixture.Turn(
                idx: 3, blob: AntigravityProtoFixture.turnBlob(seconds: base + 60, input: 2_000, output: 300)
            )
        ]
    }

    // MARK: - Discovery

    func testDiscoveryCoversEverySurfaceAndDerivesTheVariant() throws {
        let ide = try writeConversation(surface: "antigravity")
        let cli = try writeConversation(surface: "antigravity-cli", id: "11111111-2222-3333-4444-555555555555")
        let ide2 = try writeConversation(surface: "antigravity-ide", id: "99999999-2222-3333-4444-555555555555")

        let found = adapter.discoverSessionFiles(homeDirectory: home.path)
        XCTAssertEqual(
            Set(found.map(SessionTestPaths.canonical)),
            Set([ide, cli, ide2].map(SessionTestPaths.canonical))
        )
        XCTAssertEqual(adapter.roots(homeDirectory: home.path).count, 3)
        XCTAssertEqual(try adapter.extractMetadata(fileURL: ide).providerVariant, "ide")
        XCTAssertEqual(try adapter.extractMetadata(fileURL: cli).providerVariant, "cli")
        XCTAssertEqual(try adapter.extractMetadata(fileURL: ide2).providerVariant, "ide2")
    }

    func testDiscoveryIgnoresJournalSiblingsAndToleratesMissingDirectories() throws {
        XCTAssertTrue(adapter.discoverSessionFiles(homeDirectory: home.path).isEmpty)

        let url = try writeConversation()
        let directory = url.deletingLastPathComponent()
        try Data().write(to: directory.appendingPathComponent("\(conversationID).db-wal"))
        try Data().write(to: directory.appendingPathComponent("\(conversationID).db-shm"))
        try Data("{}".utf8).write(to: directory.appendingPathComponent("notes.json"))

        XCTAssertEqual(
            adapter.discoverSessionFiles(homeDirectory: home.path).map(SessionTestPaths.canonical),
            [SessionTestPaths.canonical(url)]
        )
    }

    func testMetadataRefusesAFileOutsideAConversationsDirectory() throws {
        let stray = home.appendingPathComponent("stray.db")
        try Data().write(to: stray)
        XCTAssertThrowsError(try adapter.extractMetadata(fileURL: stray))
    }

    func testRegistryShipsTheAntigravityAdapter() {
        let registry = SessionProviderRegistry.standard(homeDirectory: home.path)
        XCTAssertNotNil(registry.adapter(for: .antigravity))
        XCTAssertTrue(registry.providers.contains(.antigravity))
    }

    // MARK: - Metadata

    func testMetadataUsesTurnDatesAndTurnCount() throws {
        let url = try writeConversation(turns: defaultTurns)
        let summary = try adapter.extractMetadata(fileURL: url)

        XCTAssertEqual(summary.provider, .antigravity)
        XCTAssertEqual(summary.sessionID, conversationID)
        XCTAssertEqual(summary.messageCount, 2)
        XCTAssertEqual(summary.createdAt?.timeIntervalSince1970, TimeInterval(base))
        XCTAssertEqual(summary.lastActiveAt?.timeIntervalSince1970, TimeInterval(base + 60))
        XCTAssertGreaterThan(summary.sizeBytes, 0)
    }

    func testMetadataSummaryReadsBoundedEdgesAndNewestModel() throws {
        let turns = (0..<200).map { index in
            AntigravityDBFixture.Turn(
                idx: index,
                blob: AntigravityProtoFixture.turnBlob(
                    seconds: base + UInt64(index),
                    input: 10,
                    output: 5,
                    model: index == 199 ? "gemini-newest" : "gemini-old"
                )
            )
        }
        let url = try writeConversation(turns: turns)

        let metadata = try XCTUnwrap(AntigravityLiveSQLite.metadataSummary(at: url, edgeLimit: 4))
        XCTAssertEqual(metadata.messageCount, 200)
        XCTAssertEqual(metadata.firstDate?.timeIntervalSince1970, TimeInterval(base))
        XCTAssertEqual(metadata.lastDate?.timeIntervalSince1970, TimeInterval(base + 199))
        XCTAssertEqual(metadata.model, "gemini-newest")
    }

    /// The title a user would recognize: their own first prompt, read out of
    /// the user step rather than looked for in a tool's prose.
    ///
    /// Before this, a conversation of ordinary step types had *no* readable
    /// step by construction — the prose walk skipped every type the role map
    /// knew — so every AntiGravity row fell back to "Conversation <uuid>",
    /// which is what the file was already named.
    func testTitleIsTheUsersOwnFirstPrompt() throws {
        let steps = [
            AntigravityDBFixture.Step(
                idx: 0, type: 14,
                payload: AntigravityProtoFixture.userStepPayload(
                    "Rewrite the release notes for the menu bar strip"
                )
            ),
            AntigravityDBFixture.Step(
                idx: 1, type: 132,
                payload: AntigravityProtoFixture.stepPayload(
                    texts: ["Encountered retryable error from model provider: 503"]
                )
            ),
            AntigravityDBFixture.Step(
                idx: 2, type: 14,
                payload: AntigravityProtoFixture.userStepPayload("And again, shorter")
            )
        ]
        let url = try writeConversation(surface: "antigravity-cli", steps: steps)
        let summary = try adapter.extractMetadata(fileURL: url)
        XCTAssertEqual(summary.title, "Rewrite the release notes for the menu bar strip")
        XCTAssertFalse(summary.title?.contains("retryable") ?? false,
                       "a tool's chatter is not what the conversation was about")
        // The user step is the user's, so a transcript shows it as one.
        XCTAssertEqual(AntigravitySessionAdapter.stepTypeRoleMap[14], .user)
    }

    /// The user's message in a transcript is the prompt, not the prompt
    /// wrapped in the wire bytes around it. The prose walker reads a user
    /// step's submessage as prose — it is mostly printable — and hands back
    /// the prompt twice with its control bytes between.
    func testATranscriptShowsTheUsersPromptAndNotItsWireBytes() throws {
        let prompt = "Rewrite the release notes for the menu bar strip"
        let steps = [
            AntigravityDBFixture.Step(idx: 0, type: 14, payload: AntigravityProtoFixture.userStepPayload(prompt)),
            AntigravityDBFixture.Step(
                idx: 1, type: 132,
                payload: AntigravityProtoFixture.stepPayload(texts: ["Reading the input chunk before translating it."])
            )
        ]
        let url = try writeConversation(surface: "antigravity-cli", steps: steps)
        let document = try adapter.parseTranscript(fileURL: url, range: nil)
        XCTAssertEqual(document.messages.map(\.role), [.user, .assistant])
        XCTAssertEqual(document.messages.first?.text, prompt)
    }

    func testFallbackTitleReadsOnlyItsBoundedStepPrefix() throws {
        let steps = (0..<100).map { index in
            AntigravityDBFixture.Step(
                idx: index,
                type: 15,
                payload: AntigravityProtoFixture.stepPayload(texts: ["Readable step \(index)"])
            )
        }
        let url = try writeConversation(steps: steps)
        let prefix = try XCTUnwrap(AntigravityLiveSQLite.firstSteps(at: url, limit: 12))
        XCTAssertEqual(prefix.count, 12)
        XCTAssertEqual(prefix.first?.idx, 0)
        XCTAssertEqual(prefix.last?.idx, 11)
    }

    func testMetadataFallsBackToFileDatesWithoutGenMetadata() throws {
        let url = try writeConversation()
        let summary = try adapter.extractMetadata(fileURL: url)
        XCTAssertEqual(summary.messageCount, 0)
        XCTAssertNotNil(summary.createdAt)
        XCTAssertNotNil(summary.lastActiveAt)
    }

    // MARK: - Title chain

    func testDisjointSummaryRowsStillLeaveEveryConversationListed() throws {
        let url = try writeConversation(surface: "antigravity-cli")
        // Exactly the observed shape: the summaries store knows about
        // conversations that no longer exist on disk, and knows nothing
        // about the ones that do.
        try AntigravityDBFixture.writeSummaries(
            at: home.appendingPathComponent(".gemini/antigravity-cli/conversation_summaries.db"),
            rows: [
                (id: "aaaaaaaa-1111-2222-3333-444444444444", title: "Stale title",
                 preview: "gone", workspaces: "[\"file:///Users/example/gone\"]"),
                (id: "bbbbbbbb-1111-2222-3333-444444444444", title: "Another stale title",
                 preview: "gone", workspaces: "")
            ]
        )

        let summary = try adapter.extractMetadata(fileURL: url)
        XCTAssertEqual(summary.sessionID, conversationID)
        // Known system / assistant / tool steps are not titles. The first
        // unknown step is the only human-prompt candidate without side data.
        XCTAssertEqual(summary.title, "An unrecognized step still shows its text.")
        XCTAssertNil(summary.projectDir)
    }

    func testSummaryRowWinsWhenItMatchesTheConversation() throws {
        let url = try writeConversation(surface: "antigravity-cli")
        try AntigravityDBFixture.writeSummaries(
            at: home.appendingPathComponent(".gemini/antigravity-cli/conversation_summaries.db"),
            rows: [(id: conversationID, title: "Hydrated title", preview: "preview",
                    workspaces: "[\"file:///Users/example/proj\"]")]
        )

        let summary = try adapter.extractMetadata(fileURL: url)
        XCTAssertEqual(summary.title, "Hydrated title")
        XCTAssertEqual(summary.projectDir, "/Users/example/proj")
    }

    func testIDEConversationsHydrateFromTheSharedCLISummariesStore() throws {
        // Observed shape: the IDE surface has no summaries store of its
        // own, `title` is empty, and the usable label lives in `preview`
        // as a markdown heading.
        let url = try writeConversation(surface: "antigravity")
        try AntigravityDBFixture.writeSummaries(
            at: home.appendingPathComponent(".gemini/antigravity-cli/conversation_summaries.db"),
            rows: [(id: conversationID, title: "", preview: "### 翻译项目启动与核心术语确认",
                    workspaces: "[\"file:///Users/example/agy%20misc\"]")]
        )

        let summary = try adapter.extractMetadata(fileURL: url)
        XCTAssertEqual(summary.title, "翻译项目启动与核心术语确认")
        XCTAssertEqual(summary.projectDir, "/Users/example/agy misc")
    }

    func testHistoryProvidesTitleAndWorkingDirectoryForTheCLI() throws {
        let url = try writeConversation(surface: "antigravity-cli")
        try writeHistory([
            "{\"display\":\"exit\",\"timestamp\":1779249577634,\"workspace\":\"/Users/example/other\"}",
            "{\"display\":\"Summarize today's releases\",\"timestamp\":1779249622163,"
                + "\"workspace\":\"/Users/example/proj\",\"conversationId\":\"\(conversationID)\"}",
            "{\"display\":\"and then translate them\",\"timestamp\":1779249722163,"
                + "\"workspace\":\"/Users/example/proj\",\"conversationId\":\"\(conversationID)\"}",
            "not json at all"
        ])

        let summary = try adapter.extractMetadata(fileURL: url)
        XCTAssertEqual(summary.title, "Summarize today's releases")
        XCTAssertEqual(summary.projectDir, "/Users/example/proj")
    }

    func testHistoryWorkingDirectoryOutranksTheSummaryRow() throws {
        let url = try writeConversation(surface: "antigravity-cli")
        try writeHistory([
            "{\"display\":\"Prompt text\",\"timestamp\":1779249622163,"
                + "\"workspace\":\"/Users/example/current\",\"conversationId\":\"\(conversationID)\"}"
        ])
        try AntigravityDBFixture.writeSummaries(
            at: home.appendingPathComponent(".gemini/antigravity-cli/conversation_summaries.db"),
            rows: [(id: conversationID, title: "Hydrated title", preview: "preview",
                    workspaces: "[\"file:///Users/example/stale\"]")]
        )

        let summary = try adapter.extractMetadata(fileURL: url)
        XCTAssertEqual(summary.title, "Hydrated title")
        XCTAssertEqual(summary.projectDir, "/Users/example/current")
    }

    func testTitleFallsBackToAShortenedConversationID() throws {
        let url = try writeConversation(steps: [
            AntigravityDBFixture.Step(idx: 0, type: 15, payload: nil),
            AntigravityDBFixture.Step(
                idx: 1, type: 15,
                payload: AntigravityProtoFixture.stepPayload(texts: [], noise: ["shortid", "sessionID"])
            )
        ])
        XCTAssertEqual(try adapter.extractMetadata(fileURL: url).title, "Conversation 6529ee47…")
    }

    func testThePlaceholderTitleIsMarkedAsSuch() throws {
        let url = try writeConversation(steps: [AntigravityDBFixture.Step(idx: 0, type: 15, payload: nil)])
        let summary = try adapter.extractMetadata(fileURL: url)
        XCTAssertTrue(summary.hasPlaceholderTitle)
        XCTAssertEqual(
            SessionSummary.placeholderTitle(provider: .antigravity, sessionID: conversationID), summary.title
        )
        // A row read back from the index answers the same way.
        let stored = SessionSummary(provider: .antigravity, sessionID: conversationID, title: summary.title,
                                    sourcePath: url.path)
        XCTAssertTrue(stored.hasPlaceholderTitle)
        XCTAssertFalse(stored.withTitle("Real title").hasPlaceholderTitle)
        XCTAssertNil(SessionSummary.placeholderTitle(provider: .codex, sessionID: conversationID))
    }

    /// agy CLI builds that stopped attributing `history.jsonl` lines still
    /// record the workspace URI on some user steps: field 19 → 12 → 12.
    func testACLIConversationTakesItsWorkspaceFromTheUserStep() throws {
        typealias P = AntigravityProtoFixture
        var payload = P.varintField(1, 14)
        payload += P.message(19, P.string(2, "Fix the flaky test")
            + P.message(12, P.message(1, P.string(3, "/Users/example/.gemini/scratch"))
                + P.string(12, "file:///Users/example/my%20proj")))
        let url = try writeConversation(surface: "antigravity-cli", steps: [
            AntigravityDBFixture.Step(idx: 0, type: 14, payload: Data(payload))
        ])
        // History lines without a conversation id cannot be attributed.
        try writeHistory([
            #"{"display":"/model","timestamp":1780000000000,"type":"slash_command","workspace":"/Users/example/elsewhere"}"#
        ])
        let summary = try adapter.extractMetadata(fileURL: url)
        XCTAssertEqual(summary.projectDir, "/Users/example/my proj")
        XCTAssertEqual(summary.title, "Fix the flaky test")
        XCTAssertNil(AntigravitySessionAdapter.workspace(inStepPayload: P.userStepPayload("no uri")))
    }

    // MARK: - Transcript

    func testTranscriptMapsStepTypesToRolesAndLabelsUnknownOnes() throws {
        let url = try writeConversation()
        let document = try adapter.parseTranscript(fileURL: url, range: nil)

        // Type 14 is the user's own turn, so a transcript shows it as one.
        XCTAssertEqual(document.messages.map(\.role), [.user, .assistant, .tool, .other])
        XCTAssertEqual(document.messages.map(\.text), [
            "You are a translation worker for this workspace.",
            "Reading the input chunk before translating it.",
            "Searching the web for release notes.",
            "Step 999: An unrecognized step still shows its text."
        ])
        XCTAssertEqual(document.totalMessageCount, 4)
        XCTAssertFalse(document.truncated)
    }

    func testTranscriptDropsProtobufNoiseAroundTheRealText() throws {
        let url = try writeConversation(steps: [
            AntigravityDBFixture.Step(
                idx: 0, type: 15,
                payload: AntigravityProtoFixture.stepPayload(
                    texts: ["The actual model reply, in prose.", "翻译项目启动与核心术语确认"]
                )
            )
        ])
        let document = try adapter.parseTranscript(fileURL: url, range: nil)

        XCTAssertEqual(document.messages.count, 1)
        let text = try XCTUnwrap(document.messages.first?.text)
        XCTAssertTrue(text.contains("The actual model reply, in prose."))
        XCTAssertTrue(text.contains("翻译项目启动与核心术语确认"))
        for noise in AntigravityProtoFixture.defaultNoise {
            XCTAssertFalse(text.contains(noise), "noise leaked into the transcript: \(noise)")
        }
        XCTAssertFalse(text.contains("sessionID"))
    }

    func testTranscriptHonorsARange() throws {
        let url = try writeConversation()
        let document = try adapter.parseTranscript(fileURL: url, range: 1..<3)
        XCTAssertEqual(document.messages.map(\.role), [.assistant, .tool])
        XCTAssertEqual(document.totalMessageCount, 4)
        XCTAssertTrue(document.truncated)
    }

    func testTurnCardsAppearOnlyForRegionsWithoutStepText() throws {
        // idx 0 has readable text, idx 1 does not — so only the second
        // turn is represented by its token card.
        let url = try writeConversation(
            steps: [
                AntigravityDBFixture.Step(
                    idx: 0, type: 15,
                    payload: AntigravityProtoFixture.stepPayload(texts: ["Model reply with content."])
                ),
                AntigravityDBFixture.Step(idx: 1, type: 15, payload: nil)
            ],
            turns: [
                AntigravityDBFixture.Turn(
                    idx: 0, blob: AntigravityProtoFixture.turnBlob(seconds: base, input: 1_000, output: 200)
                ),
                AntigravityDBFixture.Turn(
                    idx: 1,
                    blob: AntigravityProtoFixture.turnBlob(seconds: base + 60, input: 7, output: 9)
                )
            ]
        )

        let document = try adapter.parseTranscript(fileURL: url, range: nil)
        XCTAssertEqual(document.messages.map(\.role), [.assistant, .other])
        XCTAssertEqual(document.messages.map(\.text), [
            "Model reply with content.",
            "Turn — gemini-3-flash-a · in 7 · out 9"
        ])
        XCTAssertEqual(document.messages.last?.timestamp?.timeIntervalSince1970, TimeInterval(base + 60))
    }

    func testTranscriptReadsADatabaseWithAnOpenWriteAheadLog() throws {
        let url = conversationsDirectory(surface: "antigravity-cli")
            .appendingPathComponent("\(conversationID).db")
        let handle = try AntigravityDBFixture.write(
            at: url, steps: defaultSteps, turns: defaultTurns, walMode: true, keepOpen: true
        )
        defer { if let handle { sqlite3_close_v2(handle) } }

        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path + "-wal"))
        let document = try adapter.parseTranscript(fileURL: url, range: nil)
        XCTAssertEqual(document.messages.count, 4)
        XCTAssertEqual(try adapter.extractMetadata(fileURL: url).messageCount, 2)
    }

    // MARK: - Protobuf-only conversations

    func testProtobufSnapshotsAreListedWithoutContent() throws {
        let url = conversationsDirectory(surface: "antigravity")
            .appendingPathComponent("\(conversationID).pb")
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try Data([0x00, 0x01, 0x02]).write(to: url)

        let summary = try adapter.extractMetadata(fileURL: url)
        XCTAssertEqual(summary.sessionID, conversationID)
        XCTAssertEqual(summary.providerVariant, "ide")
        XCTAssertEqual(summary.messageCount, SessionSummary.unknownMessageCount)
        XCTAssertFalse(summary.hasKnownMessageCount)
        XCTAssertEqual(summary.title, "Conversation 6529ee47…")
        XCTAssertEqual(try adapter.parseTranscript(fileURL: url, range: nil), .empty)
    }

    // MARK: - Deletion

    func testDeletionIsRefusedForEverySurface() throws {
        for surface in ["antigravity", "antigravity-cli", "antigravity-ide"] {
            let url = try writeConversation(surface: surface)
            let summary = try adapter.extractMetadata(fileURL: url)
            XCTAssertThrowsError(try adapter.deletionPlan(for: summary, homeDirectory: home.path)) { error in
                XCTAssertEqual(error as? SessionDeleteError, .providerIsReadOnly(.antigravity))
            }
        }
    }

    func testDeleterRefusesAntigravitySessionsAndLeavesTheFileInPlace() throws {
        let url = try writeConversation()
        let summary = try adapter.extractMetadata(fileURL: url)
        let outcomes = SessionDeleter(homeDirectory: home.path).delete(
            [summary], registry: SessionProviderRegistry.standard(homeDirectory: home.path)
        )
        XCTAssertEqual(outcomes.first?.success, false)
        XCTAssertEqual(outcomes.first?.failureReason, .providerIsReadOnly(.antigravity))
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }

    // MARK: - Text heuristics

    func testProseFilterKeepsSentencesAndDropsIdentifierNoise() {
        XCTAssertTrue(AntigravityStepText.isProse("Reading the input JSON file"))
        XCTAssertTrue(AntigravityStepText.isProse("翻译项目启动与核心术语确认"))
        XCTAssertTrue(AntigravityStepText.isProse("已经完成了"))

        XCTAssertFalse(AntigravityStepText.isProse("short"))
        XCTAssertFalse(AntigravityStepText.isProse("sessionID"))
        XCTAssertFalse(AntigravityStepText.isProse("e702954a-f739-425f-b5d3-565dafc7882e"))
        XCTAssertFalse(AntigravityStepText.isProse("/Users/example/proj/scratch/chunk_7.json"))
        XCTAssertFalse(AntigravityStepText.isProse("dGhpc2lzYmFzZTY0bm9pc2VBQkNERUZHSA=="))
        XCTAssertFalse(AntigravityStepText.isProse("-3750763034362895579P"))
    }
}
