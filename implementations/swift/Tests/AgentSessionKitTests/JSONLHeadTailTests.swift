import XCTest
@testable import AgentSessionKit

final class JSONLHeadTailTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ASKJSONLHeadTailTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func write(_ lines: [String], name: String = "log.jsonl") throws -> URL {
        let url = directory.appendingPathComponent(name)
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func text(_ data: [Data]) -> [String] {
        data.map { String(decoding: $0, as: UTF8.self) }
    }

    func testSmallFileIsReadWhole() throws {
        let url = try write((0..<5).map { "{\"i\":\($0)}" })
        XCTAssertLessThanOrEqual(JSONLHeadTail.fileSize(url), JSONLHeadTail.wholeFileThreshold)

        XCTAssertEqual(text(JSONLHeadTail.headLines(url: url, count: 2)), ["{\"i\":0}", "{\"i\":1}"])
        XCTAssertEqual(text(JSONLHeadTail.tailLines(url: url, count: 2)), ["{\"i\":3}", "{\"i\":4}"])
        XCTAssertEqual(JSONLHeadTail.lineCountIfSmall(url: url), 5)
    }

    func testHeadAndTailClampToAvailableLines() throws {
        let url = try write(["{\"i\":0}", "{\"i\":1}"])
        XCTAssertEqual(text(JSONLHeadTail.headLines(url: url, count: 10)).count, 2)
        XCTAssertEqual(text(JSONLHeadTail.tailLines(url: url, count: 10)).count, 2)
    }

    func testFinalLineWithoutTrailingNewlineIsReturned() throws {
        let url = directory.appendingPathComponent("no-newline.jsonl")
        try "{\"i\":0}\n{\"i\":1}".write(to: url, atomically: true, encoding: .utf8)
        XCTAssertEqual(text(JSONLHeadTail.tailLines(url: url, count: 1)), ["{\"i\":1}"])
        XCTAssertEqual(text(JSONLHeadTail.headLines(url: url, count: 5)).count, 2)
    }

    /// A byte budget stops the head read at the last whole line inside it,
    /// however long the next record runs.
    func testHeadByteBudgetBoundsAnOversizedRecord() throws {
        let huge = "{\"blob\":\"" + String(repeating: "x", count: 200_000) + "\"}"
        let url = try write(["{\"i\":0}", huge, "{\"i\":2}"])
        XCTAssertEqual(text(JSONLHeadTail.headLines(url: url, count: 3, maxBytes: 32 * 1024)), ["{\"i\":0}"])

        let unterminated = directory.appendingPathComponent("unterminated.jsonl")
        try String(repeating: "y", count: 100_000).write(to: unterminated, atomically: true, encoding: .utf8)
        XCTAssertEqual(JSONLHeadTail.headLines(url: unterminated, count: 1, maxBytes: 20_000), [])
        XCTAssertEqual(JSONLHeadTail.headLines(url: unterminated, count: 1).first?.count, 100_000)

        let small = try write(["{\"i\":0}", "{\"i\":1}"], name: "small.jsonl")
        XCTAssertEqual(text(JSONLHeadTail.headLines(url: small, count: 5, maxBytes: 1 << 20)).count, 2)
    }

    /// The guaranteed lines are read however long they run; after them the
    /// soft budget ends the head at the last line that finished inside it.
    func testSoftHeadBudgetAppliesOnlyPastTheGuaranteedLines() throws {
        let huge = "{\"blob\":\"" + String(repeating: "x", count: 200_000) + "\"}"
        let url = try write(["{\"i\":0}", huge, "{\"i\":2}", "{\"i\":3}"])

        let guaranteed = JSONLHeadTail.headLines(url: url, count: 4, guaranteedCount: 2, softMaxBytes: 32 * 1024)
        XCTAssertEqual(guaranteed.count, 2)
        XCTAssertEqual(guaranteed.last?.count, huge.utf8.count)

        let roomy = JSONLHeadTail.headLines(url: url, count: 4, guaranteedCount: 1, softMaxBytes: 1 << 20)
        XCTAssertEqual(text(roomy).suffix(2), ["{\"i\":2}", "{\"i\":3}"])

        let small = try write(["{\"i\":0}", "{\"i\":1}", "{\"i\":2}"], name: "small-soft.jsonl")
        XCTAssertEqual(text(JSONLHeadTail.headLines(url: small, count: 5, guaranteedCount: 1, softMaxBytes: 12)),
                       ["{\"i\":0}"])
    }

    /// A resumed head read continues after the last line it returned,
    /// without reading the start of the file again.
    func testAHeadReaderResumesWhereItStopped() throws {
        let url = try write((0..<6).map { "{\"i\":\($0)}" })
        let reader = try XCTUnwrap(JSONLHeadReader(url: url))
        defer { reader.close() }
        XCTAssertEqual(text(reader.lines(count: 2)), ["{\"i\":0}", "{\"i\":1}"])
        let afterFirst = reader.bytesRead
        XCTAssertEqual(text(reader.lines(count: 3)), ["{\"i\":2}", "{\"i\":3}", "{\"i\":4}"])
        XCTAssertEqual(text(reader.lines(count: 5)), ["{\"i\":5}"])
        XCTAssertEqual(reader.bytesRead, afterFirst, "a small file arrives in the first chunk")
        XCTAssertEqual(reader.bytesRead, Int(JSONLHeadTail.fileSize(url)))
        XCTAssertTrue(reader.lines(count: 1).isEmpty)
    }

    func testLargeFileTailSeeksAndDropsThePartialFirstLine() throws {
        // ~100 KB: well past the 16 KB whole-read threshold, so the tail
        // window opens in the middle of a line.
        let padding = String(repeating: "x", count: 40)
        let lines = (0..<2_000).map { "{\"i\":\($0),\"pad\":\"\(padding)\"}" }
        let url = try write(lines, name: "big.jsonl")
        XCTAssertGreaterThan(JSONLHeadTail.fileSize(url), JSONLHeadTail.wholeFileThreshold)

        let tail = text(JSONLHeadTail.tailLines(url: url, count: 3))
        XCTAssertEqual(tail, Array(lines.suffix(3)))
        for line in tail {
            XCTAssertNotNil(try? JSONSerialization.jsonObject(with: Data(line.utf8)),
                            "tail window must never hand back a truncated line")
        }

        // Every line inside the seeked window has to be intact, not just
        // the last few — and the window stays capped at the threshold
        // however many lines the caller asks for.
        let window = JSONLHeadTail.tailLines(url: url, count: 5_000)
        XCTAssertGreaterThan(window.count, 100)
        XCTAssertLessThan(window.count, lines.count)
        XCTAssertEqual(text(window), Array(lines.suffix(window.count)))
        for line in window {
            XCTAssertNotNil(try? JSONSerialization.jsonObject(with: line))
        }

        XCTAssertNil(JSONLHeadTail.lineCountIfSmall(url: url),
                     "large files must report an unknown count rather than being read whole")
        XCTAssertEqual(text(JSONLHeadTail.headLines(url: url, count: 2)), Array(lines.prefix(2)))
    }

    func testMissingFileYieldsNothing() {
        let url = directory.appendingPathComponent("absent.jsonl")
        XCTAssertTrue(JSONLHeadTail.headLines(url: url, count: 3).isEmpty)
        XCTAssertTrue(JSONLHeadTail.tailLines(url: url, count: 3).isEmpty)
        XCTAssertNil(JSONLHeadTail.lineCountIfSmall(url: url))
    }

    func testBlankLinesAreSkipped() throws {
        let url = try write(["{\"i\":0}", "", "{\"i\":1}", "", ""])
        XCTAssertEqual(text(JSONLHeadTail.headLines(url: url, count: 5)), ["{\"i\":0}", "{\"i\":1}"])
        XCTAssertEqual(text(JSONLHeadTail.tailLines(url: url, count: 5)), ["{\"i\":0}", "{\"i\":1}"])
        XCTAssertEqual(JSONLHeadTail.lineCountIfSmall(url: url), 2)
    }
}
