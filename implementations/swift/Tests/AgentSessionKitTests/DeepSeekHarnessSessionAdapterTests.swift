import XCTest
@testable import AgentSessionKit

final class DeepSeekHarnessSessionAdapterTests: XCTestCase {
    private var home: URL!
    private let adapter = DeepSeekHarnessSessionAdapter()
    private let sessionID = "session-5c0ffee1-7a1b-4c2d-8e3f-0123456789ab"
    private let parentID = "session-9a9a9a9a-0000-4000-8000-000000000001"

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory
            .appendingPathComponent("ASKDeepSeekHarnessTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: home)
    }

    // MARK: - Fixtures

    private func line(_ object: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
    }

    private func header(
        id: String? = nil, version: Int = 4, seeded: Bool = false, seedLength: Int? = nil,
        parent: String? = nil, depth: Int = 0
    ) -> String {
        var object: [String: Any] = [
            "type": "session", "version": version, "id": id ?? sessionID, "createdAt": 1_780_000_000_000,
            "cwd": "/Users/example/proj", "isSeeded": seeded, "delegationDepth": depth, "agentPreset": "default"
        ]
        if let seedLength { object["seedLength"] = seedLength }
        if let parent { object["parentSession"] = parent }
        return line(object)
    }

    private func event(_ type: String, _ seq: Int, _ data: [String: Any]) -> String {
        line(["type": type, "seq": seq, "time": 1_780_000_000_000 + seq * 1_000, "data": data])
    }

    private func user(_ seq: Int, _ text: String, kind: String = "user") -> String {
        event("user/message", seq, ["id": "u\(seq)", "role": "user", "content": [["type": "text", "text": text]],
                                     "source": ["kind": kind]])
    }

    private func assistant(_ seq: Int, _ content: [[String: Any]], model: String = "deepseek-v4", input: Int = 100) -> String {
        event("assistant/message", seq, [
            "message": ["id": "a\(seq)", "role": "assistant", "content": content,
                        "source": ["kind": "model", "model": model, "provider": "deepseek",
                                   "replayState": ["response": ["model": model, "provider": "deepseek",
                                                                "responseId": "resp-\(seq)"]]]],
            "usage": ["inputTokens": input, "outputTokens": 20, "cacheReadTokens": 300, "cacheWriteTokens": 0],
            "turn": 1, "step": seq
        ])
    }

    private func conversation(from start: Int = 1) -> [String] {
        [
            user(start, "<runtime>env</runtime>", kind: "runtime-context"),
            user(start + 1, "Tidy the build script"),
            assistant(start + 2, [["type": "reasoning", "text": "hmm"], ["type": "text", "text": "Reading it."],
                                  ["type": "tool-call", "id": "c1", "name": "read", "arguments": "{\"path\":\"b.sh\"}"]]),
            event("tool/call", start + 3, ["name": "read", "arguments": "{}", "callId": "c1"]),
            event("tool/result", start + 4, ["message": ["role": "tool", "content": [["type": "text", "text": "#!/bin/sh"]],
                                                          "source": ["kind": "tool", "callId": "c1"]]]),
            assistant(start + 5, [["type": "text", "text": "Done."]]),
            event("session/title", start + 6, ["title": "Build script tidy", "source": ["kind": "provider"]]),
            line(["type": "text-chunks", "seq0": 99, "time0": 1, "data": [:]])
        ]
    }

    @discardableResult
    private func write(
        _ lines: [String], id: String? = nil, name: String = "session.v4.jsonl", compressedFrames: Int = 0
    ) throws -> URL {
        let directory = home.appendingPathComponent(".dsh/sessions/--Users-example-proj--/\(id ?? sessionID)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data().write(to: directory.appendingPathComponent("session.lock"))
        let url = directory.appendingPathComponent(name)
        let text = lines.joined(separator: "\n") + "\n"
        if compressedFrames > 0 {
            // Appended a batch at a time: one zstd frame per batch.
            let all = Array(text.utf8)
            let size = (all.count + compressedFrames - 1) / compressedFrames
            var data = Data()
            var cursor = 0
            while cursor < all.count {
                let end = min(all.count, cursor + size)
                data.append(ZstdTestFrame.wrap(Data(all[cursor..<end])))
                cursor = end
            }
            try data.write(to: url)
        } else {
            try text.write(to: url, atomically: true, encoding: .utf8)
        }
        return url
    }

    // MARK: - Discovery

    func testDiscoveryPicksTheNewestFormatFileAndSkipsLinks() throws {
        try write([header(version: 0)] + conversation(), name: "session.jsonl.zstd", compressedFrames: 1)
        let newest = try write([header()] + conversation(), name: "session.v4.jsonl.zstd", compressedFrames: 2)
        let elsewhere = home.appendingPathComponent("elsewhere", isDirectory: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: home.appendingPathComponent(".dsh/sessions/--Users-example-proj--/session-link"),
            withDestinationURL: newest.deletingLastPathComponent()
        )
        XCTAssertEqual(adapter.discoverSessionFiles(homeDirectory: home.path).map(SessionTestPaths.canonical), [SessionTestPaths.canonical(newest)])
        XCTAssertEqual(DeepSeekHarnessSessionAdapter.formatVersion(ofFileName: "session.v12.jsonl"), 12)
        XCTAssertNil(DeepSeekHarnessSessionAdapter.formatVersion(ofFileName: "session.lock"))
    }

    func testALinkedSessionFileIsNotRead() throws {
        let url = try write([header()] + conversation())
        let outside = home.appendingPathComponent("outside.jsonl")
        try FileManager.default.moveItem(at: url, to: outside)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: outside)
        XCTAssertEqual(adapter.discoverSessionFiles(homeDirectory: home.path), [])
        XCTAssertThrowsError(try adapter.extractMetadata(fileURL: url))
    }

    func testLinkedProjectAndRootDirectoriesAreNotFollowed() throws {
        let real = try write([header()] + conversation())
        let outside = home.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.moveItem(at: real.deletingLastPathComponent().deletingLastPathComponent(), to: outside)
        try FileManager.default.createSymbolicLink(
            at: home.appendingPathComponent(".dsh/sessions/--Users-example-proj--"), withDestinationURL: outside
        )
        XCTAssertEqual(adapter.discoverSessionFiles(homeDirectory: home.path), [])
        try FileManager.default.removeItem(at: home.appendingPathComponent(".dsh/sessions"))
        try FileManager.default.createSymbolicLink(at: home.appendingPathComponent(".dsh/sessions"),
                                                   withDestinationURL: home.appendingPathComponent("elsewhere"))
        XCTAssertEqual(adapter.discoverSessionFiles(homeDirectory: home.path), [])
    }

    // MARK: - Metadata

    func testMetadataFromAMultiFrameCompressedLog() throws {
        let url = try write([header()] + conversation(), name: "session.v4.jsonl.zstd", compressedFrames: 3)
        let summary = try adapter.extractMetadata(fileURL: url)
        XCTAssertEqual(summary.provider, .deepSeekHarness)
        XCTAssertEqual(summary.harness, .deepSeekHarness)
        XCTAssertEqual(summary.sessionID, sessionID)
        XCTAssertEqual(summary.title, "Build script tidy")
        XCTAssertEqual(summary.summary, "Done.")
        XCTAssertEqual(summary.model, "deepseek-v4")
        XCTAssertEqual(summary.projectDir, "/Users/example/proj")
        XCTAssertEqual(summary.createdAt, Date(timeIntervalSince1970: 1_780_000_000))
        XCTAssertNil(summary.parentSessionID)
    }

    func testTitleFallsBackToTheFirstTypedPrompt() throws {
        let url = try write([header()] + conversation().filter { !$0.contains("session/title") })
        XCTAssertEqual(try adapter.extractMetadata(fileURL: url).title, "Tidy the build script")
    }

    func testADelegatedSessionNamesItsParent() throws {
        let url = try write([header(parent: parentID, depth: 1)] + conversation())
        let summary = try adapter.extractMetadata(fileURL: url)
        XCTAssertEqual(summary.parentSessionID, parentID)
        XCTAssertEqual(summary.providerVariant, "subagent:\(parentID)")
    }

    func testAHeaderlessOrMisplacedFileIsInvalid() throws {
        let url = try write(conversation())
        XCTAssertThrowsError(try adapter.extractMetadata(fileURL: url))
        let other = try write([header(id: parentID)] + conversation(), id: sessionID + "-x")
        XCTAssertThrowsError(try adapter.extractMetadata(fileURL: other), "directory must name the session")
    }

    // MARK: - Transcript

    func testTranscriptKeepsOnlyTypedPromptsAndDropsReasoning() throws {
        let url = try write([header()] + conversation() + ["{torn"])
        let document = try adapter.parseTranscript(fileURL: url)
        XCTAssertEqual(document.messages.map(\.role), [.user, .assistant, .tool, .tool, .assistant])
        XCTAssertEqual(document.messages[0].text, "Tidy the build script")
        XCTAssertEqual(document.messages[2].text, "[Tool: read]\n{\"path\":\"b.sh\"}")
        XCTAssertEqual(document.messages[3].text, "#!/bin/sh")
        XCTAssertFalse(document.messages.contains { $0.text.contains("hmm") })
    }

    func testATruncatedLastFrameStillReadsWhatCameBefore() throws {
        let url = try write([header()] + conversation(), name: "session.v4.jsonl.zstd", compressedFrames: 2)
        var data = try Data(contentsOf: url)
        data.append(ZstdTestFrame.wrap(Data("{\"type\":\"user/message\"".utf8)).prefix(20))
        try data.write(to: url)
        let document = try adapter.parseTranscript(fileURL: url)
        XCTAssertTrue(document.truncated)
        XCTAssertEqual(document.messages.count, 5)
        XCTAssertEqual(try adapter.extractMetadata(fileURL: url).title, "Build script tidy")
    }

    // MARK: - Forks

    func testAForkDropsTheEventsItInheritedFromFormat2On() throws {
        let seed = [user(1, "Parent prompt"), assistant(2, [["type": "text", "text": "Parent reply"]], input: 999),
                    event("session/title", 3, ["title": "Parent title"]),
                    event("session/end-seed", 4, ["inherited": true])]
        let url = try write([header(seeded: true)] + seed + conversation(from: 10))
        let document = try adapter.parseTranscript(fileURL: url)
        XCTAssertFalse(document.messages.contains { $0.text.contains("Parent") })
        XCTAssertEqual(try adapter.extractMetadata(fileURL: url).title, "Build script tidy")
        let usage = try adapter.tokenUsage(fileURL: url)
        XCTAssertEqual(usage.count, 2)
        XCTAssertFalse(usage.contains { $0.inputTokens == 999 })
    }

    func testAnOldFormatForkDropsItsSeedLength() throws {
        let seed = [user(1, "Parent prompt"), assistant(2, [["type": "text", "text": "Parent reply"]], input: 999)]
        let url = try write([header(version: 1, seeded: true, seedLength: 3)] + seed + conversation(from: 10))
        let document = try adapter.parseTranscript(fileURL: url)
        XCTAssertEqual(document.messages.first?.text, "Tidy the build script")
        XCTAssertFalse(try adapter.tokenUsage(fileURL: url).contains { $0.inputTokens == 999 })
    }

    func testAForkWhosePrefixOutrunsTheMetadataBudgetClaimsNothingOfItsSource() throws {
        // More inherited events than a metadata walk reads: the walk stops
        // inside the seed and must not report the source's facts.
        var seed = [user(1, "Parent prompt"), assistant(2, [["type": "text", "text": "Parent reply"]], model: "parent-model"),
                    event("session/title", 3, ["title": "Parent title"])]
        for seq in 4..<(DeepSeekHarnessSessionAdapter.maxMetadataLines + 10) {
            seed.append(event("step/start", seq, ["turn": 1]))
        }
        let end = DeepSeekHarnessSessionAdapter.maxMetadataLines + 10
        let url = try write([header(seeded: true)] + seed + [event("session/end-seed", end, ["inherited": true])]
                            + conversation(from: end + 1))
        let summary = try adapter.extractMetadata(fileURL: url)
        XCTAssertNil(summary.title)
        XCTAssertNil(summary.model)
        XCTAssertNil(summary.summary)
        // A full read gets past the seed and sees only the fork's own turn.
        XCTAssertEqual(try adapter.parseTranscript(fileURL: url).messages.first?.text, "Tidy the build script")
    }

    func testAMetadataWalkStopsAtItsByteBudgetInsideAnUnterminatedRecord() throws {
        // A record with no newline, far larger than the budget: the walk must
        // stop reading at the budget rather than buffer the record whole.
        let huge = "{\"type\":\"user/message\",\"seq\":1,\"data\":{\"content\":\"" + String(repeating: "x", count: 1 << 20)
        let url = try write([header(), huge])
        let budget: Int64 = 64 * 1024
        let read = try DeepSeekHarnessSessionAdapter.read(
            url, need: .metadata, metadataByteBudget: budget, metadataLineBudget: 16 * 1024
        )
        XCTAssertNotNil(read.header)
        XCTAssertLessThanOrEqual(read.bytesRead, budget)
        XCTAssertNil(read.firstPrompt)
        // The public entry point still yields the row from the header.
        XCTAssertNoThrow(try adapter.extractMetadata(fileURL: url))
    }

    func testAMetadataWalkSkipsAnOversizedRecordAndKeepsReading() throws {
        let big = user(1, String(repeating: "y", count: 64 * 1024))
        let url = try write([header(), big, user(2, "Second prompt"), event("session/title", 3, ["title": "Kept"])])
        let read = try DeepSeekHarnessSessionAdapter.read(url, need: .metadata, metadataLineBudget: 16 * 1024)
        XCTAssertEqual(read.firstPrompt, "Second prompt")
        XCTAssertEqual(read.title, "Kept")
    }

    func testAHalfWrittenSeedYieldsNothing() throws {
        let seed = [user(1, "Parent prompt"), assistant(2, [["type": "text", "text": "Parent reply"]]),
                    event("session/title", 3, ["title": "Parent title"])]
        let url = try write([header(seeded: true)] + seed)
        let summary = try adapter.extractMetadata(fileURL: url)
        XCTAssertNil(summary.title)
        XCTAssertNil(summary.model)
        XCTAssertEqual(try adapter.parseTranscript(fileURL: url).messages, [])
        XCTAssertEqual(try adapter.tokenUsage(fileURL: url), [])
        // Before format 2: an event without a seq is not trusted to be past the seed.
        let old = try write([header(version: 1, seeded: true, seedLength: 50),
                             line(["type": "session/title", "time": 1, "data": ["title": "Parent title"]]),
                             user(3, "Parent prompt")], id: sessionID, name: "session.v1.jsonl")
        XCTAssertNil(try adapter.extractMetadata(fileURL: old).title)
    }

    // MARK: - Usage

    func testUsagePerAssistantMessage() throws {
        let url = try write([header()] + conversation())
        let usage = try adapter.tokenUsage(fileURL: url)
        XCTAssertEqual(usage.count, 2)
        XCTAssertEqual(usage[0].model, "deepseek-v4")
        XCTAssertEqual(usage[0].modelProvider, "deepseek")
        XCTAssertEqual(usage[0].inputTokens, 100)
        XCTAssertEqual(usage[0].cacheReadTokens, 300)
        XCTAssertEqual(usage[0].requestID, "resp-3")
        XCTAssertFalse(usage[0].isSessionTotal)
    }

    func testReadOnlyAndNoResume() throws {
        let summary = try adapter.extractMetadata(fileURL: try write([header()] + conversation()))
        XCTAssertFalse(SessionProvider.deepSeekHarness.supportsDeletion)
        XCTAssertThrowsError(try adapter.deletionPlan(for: summary, homeDirectory: home.path))
        XCTAssertThrowsError(try SessionResumeCommandBuilder.command(provider: .deepSeekHarness, sessionID: sessionID))
    }
}
