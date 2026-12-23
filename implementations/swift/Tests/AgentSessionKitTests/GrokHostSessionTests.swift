import XCTest
@testable import AgentSessionKit

final class GrokHostSessionTests: XCTestCase {
    private var home: URL!
    private let cli = GrokSessionAdapter()
    private let desktop = CursorSessionAdapter()

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("GrokHostSessionTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: home)
    }

    func testCLIAndDesktopCardsAndTranscripts() throws {
        let cliMetadata = try card("cli-fixture", store: "agent-host")
        let desktopMetadata = try card("desktop-fixture", store: "agent-host-daemon", overrides: [
            "isArchived": true, "workspacePaths": NSNull(), "updatedAtMs": NSNull()
        ])
        _ = try body("cli-fixture", store: "agent-host")
        _ = try body("desktop-fixture", store: "agent-host-daemon")

        XCTAssertEqual(cli.discoverSessionFiles(homeDirectory: home.path).map(\.path), [cliMetadata.path])
        XCTAssertEqual(desktop.discoverSessionFiles(homeDirectory: home.path).map(\.path), [desktopMetadata.path])
        let cliSummary = try cli.extractMetadata(fileURL: cliMetadata)
        let desktopSummary = try desktop.extractMetadata(fileURL: desktopMetadata)
        XCTAssertEqual(cliSummary.sessionID, "cli-fixture")
        XCTAssertEqual(desktopSummary.sessionID, "desktop-fixture")
        XCTAssertEqual(cliSummary.provider, .grok)
        XCTAssertEqual(cliSummary.harness, .grokBuild)
        XCTAssertEqual(desktopSummary.provider, .cursor)
        XCTAssertEqual(desktopSummary.harness, .cursor)
        XCTAssertEqual(cliSummary.title, "Synthetic title")
        XCTAssertEqual(desktopSummary.title, "Synthetic title")
        XCTAssertEqual(cliSummary.projectDir, "/Users/example/project")
        XCTAssertNil(desktopSummary.projectDir)
        XCTAssertNil(cliSummary.model)
        XCTAssertEqual(cliSummary.isArchived, false)
        XCTAssertEqual(desktopSummary.isArchived, true)
        XCTAssertEqual(cliSummary.createdAt, Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertEqual(cliSummary.lastActiveAt, Date(timeIntervalSince1970: 1_700_000_123.456))
        XCTAssertEqual(desktopSummary.lastActiveAt, desktopSummary.createdAt)

        for transcript in [try cli.parseTranscript(fileURL: cliMetadata),
                           try desktop.parseTranscript(fileURL: desktopMetadata)] {
            XCTAssertEqual(transcript.messages.map(\.text), ["Synthetic question", "Synthetic answer"])
            XCTAssertEqual(transcript.messages.map(\.role), [.user, .assistant])
        }
        XCTAssertEqual(try desktop.parseTranscript(fileURL: desktopMetadata, range: 1..<2).messages.map(\.seq), [1])
        XCTAssertEqual(try SessionResumeCommandBuilder.command(provider: .grok, sessionID: cliSummary.sessionID),
                       "grok --resume cli-fixture")
        XCTAssertThrowsError(try SessionResumeCommandBuilder.command(provider: .cursor, sessionID: "deadbeef")) {
            XCTAssertEqual($0 as? SessionResumeError, .resumeUnavailable)
        }
        XCTAssertThrowsError(try cli.deletionPlan(for: cliSummary, homeDirectory: home.path)) {
            XCTAssertEqual($0 as? SessionDeleteError, .providerIsReadOnly(.grok))
        }
    }

    func testRejectsMismatchedMetadataAndKeepsCardsWithoutBodies() throws {
        let mismatch = try card("wrong-directory", store: "agent-host", overrides: ["sessionId": "other-id"])
        _ = try body("wrong-directory", store: "agent-host")
        _ = try card("future-version", store: "agent-host", overrides: ["schemaVersion": 2])
        let missing = try card("no-export", store: "agent-host", overrides: [
            "title": NSNull(), "workspacePaths": ["/Users/example/one", "/Users/example/two"]
        ])
        _ = try write("ignored", ".grok/agent-host/projects/sample/agent-transcripts/no-export/subagents/child.jsonl")
        XCTAssertThrowsError(try cli.extractMetadata(fileURL: mismatch))
        XCTAssertThrowsError(try cli.parseTranscript(fileURL: mismatch))
        let summaries = cli.discoverSessions(homeDirectory: home.path)
        XCTAssertEqual(summaries.map(\.sessionID), ["no-export"])
        XCTAssertNil(summaries.first?.title)
        XCTAssertNil(summaries.first?.projectDir)
        XCTAssertTrue(try cli.parseTranscript(fileURL: missing).messages.isEmpty)
    }

    func testHostLinksAreSkippedAtEachStoreBoundary() throws {
        let metadata = try card("link-check", store: "agent-host")
        let external = try body("link-check", store: "external")
        let projects = home.appendingPathComponent(".grok/agent-host/projects")
        try FileManager.default.createSymbolicLink(at: projects, withDestinationURL: external
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent())
        XCTAssertTrue(try cli.parseTranscript(fileURL: metadata).messages.isEmpty)

        let linkedMeta = home.appendingPathComponent(".grok/agent-host/sessions/linked/meta.json")
        try FileManager.default.createDirectory(at: linkedMeta.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: linkedMeta, withDestinationURL: metadata)
        XCTAssertEqual(cli.discoverSessionFiles(homeDirectory: home.path).map(\.path), [metadata.path])
        XCTAssertThrowsError(try cli.extractMetadata(fileURL: linkedMeta))

        let desktopRoot = home.appendingPathComponent(".grok/agent-host-daemon")
        try FileManager.default.createSymbolicLink(at: desktopRoot, withDestinationURL: home.appendingPathComponent(".grok/agent-host"))
        XCTAssertTrue(desktop.discoverSessionFiles(homeDirectory: home.path).isEmpty)
        XCTAssertThrowsError(try desktop.extractMetadata(fileURL: desktopRoot.appendingPathComponent("sessions/link-check/meta.json")))
    }

    func testCLIAndDesktopBodiesArriveAndDisappearIndependentlyOfMetadata() async throws {
        let cliCard = try card("late-cli", store: "agent-host")
        let desktopCard = try card("late-desktop", store: "agent-host-daemon", overrides: ["isArchived": true])
        let service = try index()
        await service.refreshIndex()
        let summaries = try await service.allSummaries()
        XCTAssertEqual(Set(summaries.map(\.sourcePath)), [cliCard.path, desktopCard.path])
        XCTAssertEqual(summaries.first { $0.provider == .cursor }?.isArchived, true)
        let before = try await service.search("lateexport")
        XCTAssertTrue(before.isEmpty)

        let cliBody = try body("late-cli", store: "agent-host", reply: "lateexport")
        _ = try body("late-desktop", store: "agent-host-daemon", reply: "lateexport")
        await service.refreshIndex()
        let hits = try await service.search("lateexport")
        XCTAssertEqual(Set(hits.map(\.summary.sourcePath)), [cliCard.path, desktopCard.path])

        try FileManager.default.removeItem(at: cliBody)
        await service.refreshIndex()
        let remaining = try await service.search("lateexport")
        XCTAssertEqual(remaining.map(\.summary.sourcePath), [desktopCard.path])
        let cliSummary = try await service.summary(provider: .grok, sessionID: "late-cli")
        XCTAssertNotNil(cliSummary)
    }

    func testVerifiedMigrationReplacesIndexedRowAndFallsBackToLegacyBody() async throws {
        let id = "aabbccdd-0000-0000-0000-000000000001"
        let blobID = CursorStoreFixture.BlobID(seed: 1)
        let legacy = try CursorStoreFixture.write(
            home: home,
            agentID: id,
            card: ["agentId": id, "name": "Legacy card", "latestRootBlobId": blobID.hex],
            blobs: [.init(id: blobID, message: CursorStoreFixture.assistantMessage("legacyfixture"))]
        )
        let service = try index()
        await service.refreshIndex()
        let initial = try await service.search("legacyfixture")
        XCTAssertEqual(initial.map { SessionPathGuard.pathComponents(URL(fileURLWithPath: $0.summary.sourcePath)) },
                       [SessionPathGuard.pathComponents(legacy)])

        let migrated = try card(id, store: "agent-host-daemon", overrides: [
            "origin": "migrated-from-renderer-cas", "isArchived": true
        ])
        XCTAssertEqual(desktop.discoverSessionFiles(homeDirectory: home.path).map(\.path), [migrated.path])
        XCTAssertEqual(try desktop.parseTranscript(fileURL: migrated).messages.map(\.text), ["legacyfixture"])
        let refresh = await service.refreshIndexFully()
        XCTAssertEqual(refresh.pruned, 1)
        let canonical = try await service.allSummaries()
        XCTAssertEqual(canonical.map(\.sourcePath), [migrated.path])
        XCTAssertEqual(canonical.first?.isArchived, true)
        let fallback = try await service.search("legacyfixture")
        XCTAssertEqual(fallback.map(\.summary.sourcePath), [migrated.path])
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacy.path))

        _ = try body(id, store: "agent-host-daemon", reply: "canonicalfixture")
        await service.refreshIndex()
        let replaced = try await service.search("legacyfixture")
        let updated = try await service.search("canonicalfixture")
        XCTAssertTrue(replaced.isEmpty)
        XCTAssertEqual(updated.map(\.summary.sourcePath), [migrated.path])
    }

    func testMigrationLeavesNativeAndAmbiguousMatchesIndependent() throws {
        let native = "aabbccdd-0000-0000-0000-000000000002"
        let ambiguous = "aabbccdd-0000-0000-0000-000000000003"
        let mismatched = "aabbccdd-0000-0000-0000-000000000004"
        let absent = "aabbccdd-0000-0000-0000-000000000005"
        let duplicateLogs = "aabbccdd-0000-0000-0000-000000000007"
        _ = try card(native, store: "agent-host-daemon")
        _ = try CursorStoreFixture.write(home: home, agentID: native, card: ["agentId": native], blobs: [])
        for id in [ambiguous, mismatched, absent, duplicateLogs] {
            _ = try card(id, store: "agent-host-daemon", overrides: ["origin": "migrated-from-renderer-cas"])
        }
        for workspace in ["first", "second"] {
            _ = try CursorStoreFixture.write(home: home, agentID: ambiguous, workspaceHash: workspace,
                                             card: ["agentId": ambiguous], blobs: [])
            _ = try write("""
            {"role":"assistant","message":{"content":"Synthetic duplicate log"}}
            """, ".cursor/projects/\(workspace)/agent-transcripts/\(duplicateLogs)/\(duplicateLogs).jsonl")
        }
        _ = try CursorStoreFixture.write(home: home, agentID: mismatched,
                                         card: ["agentId": "wrong-card-id"], blobs: [])
        let sources = desktop.discoverSessions(homeDirectory: home.path)
        XCTAssertEqual(sources.filter { $0.sessionID == native }.count, 2)
        XCTAssertEqual(sources.filter { $0.sessionID == ambiguous }.count, 3)
        XCTAssertEqual(sources.filter { $0.sessionID == mismatched }.count, 1)
        XCTAssertEqual(sources.filter { $0.sessionID == "wrong-card-id" }.count, 1)
        XCTAssertEqual(sources.filter { $0.sessionID == absent }.count, 1)
        XCTAssertEqual(sources.filter { $0.sessionID == duplicateLogs }.count, 3)
    }

    func testMigratedCardCanUseLegacyJSONLWithExactID() throws {
        let id = "aabbccdd-0000-0000-0000-000000000006"
        let metadata = try card(id, store: "agent-host-daemon", overrides: ["origin": "migrated-from-renderer-cas"])
        _ = try write("""
        {"role":"assistant","message":{"content":[{"type":"text","text":"legacy log fixture"}]}}
        """, ".cursor/projects/example/agent-transcripts/\(id)/\(id).jsonl")
        _ = try card(id, store: "agent-host")
        XCTAssertEqual(desktop.discoverSessionFiles(homeDirectory: home.path).map(\.path), [metadata.path])
        XCTAssertEqual(try desktop.parseTranscript(fileURL: metadata).messages.map(\.text), ["legacy log fixture"])
        XCTAssertEqual(cli.discoverSessions(homeDirectory: home.path).map(\.sessionID), [id])
    }

    // MARK: - Synthetic stores

    private func index() throws -> SessionIndexService {
        SessionIndexService(
            homeDirectory: home.path,
            store: try SessionIndexStore(url: home.appendingPathComponent("index.sqlite")),
            registry: SessionProviderRegistry(adapters: [cli, desktop]),
            bodyIndexing: { true }
        )
    }

    private func card(_ id: String, store: String, overrides: [String: Any] = [:]) throws -> URL {
        let fields: [String: Any] = [
            "schemaVersion": 1, "sessionId": id, "origin": "host-native",
            "createdAtMs": 1_700_000_000_000, "updatedAtMs": 1_700_000_123_456,
            "title": "Synthetic title", "isArchived": false,
            "workspacePaths": ["/Users/example/project"],
            "latestRootBlobIdHex": String(repeating: "ab", count: 32)
        ]
        let data = try JSONSerialization.data(withJSONObject: fields.merging(overrides) { _, replacement in replacement })
        return try write(String(decoding: data, as: UTF8.self), ".grok/\(store)/sessions/\(id)/meta.json")
    }

    private func body(_ id: String, store: String, reply: String = "Synthetic answer") throws -> URL {
        try write("""
        {"role":"user","message":{"content":[{"type":"text","text":"Synthetic question"}]}}
        {"type":"turn_ended","status":"error","error":"internal fixture status"}
        malformed fixture line
        {"role":"assistant","message":{"content":[{"type":"text","text":"\(reply)"}]}}
        {"type":"turn_ended","status":"success"}

        """, ".grok/\(store)/projects/sample/agent-transcripts/\(id)/\(id).jsonl")
    }

    private func write(_ text: String, _ path: String) throws -> URL {
        let url = home.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }
}
