import XCTest
@testable import AgentSessionKit

/// `gen_metadata` usage fields, as agy's own per-step transcript confirms
/// them: 2 fresh input, 3 total output (reasoning included), 5 this
/// request's cache read, 9 reasoning, 10 visible output.
final class AntigravityUsageFieldsTests: XCTestCase {
    private typealias P = AntigravityProtoFixture

    private func blob(_ fields: [UInt64: UInt64]) -> Data {
        var usage: [UInt8] = []
        for key in fields.keys.sorted() { usage += P.varintField(key, fields[key]!) }
        usage += P.string(11, "req-1")
        let time = P.varintField(1, 1_780_000_000) + P.varintField(2, 0)
        return Data(P.message(1, P.message(4, usage) + P.message(9, P.message(4, time))))
    }

    func testOutputIsTheTotalAndCacheReadIsPerRequest() throws {
        let turn = try XCTUnwrap(AntigravityGenMetadataReader.decodeTurn(
            blob: blob([2: 2_275, 3: 226, 4: 7, 5: 24_173, 9: 121, 10: 105])
        ))
        XCTAssertEqual(turn.inputTokens, 2_275)
        XCTAssertEqual(turn.outputTokens, 226, "field 3 already holds reasoning + visible output")
        XCTAssertEqual(turn.reasoningTokens, 121)
        XCTAssertEqual(turn.visibleOutputTokens, 105)
        XCTAssertEqual(turn.cacheReadTokens, 24_173)
        XCTAssertEqual(turn.cacheCreationTokens, 7)
    }

    func testAMissingTotalIsRebuiltFromItsParts() throws {
        let turn = try XCTUnwrap(AntigravityGenMetadataReader.decodeTurn(blob: blob([2: 10, 9: 30, 10: 12])))
        XCTAssertEqual(turn.outputTokens, 42)
        XCTAssertEqual(turn.cacheReadTokens, 0, "a cache miss reads 0, not the previous turn's value")
    }

    @available(*, deprecated)
    func testDeprecatedNamesAliasTheNewFields() throws {
        let turn = try XCTUnwrap(AntigravityGenMetadataReader.decodeTurn(
            blob: blob([2: 1, 3: 9, 5: 300, 9: 5, 10: 4])
        ))
        XCTAssertEqual(turn.cumulativeCacheReadTokens, turn.cacheReadTokens)
        XCTAssertEqual(turn.thoughtsTokens, turn.reasoningTokens)
        XCTAssertEqual(turn.toolTokens, turn.visibleOutputTokens)
        let old = AntigravityGenMetadataReader.Turn(
            date: .distantPast, inputTokens: 1, outputTokens: 9, cumulativeCacheReadTokens: 300,
            thoughtsTokens: 5, toolTokens: 4, requestId: nil
        )
        XCTAssertEqual(old.cacheReadTokens, 300)
        XCTAssertEqual(old.visibleOutputTokens, 4)
    }
}
