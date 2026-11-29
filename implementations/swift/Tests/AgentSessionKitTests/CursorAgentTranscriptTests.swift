import XCTest
@testable import AgentSessionKit

final class CursorAgentTranscriptTests: XCTestCase {
    private var home: URL!
    private let adapter = CursorSessionAdapter()
    private let agentID = "ef677032-1111-4222-8333-444455556666"
    private let workspace = "/Users/example/code/my_app.v2"

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory
            .appendingPathComponent("ASKCursorTranscriptTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: home)
    }

    // MARK: - Fixtures

    private var projects: URL { home.appendingPathComponent(".cursor/projects", isDirectory: true) }

    private func line(_ object: [String: Any]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    private func user(_ text: String, stamp: String = "Monday, Nov 30, 2026, 9:41 pm (UTC+8)") -> String {
        line(["role": "user", "message": ["content": [[
            "type": "text",
            "text": "<timestamp>\(stamp)</timestamp>\n<user_query>\n\(text)\n</user_query>"
        ]]]])
    }

    private func assistant(_ parts: [[String: Any]]) -> String {
        line(["role": "assistant", "message": ["content": parts]])
    }

    @discardableResult
    private func writeTranscript(
        id: String? = nil,
        slug: String? = nil,
        lines: [String],
        marker: String? = nil
    ) throws -> URL {
        let id = id ?? agentID
        let project = projects.appendingPathComponent(
            slug ?? CursorAgentTranscript.projectSlug(forWorkspacePath: workspace), isDirectory: true
        )
        let directory = project.appendingPathComponent("agent-transcripts/\(id)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if let marker {
            try line(["workspacePath": marker, "trustedAt": "2026-11-01T00:00:00Z", "trustMethod": "user"])
                .write(to: project.appendingPathComponent(".workspace-trusted"), atomically: true, encoding: .utf8)
        }
        let url = directory.appendingPathComponent("\(id).jsonl")
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private var conversation: [String] {
        [
            user("Rename the reducer"),
            assistant([
                ["type": "text", "text": "Looking at it."],
                ["type": "tool_use", "name": "Read", "input": ["path": "/Users/example/code/my_app.v2/r.swift"]]
            ]),
            line(["type": "turn_ended", "status": "success"]),
            user("Now run the tests", stamp: "Monday, Nov 30, 2026, 9:50 pm (UTC+8)"),
            assistant([["type": "text", "text": "All green."]]),
            line(["type": "turn_ended", "status": "error", "error": "rate limited"]),
            "{not json"
        ]
    }

    // MARK: - Slug

    func testSlugCollapsesEveryNonAlphanumericRun() {
        XCTAssertEqual(
            CursorAgentTranscript.projectSlug(forWorkspacePath: "/Users/example/a.b c/my_app"),
            "Users-example-a-b-c-my-app"
        )
        XCTAssertEqual(CursorAgentTranscript.projectSlug(forWorkspacePath: "/Users/example/x/"), "Users-example-x")
        XCTAssertEqual(CursorAgentTranscript.projectSlug(forWorkspacePath: "/private/tmp/--x--"), "private-tmp-x")
    }

    // MARK: - Discovery

    func testDiscoveryListsTranscriptsAndSkipsSubagentsAndLinks() throws {
        let url = try writeTranscript(lines: conversation)
        let sub = url.deletingLastPathComponent().appendingPathComponent("subagents", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try user("child").write(to: sub.appendingPathComponent("abc.jsonl"), atomically: true, encoding: .utf8)
        // A symlinked project directory is not followed.
        try FileManager.default.createSymbolicLink(
            at: projects.appendingPathComponent("linked"), withDestinationURL: url.deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent()
        )
        let found = adapter.discoverSessionFiles(homeDirectory: home.path)
        XCTAssertEqual(found.map(\.lastPathComponent), ["\(agentID).jsonl"])
        XCTAssertTrue(adapter.roots(homeDirectory: home.path).contains {
            $0.path.hasSuffix(".cursor/projects")
        })
    }

    func testALinkedAgentTranscriptsDirectoryIsNotFollowed() throws {
        // A transcript tree outside the store, reached through a link where
        // `agent-transcripts` should be.
        let outside = home.appendingPathComponent("outside/agent-transcripts/\(agentID)", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try conversation.joined(separator: "\n")
            .write(to: outside.appendingPathComponent("\(agentID).jsonl"), atomically: true, encoding: .utf8)
        let project = projects.appendingPathComponent("Users-example-p", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: project.appendingPathComponent("agent-transcripts"),
            withDestinationURL: outside.deletingLastPathComponent()
        )
        XCTAssertEqual(adapter.discoverSessionFiles(homeDirectory: home.path), [])
        // Nor a linked projects root.
        try FileManager.default.removeItem(at: projects)
        try FileManager.default.createDirectory(at: projects.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: projects, withDestinationURL: home.appendingPathComponent("outside"))
        XCTAssertEqual(adapter.discoverSessionFiles(homeDirectory: home.path), [])
    }

    func testALinkedTranscriptFileIsNotRead() throws {
        let url = try writeTranscript(lines: conversation)
        let outside = home.appendingPathComponent("outside.jsonl")
        try FileManager.default.moveItem(at: url, to: outside)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: outside)
        XCTAssertEqual(adapter.discoverSessionFiles(homeDirectory: home.path), [])
        XCTAssertThrowsError(try adapter.extractMetadata(fileURL: url))
        XCTAssertThrowsError(try adapter.parseTranscript(fileURL: url))
    }

    func testALinkedWorkspaceMarkerIsIgnored() throws {
        let url = try writeTranscript(lines: conversation, marker: workspace)
        let marker = CursorAgentTranscript.projectDirectory(of: url).appendingPathComponent(".workspace-trusted")
        let outside = home.appendingPathComponent("outside-marker")
        try FileManager.default.moveItem(at: marker, to: outside)
        try FileManager.default.createSymbolicLink(at: marker, withDestinationURL: outside)
        XCTAssertNil(try adapter.extractMetadata(fileURL: url).projectDir)
    }

    func testAStoreWithTheSameAgentIDWinsOverItsTranscript() throws {
        try writeTranscript(lines: conversation)
        let other = "aaaa0000-1111-4222-8333-444455556666"
        try writeTranscript(id: other, lines: conversation)
        let storeDirectory = home.appendingPathComponent(".cursor/chats/hash/\(agentID)", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDirectory, withIntermediateDirectories: true)
        try Data().write(to: storeDirectory.appendingPathComponent("store.db"))

        let found = adapter.discoverSessionFiles(homeDirectory: home.path).map(\.lastPathComponent)
        XCTAssertEqual(found.sorted(), ["\(other).jsonl", "store.db"].sorted())
    }

    // MARK: - Metadata

    func testMetadataFromTheTranscript() throws {
        let url = try writeTranscript(lines: conversation, marker: workspace)
        let summary = try adapter.extractMetadata(fileURL: url)
        XCTAssertEqual(summary.provider, .cursor)
        XCTAssertEqual(summary.sessionID, agentID)
        XCTAssertEqual(summary.title, "Rename the reducer")
        XCTAssertEqual(summary.summary, "All green.")
        XCTAssertEqual(summary.projectDir, workspace)
        XCTAssertNil(summary.model, "the format records no model")
        // 9:41 pm UTC+8 is 13:41 UTC.
        XCTAssertEqual(summary.createdAt, ISO8601DateFormatter().date(from: "2026-11-30T13:41:00Z"))
        XCTAssertFalse(summary.hasPlaceholderTitle)
    }

    func testAMarkerThatDoesNotSlugBackIsIgnored() throws {
        let url = try writeTranscript(lines: conversation, marker: "/Users/example/elsewhere")
        XCTAssertNil(try adapter.extractMetadata(fileURL: url).projectDir)
        let bare = try writeTranscript(id: "bbbb0000-1111-4222-8333-444455556666", slug: "Users-example-y", lines: conversation)
        XCTAssertNil(try adapter.extractMetadata(fileURL: bare).projectDir, "no marker, no project")
    }

    func testAnUntitledTranscriptGetsTheRecognisablePlaceholder() throws {
        let url = try writeTranscript(lines: [line(["type": "turn_ended", "status": "aborted"])])
        let summary = try adapter.extractMetadata(fileURL: url)
        XCTAssertEqual(summary.title, "Agent ef677032…")
        XCTAssertTrue(summary.hasPlaceholderTitle)
    }

    func testGarbageIsInvalidFormat() throws {
        let url = try writeTranscript(lines: ["not json", "{also not"])
        XCTAssertThrowsError(try adapter.extractMetadata(fileURL: url))
    }

    // MARK: - Transcript

    func testTranscriptMapsRoles() throws {
        let url = try writeTranscript(lines: conversation)
        let document = try adapter.parseTranscript(fileURL: url)
        XCTAssertEqual(document.messages.map(\.role), [.user, .assistant, .tool, .user, .assistant, .system])
        XCTAssertEqual(document.messages[0].text, "Rename the reducer")
        XCTAssertNotNil(document.messages[0].timestamp)
        XCTAssertTrue(document.messages[2].text.hasPrefix("[Tool: Read]\n{\"path\""))
        XCTAssertTrue(document.messages[5].text.contains("rate limited"))
        let page = try adapter.parseTranscript(fileURL: url, range: 1..<3)
        XCTAssertEqual(page.messages.count, 2)
        XCTAssertEqual(page.totalMessageCount, 6)
    }

    func testDeletionStaysRefused() throws {
        let url = try writeTranscript(lines: conversation)
        let summary = try adapter.extractMetadata(fileURL: url)
        XCTAssertThrowsError(try adapter.deletionPlan(for: summary, homeDirectory: home.path))
    }
}
