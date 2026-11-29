import XCTest
@testable import AgentSessionKit

/// Provider and harness naming, deletability, resume commands, id charsets,
/// and placeholder titles are shared with the Rust lane through
/// `contracts/providers/session-providers.json`. The Rust lane checks the
/// same file (`provider::contract_tests`).
final class SessionProviderContractTests: XCTestCase {
    private var contract: [String: Any] {
        get throws {
            let url = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("contracts/providers/session-providers.json")
            let object = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
            return try XCTUnwrap(object as? [String: Any])
        }
    }

    func testHarnessesMatchTheContractInOrder() throws {
        let harnesses = try XCTUnwrap(try contract["harnesses"] as? [[String: Any]])
        XCTAssertEqual(Harness.allCases.map(\.rawValue), harnesses.map { $0["rawValue"] as? String ?? "" })
        XCTAssertEqual(Harness.allCases.map(\.displayName), harnesses.map { $0["displayName"] as? String ?? "" })
    }

    func testProvidersMatchTheContract() throws {
        let providers = try XCTUnwrap(try contract["providers"] as? [[String: Any]])
        XCTAssertEqual(SessionProvider.allCases.map(\.rawValue), providers.map { $0["rawValue"] as? String ?? "" })
        for entry in providers {
            let raw = try XCTUnwrap(entry["rawValue"] as? String)
            let provider = try XCTUnwrap(SessionProvider(rawValue: raw))
            XCTAssertEqual(provider.defaultHarness.rawValue, entry["defaultHarness"] as? String, raw)
            XCTAssertEqual(provider.supportsDeletion, entry["supportsDeletion"] as? Bool, raw)

            let charset = entry["sessionIDCharset"] as? String
            let probe = charset == "uuid" ? "6529ee47-1111-2222-3333-444455556666" : "ses_A.b-1"
            let expected = (entry["resume"] as? String)?.replacingOccurrences(of: "{id}", with: probe)
            let variant = provider == .antigravity ? SessionResumeCommandBuilder.antigravityCLIVariant : nil
            XCTAssertEqual(try? SessionResumeCommandBuilder.command(provider: provider, sessionID: probe, variant: variant),
                           expected, raw)
            if charset == "uuid" {
                XCTAssertThrowsError(try SessionResumeCommandBuilder.command(provider: provider, sessionID: "ses_A",
                                                                             variant: variant), raw)
            }

            let placeholder = (entry["placeholderTitle"] as? String)?
                .replacingOccurrences(of: "{id8}", with: "6529ee47")
            XCTAssertEqual(SessionSummary.placeholderTitle(provider: provider, sessionID: "6529ee47-1111-2222"),
                           placeholder, raw)
        }
        XCTAssertEqual(try contract["subagentVariantPrefix"] as? String, SessionSummary.subagentVariantPrefix)
    }
}
