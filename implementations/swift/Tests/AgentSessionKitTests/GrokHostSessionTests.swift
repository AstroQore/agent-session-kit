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
        // Without a host body covering the legacy transcript, both rows remain visible;
        // direct transcript reads on the migrated card can still fall back to legacy.
        XCTAssertEqual(desktop.discoverSessionFiles(homeDirectory: home.path).count, 2)
        XCTAssertEqual(try desktop.parseTranscript(fileURL: migrated).messages.map(\.text), ["legacyfixture"])
        await service.refreshIndex()
        let beforeBody = try await service.allSummaries()
        XCTAssertEqual(beforeBody.count, 2)

        // Once the host body arrives and covers the legacy transcript, the host card
        // replaces the legacy row and prunes it from the index.
        _ = try write("""
        {"role":"assistant","message":{"content":[{"type":"text","text":"legacyfixture"}]}}
        {"role":"assistant","message":{"content":[{"type":"text","text":"canonicalfixture"}]}}

        """, ".grok/agent-host-daemon/projects/sample/agent-transcripts/\(id)/\(id).jsonl")
        XCTAssertEqual(desktop.discoverSessionFiles(homeDirectory: home.path).map(\.path), [migrated.path])
        let refresh = await service.refreshIndexFully()
        XCTAssertEqual(refresh.pruned, 1)
        let canonical = try await service.allSummaries()
        XCTAssertEqual(canonical.map(\.sourcePath), [migrated.path])
        XCTAssertEqual(canonical.first?.isArchived, true)
        let updated = try await service.search("canonicalfixture")
        XCTAssertEqual(updated.map(\.summary.sourcePath), [migrated.path])
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacy.path))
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
        // Without a host body, both rows are kept while the migrated card can still read legacy fallback.
        XCTAssertEqual(desktop.discoverSessionFiles(homeDirectory: home.path).count, 2)
        XCTAssertEqual(try desktop.parseTranscript(fileURL: metadata).messages.map(\.text), ["legacy log fixture"])
        // Once the host body covers the legacy JSONL content, only the host card is listed.
        _ = try write("""
        {"role":"assistant","message":{"content":[{"type":"text","text":"legacy log fixture"}]}}
        """, ".grok/agent-host-daemon/projects/example/agent-transcripts/\(id)/\(id).jsonl")
        XCTAssertEqual(desktop.discoverSessionFiles(homeDirectory: home.path).map(\.path), [metadata.path])
        XCTAssertEqual(cli.discoverSessions(homeDirectory: home.path).map(\.sessionID), [id])
    }

    // MARK: - K1: Bounded host transcript reads & paging

    func testK1HostTranscriptBoundsPagingAndOversizedLines() throws {
        let meta = try card("k1-paged", store: "agent-host")
        var lines: [String] = []
        for i in 0..<30 {
            lines.append(#"{"role":"user","message":{"content":[{"type":"text","text":"question \#(i)"}]}}"#)
        }
        _ = try write(
            lines.joined(separator: "\n") + "\n",
            ".grok/agent-host/projects/sample/agent-transcripts/k1-paged/k1-paged.jsonl"
        )
        let page = try cli.parseTranscript(fileURL: meta, range: 0..<2)
        XCTAssertEqual(page.messages.map(\.text), ["question 0", "question 1"])
        XCTAssertTrue(page.truncated)
        XCTAssertEqual(page.totalMessageCount, SessionSummary.unknownMessageCount, "Paging should stop early and report unknown total")

        let oversizedMeta = try card("k1-oversized", store: "agent-host")
        let hugePayload = String(repeating: "x", count: 2_200_000)
        let oversizedContent = """
        {"role":"user","message":{"content":[{"type":"text","text":"before oversized"}]}}
        {"role":"assistant","message":{"content":[{"type":"text","text":"\(hugePayload)"}]}}
        {"role":"assistant","message":{"content":[{"type":"text","text":"after oversized"}]}}

        """
        _ = try write(
            oversizedContent,
            ".grok/agent-host/projects/sample/agent-transcripts/k1-oversized/k1-oversized.jsonl"
        )
        let full = try cli.parseTranscript(fileURL: oversizedMeta, range: nil)
        XCTAssertEqual(full.messages.map(\.text), ["before oversized", "after oversized"])
        XCTAssertTrue(full.truncated, "Skipping an oversized line must mark the transcript truncated")
    }

    // MARK: - K2: Conservative migration deduplication

    func testK2aMigrationRequiresUniquenessAcrossSQLiteAndJSONL() throws {
        let id = "aabbccdd-0000-0000-0000-000000000021"
        let store = try CursorStoreFixture.write(
            home: home, agentID: id, card: ["agentId": id], blobs: []
        )
        let legacyJSONL = try write(
            #"{"role":"assistant","message":{"content":[{"type":"text","text":"legacy jsonl"}]}}"# + "\n",
            ".cursor/projects/example/agent-transcripts/\(id)/\(id).jsonl"
        )
        let migrated = try card(id, store: "agent-host-daemon", overrides: [
            "origin": "migrated-from-renderer-cas"
        ])
        _ = try body(id, store: "agent-host-daemon", reply: "legacy jsonl")
        let discovered = desktop.discoverSessionFiles(homeDirectory: home.path)
        XCTAssertEqual(discovered.count, 3, "Both legacy formats present must keep all three rows (SQLite, JSONL, and host)")
        XCTAssertTrue(discovered.contains { SessionPathGuard.pathComponents($0) == SessionPathGuard.pathComponents(store) })
        XCTAssertTrue(discovered.contains { SessionPathGuard.pathComponents($0) == SessionPathGuard.pathComponents(legacyJSONL) })
        XCTAssertTrue(discovered.contains { SessionPathGuard.pathComponents($0) == SessionPathGuard.pathComponents(migrated) })
    }

    func testK2bMigrationKeepsBothRowsWhenLegacyGrowsAfterMigration() throws {
        let id = "aabbccdd-0000-0000-0000-000000000022"
        let legacyJSONL = try write(
            #"{"role":"assistant","message":{"content":[{"type":"text","text":"original legacy"}]}}"# + "\n",
            ".cursor/projects/example/agent-transcripts/\(id)/\(id).jsonl"
        )
        let migrated = try card(id, store: "agent-host-daemon", overrides: [
            "origin": "migrated-from-renderer-cas"
        ])
        let hostBody = try body(id, store: "agent-host-daemon", reply: "host export")
        // Simulate old client appending to legacy JSONL after host export was written.
        let futureDate = Date().addingTimeInterval(60)
        try (#"{"role":"assistant","message":{"content":[{"type":"text","text":"original legacy"}]}}"# + "\n"
            + #"{"role":"assistant","message":{"content":[{"type":"text","text":"appended after migration"}]}}"# + "\n")
            .write(to: legacyJSONL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: futureDate], ofItemAtPath: legacyJSONL.path)
        let discovered = desktop.discoverSessionFiles(homeDirectory: home.path)
        XCTAssertEqual(discovered.count, 2, "Legacy source newer than host body must keep both rows")
        XCTAssertTrue(FileManager.default.fileExists(atPath: hostBody.path))
        XCTAssertTrue(discovered.contains { SessionPathGuard.pathComponents($0) == SessionPathGuard.pathComponents(migrated) })
    }

    func testK2cMigrationRejectsEmptyLegacyJSONL() throws {
        let id = "aabbccdd-0000-0000-0000-000000000023"
        let emptyLegacy = try write(
            "",
            ".cursor/projects/example/agent-transcripts/\(id)/\(id).jsonl"
        )
        let migrated = try card(id, store: "agent-host-daemon", overrides: [
            "origin": "migrated-from-renderer-cas"
        ])
        let discovered = desktop.discoverSessionFiles(homeDirectory: home.path)
        XCTAssertEqual(discovered.count, 2, "An empty legacy JSONL must not pass migration verification")
        XCTAssertTrue(discovered.contains { SessionPathGuard.pathComponents($0) == SessionPathGuard.pathComponents(emptyLegacy) })
        XCTAssertTrue(discovered.contains { SessionPathGuard.pathComponents($0) == SessionPathGuard.pathComponents(migrated) })
    }

    func testK2dMigrationAllowsZeroByteWALAndRejectsNonEmptyWAL() throws {
        let zeroID = "aabbccdd-0000-0000-0000-000000000024"
        let blobID = CursorStoreFixture.BlobID(seed: 24)
        let zeroStore = try CursorStoreFixture.write(
            home: home,
            agentID: zeroID,
            card: ["agentId": zeroID, "latestRootBlobId": blobID.hex],
            blobs: [.init(id: blobID, message: CursorStoreFixture.assistantMessage("zerowalbody"))]
        )
        FileManager.default.createFile(atPath: zeroStore.path + "-wal", contents: Data())
        let zeroMigrated = try card(zeroID, store: "agent-host-daemon", overrides: [
            "origin": "migrated-from-renderer-cas"
        ])
        _ = try write(
            #"{"role":"assistant","message":{"content":[{"type":"text","text":"zerowalbody"}]}}"# + "\n",
            ".grok/agent-host-daemon/projects/sample/agent-transcripts/\(zeroID)/\(zeroID).jsonl"
        )

        let nonEmptyID = "aabbccdd-0000-0000-0000-000000000025"
        let nonEmptyBlob = CursorStoreFixture.BlobID(seed: 25)
        let nonEmptyStore = try CursorStoreFixture.write(
            home: home,
            agentID: nonEmptyID,
            card: ["agentId": nonEmptyID, "latestRootBlobId": nonEmptyBlob.hex],
            blobs: [.init(id: nonEmptyBlob, message: CursorStoreFixture.assistantMessage("nonemptywalbody"))]
        )
        FileManager.default.createFile(atPath: nonEmptyStore.path + "-wal", contents: Data(repeating: 0x01, count: 4096))
        let nonEmptyMigrated = try card(nonEmptyID, store: "agent-host-daemon", overrides: [
            "origin": "migrated-from-renderer-cas"
        ])
        _ = try write(
            #"{"role":"assistant","message":{"content":[{"type":"text","text":"nonemptywalbody"}]}}"# + "\n",
            ".grok/agent-host-daemon/projects/sample/agent-transcripts/\(nonEmptyID)/\(nonEmptyID).jsonl"
        )

        let discovered = desktop.discoverSessionFiles(homeDirectory: home.path)
        let paths = Set(discovered.map(SessionPathGuard.pathComponents))
        XCTAssertFalse(paths.contains(SessionPathGuard.pathComponents(zeroStore)), "0-byte -wal allows safe read and content verification")
        XCTAssertTrue(paths.contains(SessionPathGuard.pathComponents(zeroMigrated)))
        XCTAssertEqual(try desktop.parseTranscript(fileURL: zeroMigrated).messages.map(\.text), ["zerowalbody"])

        XCTAssertTrue(paths.contains(SessionPathGuard.pathComponents(nonEmptyStore)), "Non-empty -wal prevents safe read and keeps legacy row")
        XCTAssertTrue(paths.contains(SessionPathGuard.pathComponents(nonEmptyMigrated)))
    }

    // MARK: - K3: Indexed card identity mismatch vs transient unreadable

    func testK3IndexedCardIdentityMismatchClearsRowWhileTransientUnreadableKeepsIt() async throws {
        let meta = try card("k3-session", store: "agent-host")
        _ = try body("k3-session", store: "agent-host", reply: "k3indexedtoken")
        let service = try index()
        await service.refreshIndex()
        let initialSummaries = try await service.allSummaries()
        XCTAssertEqual(initialSummaries.map(\.sessionID), ["k3-session"])
        let initialHits = try await service.search("k3indexedtoken")
        XCTAssertEqual(initialHits.count, 1)

        // Transient mid-write: truncated JSON must preserve the indexed row and FTS excerpts.
        try #"{"schemaVersion": 1, "sessionId":"#.write(to: meta, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(10)], ofItemAtPath: meta.path)
        await service.refreshIndex()
        let duringWriteSummaries = try await service.allSummaries()
        XCTAssertEqual(duringWriteSummaries.map(\.sessionID), ["k3-session"])
        let duringWriteHits = try await service.search("k3indexedtoken")
        XCTAssertEqual(duringWriteHits.count, 1)

        // Persistent identity mismatch: valid JSON with wrong sessionId must clear summary and FTS excerpts.
        _ = try card("k3-session", store: "agent-host", overrides: ["sessionId": "k3-other-id"])
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(20)], ofItemAtPath: meta.path)
        await service.refreshIndex()
        let afterMismatchSummaries = try await service.allSummaries()
        XCTAssertTrue(afterMismatchSummaries.isEmpty, "Mismatched card must be removed from index")
        let afterMismatchHits = try await service.search("k3indexedtoken")
        XCTAssertTrue(afterMismatchHits.isEmpty, "FTS excerpts for mismatched card must be removed")
    }

    // MARK: - K4: System-injected user lines

    func testK4InjectedContextLinesClassifiedAsSystemAndExcludedFromUserSearch() async throws {
        let meta = try card("k4-injected", store: "agent-host")
        let transcript = """
        {"role":"user","message":{"content":[{"type":"text","text":"<available_subagent_types>subagent_alpha_token</available_subagent_types>\\n<available_subagent_models>model_beta_token</available_subagent_models>\\n<dynamic_tools>dyn_tool_gamma_token</dynamic_tools>"}]}}
        {"role":"user","message":{"content":[{"type":"text","text":"<mcp_meta_tools>mcp_delta_token</mcp_meta_tools>"}]}}
        {"role":"user","message":{"content":[{"type":"text","text":"<manually_attached_skills>skill_epsilon_token</manually_attached_skills>\\n<timestamp>Tuesday, Aug 18, 2026, 5:39 PM (UTC+8)</timestamp>\\n<user_query>\\nreal_query_zeta_token\\n</user_query>"}]}}
        {"role":"user","message":{"content":[{"type":"text","text":"plain_user_eta_token with <dynamic_tools> mention"}]}}
        {"role":"assistant","message":{"content":[{"type":"text","text":"assistant_theta_token"}]}}

        """
        _ = try write(
            transcript,
            ".grok/agent-host/projects/sample/agent-transcripts/k4-injected/k4-injected.jsonl"
        )
        let doc = try cli.parseTranscript(fileURL: meta, range: nil)
        XCTAssertEqual(doc.messages.map(\.role), [.system, .system, .user, .user, .assistant])
        XCTAssertEqual(doc.messages[2].text, "real_query_zeta_token")
        XCTAssertEqual(doc.messages[3].text, "plain_user_eta_token with <dynamic_tools> mention")

        let service = try index()
        await service.refreshIndex()
        let userHitsForInjected = try await service.search("dyn_tool_gamma_token", scopes: [.user])
        XCTAssertTrue(userHitsForInjected.isEmpty, "Injected tags must not appear in user-scoped search")
        let defaultHitsForMcp = try await service.search("mcp_delta_token", scopes: SessionSearchScope.defaultScopes)
        XCTAssertTrue(defaultHitsForMcp.isEmpty, "Injected tags must not appear in default search scopes")
        let systemHits = try await service.search("dyn_tool_gamma_token", scopes: [.system])
        XCTAssertEqual(systemHits.count, 1)
        let queryHits = try await service.search("real_query_zeta_token", scopes: [.user])
        XCTAssertEqual(queryHits.count, 1)
        let plainHits = try await service.search("plain_user_eta_token", scopes: [.user])
        XCTAssertEqual(plainHits.count, 1)
    }

    // MARK: - K5: Fingerprint semantics & bounded scan

    func testK5FingerprintUsesMaxMtimeAndDistinguishesBodySourceAndMetaOnlyEdits() async throws {
        let meta = try card("k5-fp", store: "agent-host", overrides: ["title": "Title AAAA"])
        let bodyA = try body("k5-fp", store: "agent-host", reply: "same reply")
        let cardTime = Date(timeIntervalSince1970: 1_700_000_100)
        let bodyTime = Date(timeIntervalSince1970: 1_700_000_200)
        try FileManager.default.setAttributes([.modificationDate: cardTime], ofItemAtPath: meta.path)
        try FileManager.default.setAttributes([.modificationDate: bodyTime], ofItemAtPath: bodyA.path)

        let fp1 = try XCTUnwrap(cli.changeFingerprint(fileURL: meta))
        let bodyStat = try SessionChangeFingerprint.statFingerprint(bodyA.path).get()
        XCTAssertEqual(fp1.mtimeNanos, bodyStat.mtimeNanos, "mtimeNanos must be max(card, body), not their sum")

        let service = try index()
        await service.refreshIndex()
        let beforeTitle = try await service.summary(provider: .grok, sessionID: "k5-fp")?.title
        XCTAssertEqual(beforeTitle, "Title AAAA")

        // Edit only meta.json with identical byte length and mtime still earlier than bodyTime.
        _ = try card("k5-fp", store: "agent-host", overrides: ["title": "Title BBBB"])
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_700_000_150)],
            ofItemAtPath: meta.path
        )
        let fpAfterMetaEdit = try XCTUnwrap(cli.changeFingerprint(fileURL: meta))
        XCTAssertNotEqual(fp1, fpAfterMetaEdit, "Meta-only edit with same size and mtime < body mtime must move fingerprint")
        await service.refreshIndex()
        let afterTitle = try await service.summary(provider: .grok, sessionID: "k5-fp")?.title
        XCTAssertEqual(afterTitle, "Title BBBB")

        // Move body to a different project path with identical size and identical mtime.
        let bodyContent = try Data(contentsOf: bodyA)
        try FileManager.default.removeItem(at: bodyA)
        let bodyB = home.appendingPathComponent(".grok/agent-host/projects/other/agent-transcripts/k5-fp/k5-fp.jsonl")
        try FileManager.default.createDirectory(at: bodyB.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bodyContent.write(to: bodyB)
        try FileManager.default.setAttributes([.modificationDate: bodyTime], ofItemAtPath: bodyB.path)

        let fpAfterSourceSwitch = try XCTUnwrap(cli.changeFingerprint(fileURL: meta))
        XCTAssertNotEqual(fpAfterMetaEdit, fpAfterSourceSwitch, "Switching body source with identical size and mtime must change fingerprint")
    }

    func testK5BoundedScanScale1000Sessions200Projects() async throws {
        let projectCount = 200
        let sessionCount = 1_000
        let fm = FileManager.default
        let metaBytes = try JSONSerialization.data(withJSONObject: [
            "schemaVersion": 1, "sessionId": "PLACEHOLDER", "origin": "host-native",
            "createdAtMs": 1_700_000_000_000, "updatedAtMs": 1_700_000_123_456,
            "title": "Scale fixture", "isArchived": false,
            "workspacePaths": ["/Users/example/project"],
            "latestRootBlobIdHex": String(repeating: "ab", count: 32)
        ])
        let metaTemplate = String(decoding: metaBytes, as: UTF8.self)
        let bodyData = Data(
            (#"{"role":"user","message":{"content":[{"type":"text","text":"hi"}]}}"# + "\n").utf8
        )

        let cliSessions = home.appendingPathComponent(".grok/agent-host/sessions", isDirectory: true)
        let cliProjects = home.appendingPathComponent(".grok/agent-host/projects", isDirectory: true)
        try fm.createDirectory(at: cliSessions, withIntermediateDirectories: true)
        for p in 0..<projectCount {
            let dir = cliProjects.appendingPathComponent("proj-\(p)/agent-transcripts", isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        for i in 0..<sessionCount {
            let id = String(format: "scale-%04d", i)
            let sDir = cliSessions.appendingPathComponent(id, isDirectory: true)
            try fm.createDirectory(at: sDir, withIntermediateDirectories: true)
            try Data(metaTemplate.replacingOccurrences(of: "PLACEHOLDER", with: id).utf8)
                .write(to: sDir.appendingPathComponent("meta.json"))
            let p = i % projectCount
            let tDir = cliProjects.appendingPathComponent("proj-\(p)/agent-transcripts/\(id)", isDirectory: true)
            try fm.createDirectory(at: tDir, withIntermediateDirectories: true)
            try bodyData.write(to: tDir.appendingPathComponent("\(id).jsonl"))
        }

        let service = try index()
        await service.refreshIndex()
        let count = try await service.allSummaries().count
        XCTAssertEqual(count, sessionCount)

        // Second refresh with no changes must enumerate directories once per
        // root/project (O(projects)), never O(sessions * projects).
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func increment() { lock.lock(); value += 1; lock.unlock() }
            var current: Int { lock.lock(); defer { lock.unlock() }; return value }
        }
        let dirEnumerations = Counter()
        let start = ContinuousClock.now
        let refresh = await GrokHostSessionReader.withDirectoryEnumerationObserver({ dirEnumerations.increment() }) {
            await service.refreshIndexFully()
        }
        let elapsed = ContinuousClock.now - start

        XCTAssertEqual(refresh.changed, 0, "No-change refresh must not re-parse unchanged sessions")
        XCTAssertEqual(refresh.written, 0)
        // Expected: 1 (sessions/) + 1 (projects/) + 200 (proj-*/agent-transcripts/) = 202.
        // Without single-pass mapping this would exceed 200,000.
        XCTAssertLessThan(
            dirEnumerations.current, 500,
            "Expected O(projects) directory enumerations, got \(dirEnumerations.current)"
        )
        XCTAssertLessThan(elapsed, .seconds(5), "No-change refresh over 1000 sessions / 200 projects took \(elapsed)")
    }

    // MARK: - K6: Public transcript path & per-session deletability

    func testK6PublicTranscriptPathAndDeletabilityAPIs() throws {
        let cliMeta = try card("k6-cli", store: "agent-host")
        let cliBody = try body("k6-cli", store: "agent-host")
        let cliNoBodyMeta = try card("k6-cli-empty", store: "agent-host")
        let desktopMeta = try card("k6-desktop", store: "agent-host-daemon")
        let desktopBody = try body("k6-desktop", store: "agent-host-daemon")

        let legacyID = "k6-legacy-cli"
        let legacySummary = try write(
            #"{"id":"\#(legacyID)","title":"Legacy CLI"}"#,
            ".grok/sessions/%2FUsers%2Fexample/\(legacyID)/summary.json"
        )
        let legacyHistory = try write(
            #"{"type":"user","content":"hello"}"# + "\n",
            ".grok/sessions/%2FUsers%2Fexample/\(legacyID)/chat_history.jsonl"
        )

        let migratedID = "aabbccdd-0000-0000-0000-000000000060"
        let migratedStore = try CursorStoreFixture.write(
            home: home, agentID: migratedID, card: ["agentId": migratedID], blobs: []
        )
        let migratedMeta = try card(migratedID, store: "agent-host-daemon", overrides: [
            "origin": "migrated-from-renderer-cas"
        ])

        let registry = SessionProviderRegistry(adapters: [cli, desktop])
        let cliSum = try cli.extractMetadata(fileURL: cliMeta)
        let cliNoBodySum = try cli.extractMetadata(fileURL: cliNoBodyMeta)
        let legacySum = try cli.extractMetadata(fileURL: legacySummary)
        let desktopSum = try desktop.extractMetadata(fileURL: desktopMeta)
        let migratedSum = try desktop.extractMetadata(fileURL: migratedMeta)

        XCTAssertFalse(cliSum.supportsDeletion, "Grok host CLI session must report supportsDeletion == false")
        XCTAssertFalse(registry.supportsDeletion(for: cliSum))
        XCTAssertTrue(legacySum.supportsDeletion, "Legacy Grok CLI session must report supportsDeletion == true")
        XCTAssertTrue(registry.supportsDeletion(for: legacySum))
        XCTAssertFalse(desktopSum.supportsDeletion)
        XCTAssertFalse(registry.supportsDeletion(for: desktopSum))

        XCTAssertEqual(
            registry.transcriptFileURL(for: cliSum).map(SessionPathGuard.pathComponents),
            SessionPathGuard.pathComponents(cliBody)
        )
        XCTAssertNil(registry.transcriptFileURL(for: cliNoBodySum))
        XCTAssertEqual(
            registry.transcriptFileURL(for: legacySum).map(SessionPathGuard.pathComponents),
            SessionPathGuard.pathComponents(legacyHistory)
        )
        XCTAssertEqual(
            registry.transcriptFileURL(for: desktopSum).map(SessionPathGuard.pathComponents),
            SessionPathGuard.pathComponents(desktopBody)
        )
        XCTAssertEqual(
            registry.transcriptFileURL(for: migratedSum).map(SessionPathGuard.pathComponents),
            SessionPathGuard.pathComponents(migratedStore)
        )
    }

    // MARK: - K7: Additional edge-case coverage

    func testK7OversizedMetadataRejected() throws {
        let padding = String(repeating: "a", count: 70 * 1024)
        let meta = try card("k7-huge-meta", store: "agent-host", overrides: ["title": padding])
        XCTAssertThrowsError(try cli.extractMetadata(fileURL: meta)) { error in
            if case SessionParseError.invalidFormat = error { return }
            XCTFail("Expected invalidFormat for >64 KiB meta.json, got \(error)")
        }
        XCTAssertTrue(cli.discoverSessions(homeDirectory: home.path).isEmpty)
    }

    func testK7SameIDLegacyAndHostGrokCLICoexist() async throws {
        let id = "k7-shared-cli-id"
        let legacySummary = try write(
            #"{"id":"\#(id)","title":"Old CLI"}"#,
            ".grok/sessions/%2FUsers%2Fexample/\(id)/summary.json"
        )
        let legacyHistory = try write(
            #"{"type":"user","content":"legacycliunique"}"# + "\n",
            ".grok/sessions/%2FUsers%2Fexample/\(id)/chat_history.jsonl"
        )
        let hostMeta = try card(id, store: "agent-host", overrides: ["title": "New Host CLI"])
        let hostBody = try body(id, store: "agent-host", reply: "hostcliunique")

        let discovered = cli.discoverSessionFiles(homeDirectory: home.path)
        XCTAssertEqual(discovered.count, 2)
        let service = try index()
        await service.refreshIndex()
        let summaries = try await service.allSummaries()
        XCTAssertEqual(summaries.count, 2)
        let legacyRow = try XCTUnwrap(summaries.first {
            SessionPathGuard.pathComponents(URL(fileURLWithPath: $0.sourcePath))
                == SessionPathGuard.pathComponents(legacySummary)
        })
        let hostRow = try XCTUnwrap(summaries.first {
            SessionPathGuard.pathComponents(URL(fileURLWithPath: $0.sourcePath))
                == SessionPathGuard.pathComponents(hostMeta)
        })
        XCTAssertTrue(legacyRow.supportsDeletion)
        XCTAssertFalse(hostRow.supportsDeletion)
        XCTAssertEqual(
            cli.transcriptFileURL(for: legacyRow).map(SessionPathGuard.pathComponents),
            SessionPathGuard.pathComponents(legacyHistory)
        )
        XCTAssertEqual(
            cli.transcriptFileURL(for: hostRow).map(SessionPathGuard.pathComponents),
            SessionPathGuard.pathComponents(hostBody)
        )
        let legacyHits = try await service.search("legacycliunique")
        let hostHits = try await service.search("hostcliunique")
        XCTAssertEqual(
            legacyHits.map { SessionPathGuard.pathComponents(URL(fileURLWithPath: $0.summary.sourcePath)) },
            [SessionPathGuard.pathComponents(legacySummary)]
        )
        XCTAssertEqual(
            hostHits.map { SessionPathGuard.pathComponents(URL(fileURLWithPath: $0.summary.sourcePath)) },
            [SessionPathGuard.pathComponents(hostMeta)]
        )
    }

    func testK7SymlinksRefusedAtEveryLayer() throws {
        // Build a real external mirror so every symlink resolves to valid data if followed.
        let external = home.appendingPathComponent("external-mirror", isDirectory: true)
        let realMeta = external.appendingPathComponent(".grok/agent-host/sessions/sym-id/meta.json")
        let realBody = external.appendingPathComponent(".grok/agent-host/projects/proj/agent-transcripts/sym-id/sym-id.jsonl")
        try FileManager.default.createDirectory(at: realMeta.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: realBody.deletingLastPathComponent(), withIntermediateDirectories: true)
        let metaData = try JSONSerialization.data(withJSONObject: [
            "schemaVersion": 1, "sessionId": "sym-id", "origin": "host-native",
            "createdAtMs": 1_700_000_000_000, "updatedAtMs": 1_700_000_123_456,
            "title": "External", "isArchived": false,
            "workspacePaths": ["/Users/example/project"],
            "latestRootBlobIdHex": String(repeating: "ab", count: 32)
        ])
        try metaData.write(to: realMeta)
        try (#"{"role":"user","message":{"content":[{"type":"text","text":"external secret"}]}}"# + "\n")
            .write(to: realBody, atomically: true, encoding: .utf8)

        let metaLayers = [
            ".grok",
            ".grok/agent-host",
            ".grok/agent-host/sessions",
            ".grok/agent-host/sessions/sym-id",
            ".grok/agent-host/sessions/sym-id/meta.json",
        ]
        for (idx, rel) in metaLayers.enumerated() {
            let sandbox = home.appendingPathComponent("sym-meta-\(idx)", isDirectory: true)
            let linkURL = sandbox.appendingPathComponent(rel)
            let targetURL = external.appendingPathComponent(rel)
            try FileManager.default.createDirectory(at: linkURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: targetURL)
            XCTAssertTrue(cli.discoverSessionFiles(homeDirectory: sandbox.path).isEmpty, "Meta symlink at layer \(rel) must be refused")
            let candidateMeta = sandbox.appendingPathComponent(".grok/agent-host/sessions/sym-id/meta.json")
            XCTAssertThrowsError(try cli.extractMetadata(fileURL: candidateMeta), "extractMetadata must refuse symlink at layer \(rel)")
        }

        let bodyLayers = [
            ".grok/agent-host/projects",
            ".grok/agent-host/projects/proj",
            ".grok/agent-host/projects/proj/agent-transcripts",
            ".grok/agent-host/projects/proj/agent-transcripts/sym-id",
            ".grok/agent-host/projects/proj/agent-transcripts/sym-id/sym-id.jsonl",
        ]
        for (idx, rel) in bodyLayers.enumerated() {
            let sandbox = home.appendingPathComponent("sym-body-\(idx)", isDirectory: true)
            let localMeta = sandbox.appendingPathComponent(".grok/agent-host/sessions/sym-id/meta.json")
            try FileManager.default.createDirectory(at: localMeta.deletingLastPathComponent(), withIntermediateDirectories: true)
            try metaData.write(to: localMeta)
            let linkURL = sandbox.appendingPathComponent(rel)
            let targetURL = external.appendingPathComponent(rel)
            try FileManager.default.createDirectory(at: linkURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: targetURL)
            XCTAssertTrue(try cli.parseTranscript(fileURL: localMeta).messages.isEmpty, "Body symlink at layer \(rel) must be refused")
        }
    }

    // MARK: - R1: Preserve non-host invalidFormat rows (no K3 regression)

    func testR1TransientInvalidLegacyCursorJSONLPreservesIndexedRowAndFTS() async throws {
        let id = "aabbccdd-0000-0000-0000-000000000091"
        let legacyJSONL = try write(
            #"{"role":"user","message":{"content":[{"type":"text","text":"r1legacyquestion"}]}}"# + "\n"
                + #"{"role":"assistant","message":{"content":[{"type":"text","text":"r1legacyanswer"}]}}"# + "\n",
            ".cursor/projects/example/agent-transcripts/\(id)/\(id).jsonl"
        )
        let service = try index()
        await service.refreshIndex()
        let beforeSummaries = try await service.allSummaries()
        XCTAssertEqual(beforeSummaries.map(\.sessionID), [id])
        let beforeHits = try await service.search("r1legacyanswer")
        XCTAssertEqual(beforeHits.count, 1)

        // Simulate legacy Cursor JSONL mid-rewrite with non-empty unparseable bytes
        // (triggers SessionParseError.invalidFormat in CursorAgentTranscript.summary).
        try "not valid json lines during rewrite\n".write(to: legacyJSONL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(15)],
            ofItemAtPath: legacyJSONL.path
        )
        await service.refreshIndex()

        let afterSummaries = try await service.allSummaries()
        XCTAssertEqual(afterSummaries.map(\.sessionID), [id], "Transiently invalid legacy Cursor JSONL must keep its indexed row")
        let afterHits = try await service.search("r1legacyanswer")
        XCTAssertEqual(afterHits.count, 1, "Transiently invalid legacy Cursor JSONL must keep its FTS excerpts")

        // A host card with invalidFormat NOT caused by sessionId mismatch (e.g. schemaVersion 2)
        // must also preserve its previously indexed row.
        let hostMeta = try card("r1-host-schema", store: "agent-host")
        _ = try body("r1-host-schema", store: "agent-host", reply: "r1hosttoken")
        await service.refreshIndex()
        let hostHitsBefore = try await service.search("r1hosttoken")
        XCTAssertEqual(hostHitsBefore.count, 1)

        _ = try card("r1-host-schema", store: "agent-host", overrides: ["schemaVersion": 2])
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(25)],
            ofItemAtPath: hostMeta.path
        )
        await service.refreshIndex()
        let hostSummaryAfter = try await service.summary(provider: .grok, sessionID: "r1-host-schema")
        XCTAssertNotNil(hostSummaryAfter, "Host card with non-mismatch invalidFormat must keep its indexed row")
        let hostHitsAfter = try await service.search("r1hosttoken")
        XCTAssertEqual(hostHitsAfter.count, 1)
    }

    // MARK: - R2: Unknown totalMessageCount, truncated index cursor, bounded legacy fallback

    func testR2UnknownTotalMessageCountOnEarlyStopAndBudgetTruncation() throws {
        let meta = try card("r2-paged", store: "agent-host")
        var lines: [String] = []
        for i in 0..<30 {
            lines.append(#"{"role":"user","message":{"content":[{"type":"text","text":"r2 question \#(i)"}]}}"#)
        }
        _ = try write(
            lines.joined(separator: "\n") + "\n",
            ".grok/agent-host/projects/sample/agent-transcripts/r2-paged/r2-paged.jsonl"
        )
        let page = try cli.parseTranscript(fileURL: meta, range: 0..<2)
        XCTAssertEqual(page.messages.map(\.text), ["r2 question 0", "r2 question 1"])
        XCTAssertTrue(page.truncated)
        XCTAssertEqual(
            page.totalMessageCount,
            SessionSummary.unknownMessageCount,
            "Early-stop paging must report unknown totalMessageCount (-1), not scanned count"
        )

        let oversizedMeta = try card("r2-oversized", store: "agent-host")
        let hugePayload = String(repeating: "x", count: 2_200_000)
        _ = try write(
            #"{"role":"user","message":{"content":[{"type":"text","text":"before"}]}}"# + "\n"
                + #"{"role":"assistant","message":{"content":[{"type":"text","text":"\#(hugePayload)"}]}}"# + "\n"
                + #"{"role":"assistant","message":{"content":[{"type":"text","text":"after"}]}}"# + "\n",
            ".grok/agent-host/projects/sample/agent-transcripts/r2-oversized/r2-oversized.jsonl"
        )
        let oversized = try cli.parseTranscript(fileURL: oversizedMeta, range: nil)
        XCTAssertTrue(oversized.truncated)
        XCTAssertEqual(
            oversized.totalMessageCount,
            SessionSummary.unknownMessageCount,
            "Budget/oversized-line truncation must report unknown totalMessageCount (-1)"
        )
    }

    func testR2TruncatedTranscriptMarksCursorRequiresFullRefresh() async throws {
        let meta = try card("r2-index-trunc", store: "agent-host")
        let hugePayload = String(repeating: "z", count: 2_200_000)
        _ = try write(
            #"{"role":"user","message":{"content":[{"type":"text","text":"r2truncbegin"}]}}"# + "\n"
                + #"{"role":"assistant","message":{"content":[{"type":"text","text":"\#(hugePayload)"}]}}"# + "\n",
            ".grok/agent-host/projects/sample/agent-transcripts/r2-index-trunc/r2-index-trunc.jsonl"
        )
        let store = try SessionIndexStore(url: home.appendingPathComponent("r2-index.sqlite"))
        let service = SessionIndexService(
            homeDirectory: home.path,
            store: store,
            registry: SessionProviderRegistry(adapters: [cli, desktop]),
            bodyIndexing: { true }
        )
        await service.refreshIndex()
        let cursor = try await store.fileCursor(pathHash: SessionIndexService.pathHash(meta.path))
        XCTAssertEqual(
            cursor?.requiresFullRefresh, true,
            "Truncated transcript must be recorded as partial/requiring full refresh"
        )
        let secondFull = await service.refreshIndexFully()
        XCTAssertEqual(
            secondFull.changed, 1,
            "A full refresh must revisit a truncated transcript instead of treating its fingerprint as complete"
        )
    }

    func testR2DesktopFallbackToLegacyJSONLUsesBoundedPagingAndLimits() throws {
        let id = "aabbccdd-0000-0000-0000-000000000092"
        let meta = try card(id, store: "agent-host-daemon", overrides: [
            "origin": "migrated-from-renderer-cas"
        ])
        var lines: [String] = []
        for i in 0..<30 {
            lines.append(#"{"role":"user","message":{"content":[{"type":"text","text":"legacy paged \#(i)"}]}}"#)
        }
        _ = try write(
            lines.joined(separator: "\n") + "\n",
            ".cursor/projects/example/agent-transcripts/\(id)/\(id).jsonl"
        )
        let page = try desktop.parseTranscript(fileURL: meta, range: 0..<2)
        XCTAssertEqual(page.messages.map(\.text), ["legacy paged 0", "legacy paged 1"])
        XCTAssertTrue(page.truncated)
        XCTAssertEqual(
            page.totalMessageCount,
            SessionSummary.unknownMessageCount,
            "Desktop card fallback to legacy JSONL must use bounded early-stop paging"
        )
    }

    // MARK: - R3: Content-verified migration & 3-way coexistence

    func testR3ContentVerifiedMigrationRulesAndThreeWayCoexistence() throws {
        // (a) Both SQLite + JSONL + migrated host card with matching host body -> all 3 rows kept!
        let dualID = "aabbccdd-0000-0000-0000-000000000093"
        let dualBlob = CursorStoreFixture.BlobID(seed: 93)
        let dualStore = try CursorStoreFixture.write(
            home: home,
            agentID: dualID,
            card: ["agentId": dualID, "latestRootBlobId": dualBlob.hex],
            blobs: [.init(id: dualBlob, message: CursorStoreFixture.assistantMessage("dual answer"))]
        )
        let dualJSONL = try write(
            #"{"role":"assistant","message":{"content":[{"type":"text","text":"dual answer"}]}}"# + "\n",
            ".cursor/projects/example/agent-transcripts/\(dualID)/\(dualID).jsonl"
        )
        let dualMeta = try card(dualID, store: "agent-host-daemon", overrides: [
            "origin": "migrated-from-renderer-cas"
        ])
        _ = try body(dualID, store: "agent-host-daemon", reply: "dual answer")

        // (b) Migrated host card WITHOUT host body -> both legacy and host kept.
        let noBodyID = "aabbccdd-0000-0000-0000-000000000094"
        let noBodyLegacy = try write(
            #"{"role":"user","message":{"content":[{"type":"text","text":"q1"}]}}"# + "\n"
                + #"{"role":"assistant","message":{"content":[{"type":"text","text":"a1"}]}}"# + "\n",
            ".cursor/projects/example/agent-transcripts/\(noBodyID)/\(noBodyID).jsonl"
        )
        let noBodyMeta = try card(noBodyID, store: "agent-host-daemon", overrides: [
            "origin": "migrated-from-renderer-cas"
        ])

        // (c) Host body covers legacy content even when legacy mtime is NEWER than host body -> host replaces legacy.
        let coveredID = "aabbccdd-0000-0000-0000-000000000095"
        let coveredLegacy = try write(
            #"{"role":"user","message":{"content":[{"type":"text","text":"covered q"}]}}"# + "\n"
                + #"{"role":"assistant","message":{"content":[{"type":"text","text":"covered a"}]}}"# + "\n",
            ".cursor/projects/example/agent-transcripts/\(coveredID)/\(coveredID).jsonl"
        )
        let coveredMeta = try card(coveredID, store: "agent-host-daemon", overrides: [
            "origin": "migrated-from-renderer-cas"
        ])
        let coveredHostBody = try write(
            #"{"role":"user","message":{"content":[{"type":"text","text":"covered q"}]}}"# + "\n"
                + #"{"role":"assistant","message":{"content":[{"type":"text","text":"covered a"}]}}"# + "\n"
                + #"{"role":"user","message":{"content":[{"type":"text","text":"follow up"}]}}"# + "\n",
            ".grok/agent-host-daemon/projects/sample/agent-transcripts/\(coveredID)/\(coveredID).jsonl"
        )
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(120)],
            ofItemAtPath: coveredLegacy.path
        )
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-120)],
            ofItemAtPath: coveredHostBody.path
        )

        // (d) Host body does NOT cover legacy's last user/assistant even when host mtime is NEWER -> both kept.
        let uncoveredID = "aabbccdd-0000-0000-0000-000000000096"
        let uncoveredLegacy = try write(
            #"{"role":"user","message":{"content":[{"type":"text","text":"u1"}]}}"# + "\n"
                + #"{"role":"assistant","message":{"content":[{"type":"text","text":"a1"}]}}"# + "\n"
                + #"{"role":"user","message":{"content":[{"type":"text","text":"u2"}]}}"# + "\n"
                + #"{"role":"assistant","message":{"content":[{"type":"text","text":"a2"}]}}"# + "\n",
            ".cursor/projects/example/agent-transcripts/\(uncoveredID)/\(uncoveredID).jsonl"
        )
        let uncoveredMeta = try card(uncoveredID, store: "agent-host-daemon", overrides: [
            "origin": "migrated-from-renderer-cas"
        ])
        let uncoveredHostBody = try write(
            #"{"role":"user","message":{"content":[{"type":"text","text":"u1"}]}}"# + "\n"
                + #"{"role":"assistant","message":{"content":[{"type":"text","text":"a1"}]}}"# + "\n"
                + #"{"role":"assistant","message":{"content":[{"type":"text","text":"a2"}]}}"# + "\n"
                + #"{"role":"user","message":{"content":[{"type":"text","text":"u2"}]}}"# + "\n",
            ".grok/agent-host-daemon/projects/sample/agent-transcripts/\(uncoveredID)/\(uncoveredID).jsonl"
        )
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-120)],
            ofItemAtPath: uncoveredLegacy.path
        )
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(120)],
            ofItemAtPath: uncoveredHostBody.path
        )

        let discovered = desktop.discoverSessionFiles(homeDirectory: home.path)
        let discoveredPaths = Set(discovered.map(SessionPathGuard.pathComponents))

        // (a) All 3 rows present!
        XCTAssertTrue(discoveredPaths.contains(SessionPathGuard.pathComponents(dualStore)))
        XCTAssertTrue(discoveredPaths.contains(SessionPathGuard.pathComponents(dualJSONL)))
        XCTAssertTrue(discoveredPaths.contains(SessionPathGuard.pathComponents(dualMeta)))

        // (b) Both rows present when no host body.
        XCTAssertTrue(discoveredPaths.contains(SessionPathGuard.pathComponents(noBodyLegacy)))
        XCTAssertTrue(discoveredPaths.contains(SessionPathGuard.pathComponents(noBodyMeta)))

        // (c) Covered -> legacy suppressed, host kept (regardless of mtime).
        XCTAssertFalse(discoveredPaths.contains(SessionPathGuard.pathComponents(coveredLegacy)))
        XCTAssertTrue(discoveredPaths.contains(SessionPathGuard.pathComponents(coveredMeta)))

        // (d) Wrong order -> unverified -> both kept (regardless of mtime).
        XCTAssertTrue(discoveredPaths.contains(SessionPathGuard.pathComponents(uncoveredLegacy)))
        XCTAssertTrue(discoveredPaths.contains(SessionPathGuard.pathComponents(uncoveredMeta)))
    }

    // MARK: - R4: Reuse scan maps in migration pruning & candidate refresh

    func testR4DiscoveryTruncationFlagAndStreamingCap() throws {
        for i in 0..<4 {
            _ = try card("cap-sess-\(i)", store: "agent-host")
            _ = try write(
                #"{"role":"user","message":{"content":[{"type":"text","text":"hi \#(i)"}]}}"# + "\n",
                ".grok/agent-host/projects/proj-\(i)/agent-transcripts/cap-sess-\(i)/cap-sess-\(i).jsonl"
            )
        }
        let sessionCap = GrokHostSessionReader.discover(home: home, store: .cli, maxSessions: 2)
        XCTAssertEqual(sessionCap.files.count, 2)
        XCTAssertTrue(sessionCap.truncated, "Hitting maxSessions must set truncated = true")

        let sessionNoCap = GrokHostSessionReader.discover(home: home, store: .cli, maxSessions: 10)
        XCTAssertEqual(sessionNoCap.files.count, 4)
        XCTAssertFalse(sessionNoCap.truncated)

        let projectCapMap = GrokHostSessionReader.buildTranscriptMap(home: home, store: .cli, maxProjects: 2, maxSessions: 10)
        XCTAssertTrue(projectCapMap.truncated, "Hitting maxProjects must set TranscriptMap.truncated = true")

        let transcriptSessionCapMap = GrokHostSessionReader.buildTranscriptMap(home: home, store: .cli, maxProjects: 10, maxSessions: 2)
        XCTAssertTrue(transcriptSessionCapMap.truncated, "Hitting maxSessions in transcript map must set truncated = true")

        let cursorDiscovered = desktop.discoverSessionFiles(
            homeDirectory: home.path,
            transcriptMap: projectCapMap,
            maxProjects: 10,
            maxSessions: 10
        )
        XCTAssertTrue(cursorDiscovered.truncated, "Truncated transcript map must propagate to discovery result")
    }

    func testR4ScaleMigrationPruningAndCandidateRefreshReuseScanMaps() async throws {
        let projectCount = 20
        let migratedCount = 100
        let fm = FileManager.default

        let desktopProjects = home.appendingPathComponent(".grok/agent-host-daemon/projects", isDirectory: true)
        for p in 0..<projectCount {
            try fm.createDirectory(
                at: desktopProjects.appendingPathComponent("proj-\(p)/agent-transcripts", isDirectory: true),
                withIntermediateDirectories: true
            )
        }

        // Index 100 legacy JSONL Cursor sessions first.
        var migratedIDs: [String] = []
        for i in 0..<migratedCount {
            let id = String(format: "aabbccdd-0000-0000-0000-%012d", i + 1)
            migratedIDs.append(id)
            _ = try write(
                #"{"role":"user","message":{"content":[{"type":"text","text":"q-\#(i)"}]}}"# + "\n"
                    + #"{"role":"assistant","message":{"content":[{"type":"text","text":"a-\#(i)"}]}}"# + "\n",
                ".cursor/projects/legacy-proj/agent-transcripts/\(id)/\(id).jsonl"
            )
        }

        let service = try index()
        await service.refreshIndex()
        let beforeCount = try await service.allSummaries().count
        XCTAssertEqual(beforeCount, migratedCount)

        // Now add migrated desktop host cards + matching host bodies.
        var candidates: [SessionIndexCandidate] = []
        for (i, id) in migratedIDs.enumerated() {
            let meta = try card(id, store: "agent-host-daemon", overrides: [
                "origin": "migrated-from-renderer-cas"
            ])
            candidates.append(SessionIndexCandidate(provider: .cursor, url: meta))
            let p = i % projectCount
            _ = try write(
                #"{"role":"user","message":{"content":[{"type":"text","text":"q-\#(i)"}]}}"# + "\n"
                    + #"{"role":"assistant","message":{"content":[{"type":"text","text":"a-\#(i)"}]}}"# + "\n",
                ".grok/agent-host-daemon/projects/proj-\(p)/agent-transcripts/\(id)/\(id).jsonl"
            )
        }

        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func increment() { lock.lock(); value += 1; lock.unlock() }
            var current: Int { lock.lock(); defer { lock.unlock() }; return value }
        }

        // Path 1: Migration pruning during full refresh must reuse the round's scan map.
        // Expected enumerations: 1 (sessions/) + 1 (projects/) + 20 (agent-transcripts/) = 22.
        // Without reuse, pruning 100 rows would re-enumerate >300 times.
        let pruneEnumerations = Counter()
        let pruneRefresh = await GrokHostSessionReader.withDirectoryEnumerationObserver({ pruneEnumerations.increment() }) {
            await service.refreshIndexFully()
        }
        XCTAssertEqual(pruneRefresh.pruned, migratedCount)
        XCTAssertFalse(pruneRefresh.discoveryTruncated)
        XCTAssertLessThan(
            pruneEnumerations.current, 60,
            "Migration pruning must reuse the round's scan map instead of re-enumerating per pruned row (got \(pruneEnumerations.current))"
        )

        // Path 2: Candidate refresh must build host transcript map once per batch, not once per candidate.
        // Expected enumerations: 1 (projects/) + 20 (agent-transcripts/) = 21.
        // Without reuse, 100 candidates would re-enumerate >=100 times.
        let candidateEnumerations = Counter()
        let budget = SessionIndexRefreshBudget(maxFiles: 200, maxBytes: 64 * 1024 * 1024, maxFileBytes: 4 * 1024 * 1024, maxChecked: 200)
        _ = await GrokHostSessionReader.withDirectoryEnumerationObserver({ candidateEnumerations.increment() }) {
            await service.refreshIndexCandidates(candidates, budget: budget)
        }
        XCTAssertLessThan(
            candidateEnumerations.current, 60,
            "Candidate refresh must reuse one scan map per batch (got \(candidateEnumerations.current))"
        )
    }

    // MARK: - V1–V6 review fixes

    func testV1TruncatedTranscriptMapNeverClaimsUniqueExport() throws {
        for i in 0..<3 {
            _ = try card("v1-sess-\(i)", store: "agent-host")
            _ = try write(
                #"{"role":"user","message":{"content":[{"type":"text","text":"v1-q-\#(i)"}]}}"# + "\n",
                ".grok/agent-host/projects/proj-\(i)/agent-transcripts/v1-sess-\(i)/v1-sess-\(i).jsonl"
            )
        }
        let projectTruncated = GrokHostSessionReader.buildTranscriptMap(
            home: home, store: .cli, maxProjects: 1, maxSessions: 10
        )
        XCTAssertTrue(projectTruncated.truncated)
        var partialCount = 0
        var unknownCount = 0
        for i in 0..<3 {
            let id = "v1-sess-\(i)"
            XCTAssertNil(
                projectTruncated.url(forSessionID: id),
                "A project-truncated TranscriptMap must never return a unique URL for \(id)"
            )
            switch projectTruncated.lookup(forSessionID: id) {
            case let .partial(url):
                partialCount += 1
                let meta = home.appendingPathComponent(".grok/agent-host/sessions/\(id)/meta.json")
                let doc = try cli.parseTranscript(fileURL: meta, range: nil, transcriptMap: projectTruncated)
                XCTAssertEqual(doc.messages.map(\.text), ["v1-q-\(i)"])
                XCTAssertTrue(doc.truncated, "Reading from a truncated TranscriptMap must mark scan incomplete")
                XCTAssertEqual(url.lastPathComponent, "\(id).jsonl")
            case .unknown:
                unknownCount += 1
            default:
                XCTFail("Expected .partial or .unknown for \(id) in truncated map")
            }
        }
        XCTAssertEqual(partialCount, 1)
        XCTAssertEqual(unknownCount, 2)

        let sessionTruncated = GrokHostSessionReader.buildTranscriptMap(
            home: home, store: .cli, maxProjects: 10, maxSessions: 1
        )
        XCTAssertTrue(sessionTruncated.truncated)
        for i in 0..<3 {
            XCTAssertNil(
                sessionTruncated.url(forSessionID: "v1-sess-\(i)"),
                "A session-truncated TranscriptMap must never return a unique URL for v1-sess-\(i)"
            )
        }
    }

    func testV2TruncatedTranscriptMapPreservesPreviouslyIndexedExcerpts() async throws {
        _ = try card("v2-alpha", store: "agent-host")
        _ = try card("v2-beta", store: "agent-host")
        _ = try write(
            #"{"role":"assistant","message":{"content":[{"type":"text","text":"v2alphatokencontent"}]}}"# + "\n",
            ".grok/agent-host/projects/proj-a/agent-transcripts/v2-alpha/v2-alpha.jsonl"
        )
        _ = try write(
            #"{"role":"assistant","message":{"content":[{"type":"text","text":"v2betatokencontent"}]}}"# + "\n",
            ".grok/agent-host/projects/proj-b/agent-transcripts/v2-beta/v2-beta.jsonl"
        )

        let storeURL = home.appendingPathComponent("v2-index.sqlite")
        let fullStore = try SessionIndexStore(url: storeURL)
        let fullService = SessionIndexService(
            homeDirectory: home.path,
            store: fullStore,
            registry: SessionProviderRegistry(adapters: [cli]),
            bodyIndexing: { true }
        )
        await fullService.refreshIndexFully()
        let alphaBefore = try await fullService.search("v2alphatokencontent")
        let betaBefore = try await fullService.search("v2betatokencontent")
        XCTAssertEqual(alphaBefore.count, 1)
        XCTAssertEqual(betaBefore.count, 1)

        // Refresh again with maxProjects = 1 so one project is missed (truncated scan).
        let truncatedService = SessionIndexService(
            homeDirectory: home.path,
            store: fullStore,
            registry: SessionProviderRegistry(adapters: [cli]),
            hostScanLimits: GrokHostSessionReader.ScanLimits(maxProjects: 1, maxSessions: 10),
            bodyIndexing: { true }
        )
        let truncatedRefresh = await truncatedService.refreshIndexFully()
        XCTAssertTrue(truncatedRefresh.discoveryTruncated)

        // Neither session's previously indexed excerpts may be cleared by the truncated scan.
        let alphaAfter = try await truncatedService.search("v2alphatokencontent")
        let betaAfter = try await truncatedService.search("v2betatokencontent")
        XCTAssertEqual(alphaAfter.count, 1, "Previously indexed excerpts for proj-a must survive a truncated scan")
        XCTAssertEqual(betaAfter.count, 1, "Previously indexed excerpts for proj-b must survive a truncated scan")

        // Candidate refresh with truncated scan must also preserve existing excerpts.
        let alphaCard = home.appendingPathComponent(".grok/agent-host/sessions/v2-alpha/meta.json")
        let betaCard = home.appendingPathComponent(".grok/agent-host/sessions/v2-beta/meta.json")
        let budget = SessionIndexRefreshBudget(maxFiles: 10, maxBytes: 4 * 1024 * 1024, maxFileBytes: 1024 * 1024)
        let candidateRefresh = await truncatedService.refreshIndexCandidates(
            [
                SessionIndexCandidate(provider: .grok, url: alphaCard),
                SessionIndexCandidate(provider: .grok, url: betaCard),
            ],
            budget: budget
        )
        XCTAssertTrue(candidateRefresh.discoveryTruncated)
        let alphaAfterCandidate = try await truncatedService.search("v2alphatokencontent")
        let betaAfterCandidate = try await truncatedService.search("v2betatokencontent")
        XCTAssertEqual(alphaAfterCandidate.count, 1)
        XCTAssertEqual(betaAfterCandidate.count, 1)
    }

    func testV3TruncatedLegacyOrHostScanPreventsMigrationReplacement() throws {
        let id = "aabbccdd-0000-0000-0000-000000000103"
        let otherID = "aabbccdd-0000-0000-0000-000000000104"
        let legacyA = try write(
            #"{"role":"user","message":{"content":[{"type":"text","text":"u1"}]}}"# + "\n"
                + #"{"role":"assistant","message":{"content":[{"type":"text","text":"a1"}]}}"# + "\n",
            ".cursor/projects/legacy-a/agent-transcripts/\(id)/\(id).jsonl"
        )
        _ = try write(
            #"{"role":"user","message":{"content":[{"type":"text","text":"other"}]}}"# + "\n",
            ".cursor/projects/legacy-b/agent-transcripts/\(otherID)/\(otherID).jsonl"
        )
        let meta = try card(id, store: "agent-host-daemon", overrides: [
            "origin": "migrated-from-renderer-cas"
        ])
        _ = try write(
            #"{"role":"user","message":{"content":[{"type":"text","text":"u1"}]}}"# + "\n"
                + #"{"role":"assistant","message":{"content":[{"type":"text","text":"a1"}]}}"# + "\n",
            ".grok/agent-host-daemon/projects/host-a/agent-transcripts/\(id)/\(id).jsonl"
        )

        // Complete scan replaces legacyA with meta.
        let fullHostMap = GrokHostSessionReader.buildTranscriptMap(home: home, store: .desktop)
        let fullDiscovered = desktop.discoverSessionFiles(
            homeDirectory: home.path, transcriptMap: fullHostMap, maxProjects: 10, maxSessions: 10
        )
        XCTAssertFalse(fullDiscovered.truncated)
        XCTAssertEqual(fullDiscovered.migrationReplacements.count, 1)

        // Truncating legacy project discovery (maxProjects: 1) must NOT replace; keep both rows!
        let legacyTruncated = desktop.discoverSessionFiles(
            homeDirectory: home.path, transcriptMap: fullHostMap, maxProjects: 1, maxSessions: 10
        )
        XCTAssertTrue(legacyTruncated.truncated)
        XCTAssertTrue(
            legacyTruncated.migrationReplacements.isEmpty,
            "Truncated legacy scan must not perform migration replacement"
        )
        let legacyTruncatedPaths = Set(legacyTruncated.files.map(SessionPathGuard.pathComponents))
        XCTAssertTrue(legacyTruncatedPaths.contains(SessionPathGuard.pathComponents(meta)))
        if legacyTruncatedPaths.contains(SessionPathGuard.pathComponents(legacyA)) {
            XCTAssertTrue(true)
        } else {
            // Even if legacy-b was the single scanned project, migrationReplacements must still be empty.
            XCTAssertTrue(legacyTruncated.migrationReplacements.isEmpty)
        }

        // Also test when host transcript map is truncated (2 host projects, maxProjects: 1).
        _ = try write(
            #"{"role":"user","message":{"content":[{"type":"text","text":"u2"}]}}"# + "\n",
            ".grok/agent-host-daemon/projects/host-b/agent-transcripts/\(otherID)/\(otherID).jsonl"
        )
        let truncatedHostMap = GrokHostSessionReader.buildTranscriptMap(
            home: home, store: .desktop, maxProjects: 1, maxSessions: 10
        )
        XCTAssertTrue(truncatedHostMap.truncated)
        let hostTruncated = desktop.discoverSessionFiles(
            homeDirectory: home.path, transcriptMap: truncatedHostMap, maxProjects: 10, maxSessions: 10
        )
        XCTAssertTrue(hostTruncated.truncated)
        XCTAssertTrue(
            hostTruncated.migrationReplacements.isEmpty,
            "Truncated host transcript map must not perform migration replacement"
        )
        let hostTruncatedPaths = Set(hostTruncated.files.map(SessionPathGuard.pathComponents))
        XCTAssertTrue(hostTruncatedPaths.contains(SessionPathGuard.pathComponents(legacyA)))
        XCTAssertTrue(hostTruncatedPaths.contains(SessionPathGuard.pathComponents(meta)))

        // Standalone migrationReplacement must also refuse when project scan is truncated.
        XCTAssertNil(CursorSessionAdapter.migrationReplacement(for: legacyA, home: home, maxProjects: 1))
        XCTAssertEqual(
            CursorSessionAdapter.migrationReplacement(for: legacyA, home: home, maxProjects: 10)?.path,
            meta.path
        )
    }

    func testV4GrokDiscoverWithStatusReportsCLIProjectsTruncation() throws {
        _ = try card("v4-only-card", store: "agent-host")
        for i in 0..<3 {
            _ = try write(
                #"{"role":"user","message":{"content":[{"type":"text","text":"v4-\#(i)"}]}}"# + "\n",
                ".grok/agent-host/projects/proj-\(i)/agent-transcripts/v4-sess-\(i)/v4-sess-\(i).jsonl"
            )
        }
        // Only 1 card (well below maxSessions: 10), but 3 CLI projects exceed maxProjects: 1.
        let status = cli.discoverSessionFilesWithStatus(
            homeDirectory: home.path, maxProjects: 1, maxSessions: 10
        )
        XCTAssertTrue(
            status.truncated,
            "GrokSessionAdapter.discoverSessionFilesWithStatus must report CLI projects truncation"
        )
    }

    func testV5MigrationVerificationRequiresFullSubsequenceAndCompleteRead() throws {
        // Tail-only overlap: legacy [u1, a1, u2, a2], host [u2, a2, u3, a3] must NOT pass.
        let partialID = "aabbccdd-0000-0000-0000-000000000105"
        let partialLegacy = try write(
            #"{"role":"user","message":{"content":[{"type":"text","text":"u1"}]}}"# + "\n"
                + #"{"role":"assistant","message":{"content":[{"type":"text","text":"a1"}]}}"# + "\n"
                + #"{"role":"user","message":{"content":[{"type":"text","text":"u2"}]}}"# + "\n"
                + #"{"role":"assistant","message":{"content":[{"type":"text","text":"a2"}]}}"# + "\n",
            ".cursor/projects/example/agent-transcripts/\(partialID)/\(partialID).jsonl"
        )
        let partialMeta = try card(partialID, store: "agent-host-daemon", overrides: [
            "origin": "migrated-from-renderer-cas"
        ])
        _ = try write(
            #"{"role":"user","message":{"content":[{"type":"text","text":"u2"}]}}"# + "\n"
                + #"{"role":"assistant","message":{"content":[{"type":"text","text":"a2"}]}}"# + "\n"
                + #"{"role":"user","message":{"content":[{"type":"text","text":"u3"}]}}"# + "\n"
                + #"{"role":"assistant","message":{"content":[{"type":"text","text":"a3"}]}}"# + "\n",
            ".grok/agent-host-daemon/projects/sample/agent-transcripts/\(partialID)/\(partialID).jsonl"
        )

        // Full subsequence with injected system context ignored:
        // legacy [injected-system, u1, a1, u2, a2], host [u1, a1, u2, a2, u3, a3] MUST pass.
        let fullID = "aabbccdd-0000-0000-0000-000000000106"
        let fullLegacy = try write(
            #"{"role":"user","message":{"content":[{"type":"text","text":"<dynamic_tools>tool-list</dynamic_tools>"}]}}"# + "\n"
                + #"{"role":"user","message":{"content":[{"type":"text","text":"u1"}]}}"# + "\n"
                + #"{"role":"assistant","message":{"content":[{"type":"text","text":"a1"}]}}"# + "\n"
                + #"{"role":"user","message":{"content":[{"type":"text","text":"u2"}]}}"# + "\n"
                + #"{"role":"assistant","message":{"content":[{"type":"text","text":"a2"}]}}"# + "\n",
            ".cursor/projects/example/agent-transcripts/\(fullID)/\(fullID).jsonl"
        )
        let fullMeta = try card(fullID, store: "agent-host-daemon", overrides: [
            "origin": "migrated-from-renderer-cas"
        ])
        _ = try write(
            #"{"role":"user","message":{"content":[{"type":"text","text":"u1"}]}}"# + "\n"
                + #"{"role":"assistant","message":{"content":[{"type":"text","text":"a1"}]}}"# + "\n"
                + #"{"role":"user","message":{"content":[{"type":"text","text":"u2"}]}}"# + "\n"
                + #"{"role":"assistant","message":{"content":[{"type":"text","text":"a2"}]}}"# + "\n"
                + #"{"role":"user","message":{"content":[{"type":"text","text":"u3"}]}}"# + "\n"
                + #"{"role":"assistant","message":{"content":[{"type":"text","text":"a3"}]}}"# + "\n",
            ".grok/agent-host-daemon/projects/sample/agent-transcripts/\(fullID)/\(fullID).jsonl"
        )

        let discovered = desktop.discoverSessionFiles(homeDirectory: home.path)
        let discoveredPaths = Set(discovered.map(SessionPathGuard.pathComponents))

        // Partial tail-only overlap must keep BOTH legacy and host rows.
        XCTAssertTrue(
            discoveredPaths.contains(SessionPathGuard.pathComponents(partialLegacy)),
            "Host containing only tail [u2,a2,u3,a3] of legacy [u1,a1,u2,a2] must NOT replace legacy"
        )
        XCTAssertTrue(discoveredPaths.contains(SessionPathGuard.pathComponents(partialMeta)))

        // Full subsequence (ignoring injected system line) must replace legacy.
        XCTAssertFalse(discoveredPaths.contains(SessionPathGuard.pathComponents(fullLegacy)))
        XCTAssertTrue(discoveredPaths.contains(SessionPathGuard.pathComponents(fullMeta)))

        // Budget-truncated read of either legacy or host body must be treated as unverified (keep both).
        let fullHostMap = GrokHostSessionReader.buildTranscriptMap(home: home, store: .desktop)
        let budgetTruncated = desktop.discoverSessionFiles(
            homeDirectory: home.path,
            transcriptMap: fullHostMap,
            maxTranscriptLines: 2
        )
        let budgetPaths = Set(budgetTruncated.files.map(SessionPathGuard.pathComponents))
        XCTAssertTrue(
            budgetPaths.contains(SessionPathGuard.pathComponents(fullLegacy)),
            "Budget-truncated legacy/host read must leave legacy row intact"
        )
        XCTAssertTrue(budgetPaths.contains(SessionPathGuard.pathComponents(fullMeta)))
        XCTAssertTrue(budgetTruncated.migrationReplacements.isEmpty)
    }

    func testV6InvalidOrMismatchedHostCardDoesNotDisableLegacyStoreOverJSONL() throws {
        // Case A: invalid JSON meta.json alongside legacy store.db + legacy JSONL.
        let invalidID = "aabbccdd-0000-0000-0000-000000000107"
        let invalidStore = try CursorStoreFixture.write(
            home: home,
            agentID: invalidID,
            card: ["agentId": invalidID, "name": "Legacy Store A"],
            blobs: []
        )
        let invalidJSONL = try write(
            #"{"role":"user","message":{"content":[{"type":"text","text":"hello A"}]}}"# + "\n",
            ".cursor/projects/example/agent-transcripts/\(invalidID)/\(invalidID).jsonl"
        )
        _ = try write("{not-valid-json", ".grok/agent-host-daemon/sessions/\(invalidID)/meta.json")

        // Case B: mismatched sessionId meta.json alongside legacy store.db + legacy JSONL.
        let mismatchID = "aabbccdd-0000-0000-0000-000000000108"
        let mismatchStore = try CursorStoreFixture.write(
            home: home,
            agentID: mismatchID,
            card: ["agentId": mismatchID, "name": "Legacy Store B"],
            blobs: []
        )
        let mismatchJSONL = try write(
            #"{"role":"user","message":{"content":[{"type":"text","text":"hello B"}]}}"# + "\n",
            ".cursor/projects/example/agent-transcripts/\(mismatchID)/\(mismatchID).jsonl"
        )
        _ = try card(mismatchID, store: "agent-host-daemon", overrides: ["sessionId": "other-id"])

        let discovered = desktop.discoverSessionFiles(homeDirectory: home.path)
        let discoveredPaths = Set(discovered.map(SessionPathGuard.pathComponents))

        // Invalid/mismatched host cards must NOT disable store-over-JSONL deduplication.
        XCTAssertTrue(discoveredPaths.contains(SessionPathGuard.pathComponents(invalidStore)))
        XCTAssertFalse(
            discoveredPaths.contains(SessionPathGuard.pathComponents(invalidJSONL)),
            "Invalid meta.json must not disable store-over-JSONL deduplication"
        )
        XCTAssertTrue(discoveredPaths.contains(SessionPathGuard.pathComponents(mismatchStore)))
        XCTAssertFalse(
            discoveredPaths.contains(SessionPathGuard.pathComponents(mismatchJSONL)),
            "Mismatched sessionId meta.json must not disable store-over-JSONL deduplication"
        )
    }

    func testN1PartialExportCannotReplaceIndexedExcerpts() async throws {
        let id = "n1-preserve"
        let meta = try card(id, store: "agent-host")
        let root = home.appendingPathComponent(".grok/agent-host/projects")
        for project in ["one", "two"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(project), withIntermediateDirectories: true)
        }
        let visible = try XCTUnwrap(GrokHostSessionReader.directories(in: root, limit: 1).names.first)
        let hidden = visible == "one" ? "two" : "one"
        func export(_ project: String, _ token: String) throws -> URL {
            try write("""
            {"role":"assistant","message":{"content":"\(token)"}}
            """, ".grok/agent-host/projects/\(project)/agent-transcripts/\(id)/\(id).jsonl")
        }
        let original = try export(hidden, "originalexcerpt")
        let store = try SessionIndexStore(url: home.appendingPathComponent("n1.sqlite"))
        let full = SessionIndexService(homeDirectory: home.path, store: store,
            registry: SessionProviderRegistry(adapters: [cli]), bodyIndexing: { true })
        await full.refreshIndexFully()
        _ = try export(visible, "replacementexcerpt")
        let limited = limitedIndex(store)
        let refresh = await limited.refreshIndexFully()
        XCTAssertTrue(refresh.discoveryTruncated)
        let oldHits = try await full.search("originalexcerpt")
        let newHits = try await full.search("replacementexcerpt")
        XCTAssertEqual(oldHits.count, 1)
        XCTAssertTrue(newHits.isEmpty)

        let emptyStore = try SessionIndexStore(url: home.appendingPathComponent("n1-new.sqlite"))
        let first = limitedIndex(emptyStore)
        await first.refreshIndexFully()
        let freshHits = try await first.search("replacementexcerpt")
        XCTAssertEqual(freshHits.count, 1)
        let cursor = try await emptyStore.fileCursor(pathHash: SessionIndexService.pathHash(meta.path))
        XCTAssertEqual(cursor?.requiresFullRefresh, true)

        try FileManager.default.removeItem(at: original)
        await full.refreshIndexFully()
        let finalHits = try await full.search("replacementexcerpt")
        XCTAssertEqual(finalHits.count, 1)
        let obsolete = try await full.search("originalexcerpt")
        XCTAssertTrue(obsolete.isEmpty)
    }

    func testN2UnknownExportStillRefreshesAndInvalidatesCard() async throws {
        let id = "n2-card"
        let meta = try card(id, store: "agent-host")
        let root = home.appendingPathComponent(".grok/agent-host/projects")
        for project in ["one", "two"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(project), withIntermediateDirectories: true)
        }
        let visible = try XCTUnwrap(GrokHostSessionReader.directories(in: root, limit: 1).names.first)
        let hidden = visible == "one" ? "two" : "one"
        _ = try write("""
        {"role":"assistant","message":{"content":"retainedexcerpt"}}
        """, ".grok/agent-host/projects/\(hidden)/agent-transcripts/\(id)/\(id).jsonl")
        let store = try SessionIndexStore(url: home.appendingPathComponent("n2.sqlite"))
        let full = SessionIndexService(homeDirectory: home.path, store: store,
            registry: SessionProviderRegistry(adapters: [cli]), bodyIndexing: { true })
        await full.refreshIndexFully()
        let limited = limitedIndex(store)
        let budget = SessionIndexRefreshBudget(maxFiles: 10, maxBytes: 1024 * 1024, maxFileBytes: 1024 * 1024)
        let candidates = [SessionIndexCandidate(provider: .grok, url: meta)]
        _ = try card(id, store: "agent-host", overrides: ["title": "Updated card", "isArchived": true])
        let refresh = await limited.refreshIndexCandidates(candidates, budget: budget)
        XCTAssertTrue(refresh.discoveryTruncated)
        let updated = try await limited.summary(provider: .grok, sessionID: id)
        XCTAssertEqual(updated?.title, "Updated card")
        XCTAssertEqual(updated?.isArchived, true)
        let retained = try await limited.search("retainedexcerpt")
        XCTAssertEqual(retained.count, 1)

        _ = try card(id, store: "agent-host", overrides: ["sessionId": "different-id"])
        _ = await limited.refreshIndexCandidates(candidates, budget: budget)
        let removed = try await limited.summary(provider: .grok, sessionID: id)
        XCTAssertNil(removed)
    }

    func testN3CandidateRefreshReportsTruncatedLegacyFallbackScan() async throws {
        let id = "n3-fallback"
        let meta = try card(id, store: "agent-host-daemon", overrides: ["origin": "migrated-from-renderer-cas"])
        for project in ["one", "two"] {
            _ = try write("fixture", ".cursor/projects/\(project)/marker")
        }
        _ = try write("""
        {"role":"assistant","message":{"content":[{"type":"text","text":"fallbackexcerpt"}]}}
        """, ".cursor/projects/one/agent-transcripts/\(id)/\(id).jsonl")
        let store = try SessionIndexStore(url: home.appendingPathComponent("n3.sqlite"))
        let full = SessionIndexService(homeDirectory: home.path, store: store,
            registry: SessionProviderRegistry(adapters: [desktop]), bodyIndexing: { true })
        await full.refreshIndexFully()
        let before = try await full.search("fallbackexcerpt")
        XCTAssertTrue(before.contains { $0.summary.sourcePath == meta.path })
        let limited = limitedIndex(store)
        let result = await limited.refreshIndexCandidates(
            [SessionIndexCandidate(provider: .cursor, url: meta)],
            budget: SessionIndexRefreshBudget(maxFiles: 10, maxBytes: 1024 * 1024, maxFileBytes: 1024 * 1024)
        )
        XCTAssertTrue(result.discoveryTruncated)
        let after = try await limited.search("fallbackexcerpt")
        XCTAssertTrue(after.contains { $0.summary.sourcePath == meta.path })
    }

    func testN4MigrationRetainsErrorOnlyAndInjectionOnlyLegacyRows() throws {
        let examples = [
            ("error-only", #"{"type":"turn_ended","status":"error","error":"Synthetic failed turn"}"#),
            ("reply-and-error", #"{"role":"assistant","message":{"content":[{"type":"text","text":"Synthetic answer"}]}}"#
                + "\n" + #"{"type":"turn_ended","status":"error","error":"Synthetic failed turn"}"#),
            ("injection-only", #"{"role":"user","message":{"content":"<dynamic_tools>fixture</dynamic_tools>"}}"#),
        ]
        for (id, line) in examples {
            let legacy = try write(line + "\n", ".cursor/projects/example/agent-transcripts/\(id)/\(id).jsonl")
            let meta = try card(id, store: "agent-host-daemon", overrides: ["origin": "migrated-from-renderer-cas"])
            _ = try body(id, store: "agent-host-daemon")
            let paths = desktop.discoverSessionFiles(homeDirectory: home.path).map(SessionPathGuard.pathComponents)
            XCTAssertTrue(paths.contains(SessionPathGuard.pathComponents(legacy)), id)
            XCTAssertTrue(paths.contains(SessionPathGuard.pathComponents(meta)), id)
        }
    }

    private func limitedIndex(_ store: SessionIndexStore) -> SessionIndexService {
        SessionIndexService(homeDirectory: home.path, store: store,
            registry: SessionProviderRegistry(adapters: [cli, desktop]),
            hostScanLimits: GrokHostSessionReader.ScanLimits(maxProjects: 1, maxSessions: 10),
            bodyIndexing: { true })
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
