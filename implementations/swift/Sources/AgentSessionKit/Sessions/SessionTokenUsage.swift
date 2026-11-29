import Foundation

/// Token counts one model call recorded, as the session store wrote them.
///
/// The counts are normalised to one convention whatever the store's own:
/// `inputTokens` never includes cached input (cache reads and writes are
/// their own fields), and the call's whole output is `outputTokens +
/// reasoningTokens` — a store that folds reasoning into its output count
/// reports `reasoningTokens` as `0` rather than splitting a number it never
/// split. A count the store did not record is `0`.
///
/// `model` is the id the store says answered, never a guess; a record
/// without one is still returned, because the tokens were spent, but a host
/// pricing it has to decide what an unknown model costs.
public struct SessionTokenUsage: Hashable, Codable, Sendable {
    /// When the call finished, or started when that is all the store kept.
    public let timestamp: Date?
    public let model: String?
    /// The provider the store says served the call (`deepseek`,
    /// `anthropic`, …), when it records one.
    public let modelProvider: String?
    public let inputTokens: Int
    public let outputTokens: Int
    public let cacheReadTokens: Int
    public let cacheWriteTokens: Int
    public let reasoningTokens: Int
    /// The store's own id for the call or the message it produced — stable
    /// across re-reads, so a host can de-duplicate on it.
    public let requestID: String?
    /// `true` when the record is a running total for the whole session
    /// rather than one call (Mistral Vibe's unified store keeps nothing
    /// finer). A host summing per-call usage must replace, not add, it.
    public let isSessionTotal: Bool

    public init(
        timestamp: Date?,
        model: String?,
        modelProvider: String? = nil,
        inputTokens: Int,
        outputTokens: Int,
        cacheReadTokens: Int = 0,
        cacheWriteTokens: Int = 0,
        reasoningTokens: Int = 0,
        requestID: String? = nil,
        isSessionTotal: Bool = false
    ) {
        self.timestamp = timestamp
        self.model = model
        self.modelProvider = modelProvider
        self.inputTokens = max(0, inputTokens)
        self.outputTokens = max(0, outputTokens)
        self.cacheReadTokens = max(0, cacheReadTokens)
        self.cacheWriteTokens = max(0, cacheWriteTokens)
        self.reasoningTokens = max(0, reasoningTokens)
        self.requestID = requestID
        self.isSessionTotal = isSessionTotal
    }

    /// The same record with `model` set.
    func withModel(_ model: String?) -> SessionTokenUsage {
        SessionTokenUsage(
            timestamp: timestamp, model: model, modelProvider: modelProvider,
            inputTokens: inputTokens, outputTokens: outputTokens,
            cacheReadTokens: cacheReadTokens, cacheWriteTokens: cacheWriteTokens,
            reasoningTokens: reasoningTokens, requestID: requestID, isSessionTotal: isSessionTotal
        )
    }

    /// Every token the call was billed for, cached or not.
    public var totalTokens: Int {
        inputTokens + outputTokens + cacheReadTokens + cacheWriteTokens + reasoningTokens
    }
}

/// An adapter whose store records token usage per session.
///
/// Opt-in, and deliberately separate from `extractMetadata`: a list row
/// never needs usage, and a cost scanner never needs a title. The records
/// come from the same file (or locator) discovery hands out, in the order
/// the store wrote them, and reading them is bounded the same way a
/// transcript is. A store that records no usage at all does not conform —
/// Cursor's transcripts, for one — so a host can ask `adapter as?
/// SessionUsageReporting` and not be handed invented numbers.
public protocol SessionUsageReporting: SessionProviderAdapter {
    func tokenUsage(fileURL: URL) throws -> [SessionTokenUsage]
}
