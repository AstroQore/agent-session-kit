import Foundation

/// A local session store this package can list, read, resume, and — for the
/// four providers that own their files outright — delete.
///
/// This is the *file layout* axis, not the harness axis: one provider can
/// produce sessions for two harnesses (a `codex` rollout is Codex or
/// ChatGPT Work depending on its `originator`), which is why every summary
/// also carries a `harness`.
///
/// Eleven providers are listed and readable but never deletable, because
/// another running app — or, for Grok Bot and Muse, a server — owns the store; see
/// `supportsDeletion`.
public enum SessionProvider: String, Codable, Sendable, CaseIterable, Hashable {
    case claude
    case claudeCowork
    case codex
    case grok
    case cursor
    case gemini
    case antigravity
    case grokBot
    case muse
    case devin
    case mistralVibe
    case museAgent
    case deepSeekHarness
    case openCode
    case workBuddy

    public var displayName: String {
        switch self {
        case .claude: return HarnessCatalog.claudeCode
        case .claudeCowork: return HarnessCatalog.claudeCowork
        case .codex: return HarnessCatalog.codex
        case .grok: return HarnessCatalog.grokBuild
        case .cursor: return HarnessCatalog.cursor
        case .gemini: return HarnessCatalog.geminiCLI
        case .antigravity: return HarnessCatalog.antigravity
        case .grokBot: return HarnessCatalog.grokBot
        case .muse: return HarnessCatalog.museCode
        case .devin: return HarnessCatalog.devin
        case .mistralVibe: return HarnessCatalog.mistralVibe
        case .museAgent: return HarnessCatalog.museAgent
        case .deepSeekHarness: return HarnessCatalog.deepSeekHarness
        case .openCode: return HarnessCatalog.openCode
        case .workBuddy: return HarnessCatalog.workBuddy
        }
    }

    /// The harness a session of this provider belongs to unless the file
    /// itself says otherwise. Codex has a second answer — a rollout whose
    /// `originator` is `codex_work_desktop` is ChatGPT Work — and so does
    /// WorkBuddy: a session under `~/.codebuddy` is CodeBuddy Code's.
    public var defaultHarness: Harness {
        switch self {
        case .claude: return .claudeCode
        case .claudeCowork: return .claudeCowork
        case .codex: return .codex
        case .grok: return .grokBuild
        case .cursor: return .cursor
        case .gemini: return .geminiCLI
        case .antigravity: return .antigravity
        case .grokBot: return .grokBot
        case .muse: return .museCode
        case .devin: return .devin
        case .mistralVibe: return .mistralVibe
        case .museAgent: return .museAgent
        case .deepSeekHarness: return .deepSeekHarness
        case .openCode: return .openCode
        case .workBuddy: return .workBuddy
        }
    }

    /// Whether this package will ever remove the provider's session files.
    ///
    /// `false` means another running app owns the store and removing from
    /// underneath it is how a store gets corrupted rather than emptied —
    /// AntiGravity's live WAL handles, Cursor's open agent database,
    /// Cowork's transcripts inside Claude.app's own container, and Grok
    /// Bot's replica of conversations that actually live in the cloud,
    /// Muse Code's session directories, which the CLI's own SQLite index
    /// references and a running `muse` holds locks and sockets inside,
    /// Devin's sessions, which are rows in one database the CLI holds open,
    /// Mistral Vibe's session directories, which the CLI indexes, leases,
    /// and nests sub-agent sessions inside, and Muse's conversation cache,
    /// which the running app rewrites and whose conversations live on Meta's
    /// servers, DeepSeek Harness's session directories, which a running
    /// `dsh` holds a `session.lock` inside and whose forks replay a parent's
    /// events, and OpenCode's sessions, which are rows in one database the
    /// app and the CLI hold open.
    /// The adapters fail closed with
    /// `SessionDeleteError.providerIsReadOnly`; this is the same fact
    /// stated where a UI can ask it before offering the action.
    public var supportsDeletion: Bool {
        switch self {
        case .claude, .codex, .grok, .gemini: return true
        case .claudeCowork, .cursor, .antigravity, .grokBot, .muse, .devin, .mistralVibe, .museAgent,
             .deepSeekHarness, .openCode, .workBuddy:
            return false
        }
    }
}

/// One discovered session, described well enough to render a row and
/// act on it without reopening the transcript.
public struct SessionSummary: Identifiable, Hashable, Codable, Sendable {
    /// `messageCount` value used when counting would have required
    /// reading a large file during metadata extraction.
    public static let unknownMessageCount = -1

    public let provider: SessionProvider
    public let sessionID: String
    /// Provider-specific flavor (AntiGravity's `cli` vs IDE surface, for
    /// instance). `nil` when the provider has exactly one shape.
    public let providerVariant: String?
    /// The harness that produced this session — the usage/cost axis of
    /// usage axis, which the provider alone cannot answer for Codex
    /// rollouts. `nil` only for a summary built without one; the index
    /// substitutes `provider.defaultHarness` on write, so an indexed row
    /// always has a value.
    public let harness: Harness?
    /// Raw vendor model id as the session log spelled it, when the metadata
    /// pass could see one cheaply. Display it through
    /// Canonicalize it for *display* if you like; never canonicalize what is
    /// stored, because pricing tables are matched on the upstream label the
    /// provider actually wrote.
    public let model: String?
    public let title: String?
    public let summary: String?
    public let projectDir: String?
    public let createdAt: Date?
    public let lastActiveAt: Date?
    /// Canonical on-disk origin. Part of `id` because the same session
    /// id can legitimately appear under two roots (Claude's
    /// `~/.claude` and `~/.config/claude`).
    public let sourcePath: String
    public let sizeBytes: Int64
    public let messageCount: Int

    public var id: String { "\(provider.rawValue):\(sessionID):\(sourcePath)" }

    /// The archive flag recorded by a Grok Build host card. Older stores
    /// whose summaries do not carry an explicit flag return nil.
    public var isArchived: Bool? {
        switch providerVariant {
        case GrokHostSessionReader.activeVariant: return false
        case GrokHostSessionReader.archivedVariant: return true
        default: return nil
        }
    }

    /// Whether this session can be deleted by `SessionDeleter`.
    ///
    /// Prefer this over `provider.supportsDeletion`: a provider can host both
    /// deletable legacy stores and read-only stores.
    public var supportsDeletion: Bool {
        guard provider.supportsDeletion else { return false }
        if provider == .grok, GrokHostSessionReader.store(of: URL(fileURLWithPath: sourcePath)) != nil {
            return false
        }
        return true
    }

    public var hasKnownMessageCount: Bool { messageCount >= 0 }

    /// The harness to label this row with. Falls back to the provider's
    /// default so a summary assembled outside the index still reads right.
    public var effectiveHarness: Harness { harness ?? provider.defaultHarness }

    /// `providerVariant` prefix for a sub-agent's own session: the rest of
    /// the variant is the parent session's id (`subagent:<parent id>`).
    /// Used by the providers that list a delegated run as a session of its
    /// own — OpenCode's child sessions, DeepSeek Harness's delegations,
    /// Mistral Vibe's unified-store sub-agents — so a host can fold the
    /// child under its parent (see `SessionIndexStore.summaries(provider:
    /// providerVariantPrefix:)`) without a second schema axis. Codex's
    /// guardian rollouts keep their own `auto-review:` prefix.
    public static let subagentVariantPrefix = "subagent:"

    /// `subagent:<id>` for a child of `parentSessionID`.
    public static func subagentVariant(parentSessionID: String) -> String {
        subagentVariantPrefix + parentSessionID
    }

    /// The parent session's id for a row whose `providerVariant` is
    /// `subagent:<id>`; `nil` for every other row.
    public var parentSessionID: String? {
        guard let providerVariant, providerVariant.hasPrefix(Self.subagentVariantPrefix) else { return nil }
        return SessionParsing.string(String(providerVariant.dropFirst(Self.subagentVariantPrefix.count)))
    }

    /// The title an adapter substitutes when the store gave it nothing to
    /// show — AntiGravity's `Conversation 6529ee47…`, Cursor's
    /// `Agent ef677032…` — or `nil` for a provider that leaves an untitled
    /// session's title empty instead.
    ///
    /// Public so a host can recognise the placeholder without copying the
    /// rule: the index stores the text like any other title, and this answers
    /// for a row read back from it as well as for a fresh summary.
    public static func placeholderTitle(provider: SessionProvider, sessionID: String) -> String? {
        switch provider {
        case .antigravity:
            return AntigravitySessionAdapter.fallbackTitle(sessionID: sessionID)
        case .cursor:
            return CursorSessionAdapter.fallbackTitle(agentID: sessionID)
        default:
            return nil
        }
    }

    /// `true` when `title` is the adapter's stand-in rather than anything
    /// the session recorded or said: a host may prefer its own wording, a
    /// first prompt it already has, or an empty cell.
    public var hasPlaceholderTitle: Bool {
        guard let title, let placeholder = Self.placeholderTitle(provider: provider, sessionID: sessionID) else {
            return false
        }
        return title == placeholder
    }

    public init(
        provider: SessionProvider,
        sessionID: String,
        providerVariant: String? = nil,
        harness: Harness? = nil,
        model: String? = nil,
        title: String? = nil,
        summary: String? = nil,
        projectDir: String? = nil,
        createdAt: Date? = nil,
        lastActiveAt: Date? = nil,
        sourcePath: String,
        sizeBytes: Int64 = 0,
        messageCount: Int = SessionSummary.unknownMessageCount
    ) {
        self.provider = provider
        self.sessionID = sessionID
        self.providerVariant = providerVariant
        self.harness = harness
        self.model = model
        self.title = title
        self.summary = summary
        self.projectDir = projectDir
        self.createdAt = createdAt
        self.lastActiveAt = lastActiveAt
        self.sourcePath = sourcePath
        self.sizeBytes = sizeBytes
        self.messageCount = messageCount
    }

    /// Copy with a hydrated title / project directory. Codex resolves
    /// both from a side index after the per-file pass.
    public func withTitle(_ newTitle: String?, projectDir newProjectDir: String? = nil) -> SessionSummary {
        SessionSummary(
            provider: provider,
            sessionID: sessionID,
            providerVariant: providerVariant,
            harness: harness,
            model: model,
            title: newTitle ?? title,
            summary: summary,
            projectDir: newProjectDir ?? projectDir,
            createdAt: createdAt,
            lastActiveAt: lastActiveAt,
            sourcePath: sourcePath,
            sizeBytes: sizeBytes,
            messageCount: messageCount
        )
    }
}

public enum SessionSummaryOrder: String, Sendable, Hashable {
    case recentFirst
    case oldestFirst
    case byProject
}

/// Which parts of an indexed session a text query may match.
///
/// Project paths are intentionally not a search scope: callers have separate
/// include / exclude directory filters, so a path never appears as a
/// surprising content hit.
public enum SessionSearchScope: String, CaseIterable, Codable, Sendable, Hashable {
    case title
    case user
    case assistant
    case system
    case tool

    public static let defaultScopes: Set<Self> = [.title, .user, .assistant]

    var messageRole: SessionRole? {
        switch self {
        case .title: nil
        case .user: .user
        case .assistant: .assistant
        case .system: .system
        case .tool: .tool
        }
    }
}

/// A bounded window from the session index. A UI renders one page at
/// a time instead of publishing every historical session into SwiftUI.
public struct SessionSummaryPage: Sendable, Equatable {
    public let summaries: [SessionSummary]
    public let totalCount: Int
    public let offset: Int
    public let limit: Int

    public init(summaries: [SessionSummary], totalCount: Int, offset: Int, limit: Int) {
        self.summaries = summaries
        self.totalCount = totalCount
        self.offset = offset
        self.limit = limit
    }
}

public enum SessionRole: String, Codable, Sendable, CaseIterable, Hashable {
    case user
    case assistant
    case tool
    case system
    case other
}

public struct SessionMessage: Identifiable, Hashable, Codable, Sendable {
    /// Zero-based position among the messages the adapter kept.
    public let seq: Int
    public let role: SessionRole
    public let text: String
    public let timestamp: Date?

    public var id: Int { seq }

    public init(seq: Int, role: SessionRole, text: String, timestamp: Date?) {
        self.seq = seq
        self.role = role
        self.text = text
        self.timestamp = timestamp
    }
}

public struct TranscriptDocument: Hashable, Codable, Sendable {
    public let messages: [SessionMessage]
    /// Count before any `range` slice, so a paging UI knows the extent.
    public let totalMessageCount: Int
    public let truncated: Bool

    public init(messages: [SessionMessage], totalMessageCount: Int, truncated: Bool) {
        self.messages = messages
        self.totalMessageCount = totalMessageCount
        self.truncated = truncated
    }

    public static let empty = TranscriptDocument(messages: [], totalMessageCount: 0, truncated: false)
}

/// A delete described as data, not as a closure.
///
/// The plan carries both what to remove and what the deleter must
/// re-assert immediately before removing it: re-parse
/// `validationSourcePath` and require the session id to still be
/// `expectedSessionID`. Keeping the re-assertion inputs in the plan
/// means a plan can be built, shown to the user, and executed later
/// without the executor trusting the stale summary it came from.
public struct SessionDeletionPlan: Hashable, Codable, Sendable {
    public let provider: SessionProvider
    public let pathsToRemove: [String]
    /// File the deleter re-parses to confirm identity. Must itself be
    /// inside one of the provider roots.
    public let validationSourcePath: String
    public let expectedSessionID: String

    public init(
        provider: SessionProvider,
        pathsToRemove: [String],
        validationSourcePath: String,
        expectedSessionID: String
    ) {
        self.provider = provider
        self.pathsToRemove = pathsToRemove
        self.validationSourcePath = validationSourcePath
        self.expectedSessionID = expectedSessionID
    }
}

public enum SessionDeleteError: Error, Hashable, Codable, Sendable {
    /// No adapter is registered for this provider at all.
    case unsupportedProvider
    /// An adapter exists, and refuses by policy: another running app owns
    /// this store. See `SessionProvider.supportsDeletion`.
    case providerIsReadOnly(SessionProvider)
    /// A path in the plan resolves outside every provider root.
    case pathEscapesProviderRoot
    /// The removal target is itself a symlink; following it would
    /// delete something the provider never wrote.
    case symlinkedTarget
    /// Re-parsing the validation file produced a different session id.
    case sessionIDMismatch
    /// The validation file could not be re-parsed at all.
    case validationUnreadable
    case removalFailed(String)

    public var message: String {
        switch self {
        case .unsupportedProvider:
            return "Deleting sessions is not supported for this provider."
        case let .providerIsReadOnly(provider):
            switch provider {
            case .antigravity:
                return "AntiGravity keeps its conversation databases open; delete from the IDE."
            case .claudeCowork:
                return "Cowork sessions live inside Claude.app's container and are never removed."
            case .cursor:
                return "Cursor keeps its session store open; delete from Cursor itself."
            case .grokBot:
                return "Grok Bot sessions are the app's own cloud cache; manage them in Grok Bot."
            case .muse:
                return "Muse Code indexes its own sessions; remove them from the muse CLI."
            case .devin:
                return "Devin keeps every session in one live database; remove them with devin rm."
            case .mistralVibe:
                return "Mistral Vibe indexes and leases its own sessions; manage them from the vibe CLI."
            case .museAgent:
                return "Muse sessions are the app's own cloud cache; manage them in Muse."
            case .deepSeekHarness:
                return "DeepSeek Harness locks and replays its own sessions; manage them from dsh."
            case .openCode:
                return "OpenCode keeps every session in one live database; manage them in OpenCode."
            case .workBuddy:
                return "WorkBuddy owns its session store; manage sessions in WorkBuddy."
            case .claude, .codex, .grok, .gemini:
                return "Deleting sessions is not supported for this provider."
            }
        case .pathEscapesProviderRoot:
            return "Refused: the target resolves outside the provider's session directory."
        case .symlinkedTarget:
            return "Refused: the target is a symbolic link."
        case .sessionIDMismatch:
            return "Refused: the file on disk no longer matches this session."
        case .validationUnreadable:
            return "Refused: the session file could not be re-read for verification."
        case let .removalFailed(reason):
            return "Removal failed: \(reason)"
        }
    }
}

extension SessionDeleteError: LocalizedError {
    public var errorDescription: String? { message }
}

public struct SessionDeleteOutcome: Hashable, Sendable {
    public let summary: SessionSummary
    public let success: Bool
    public let failureReason: SessionDeleteError?

    public init(summary: SessionSummary, success: Bool, failureReason: SessionDeleteError?) {
        self.summary = summary
        self.success = success
        self.failureReason = failureReason
    }

    public static func succeeded(_ summary: SessionSummary) -> SessionDeleteOutcome {
        SessionDeleteOutcome(summary: summary, success: true, failureReason: nil)
    }

    public static func failed(_ summary: SessionSummary, _ reason: SessionDeleteError) -> SessionDeleteOutcome {
        SessionDeleteOutcome(summary: summary, success: false, failureReason: reason)
    }
}
