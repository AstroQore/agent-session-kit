import Foundation

/// The providers whose sessions are rows in one shared database rather than
/// files, and how the index treats their locators (`<database>/<session id>`):
/// containment is checked against the database file, a refresh does not
/// `stat` the locator for its mtime, and a session missing from discovery is
/// confirmed missing by asking the database, not the file system.
enum SessionStoreLocator {
    /// Providers whose every session is a database row.
    static func isDatabaseBacked(_ provider: SessionProvider) -> Bool {
        switch provider {
        case .devin, .openCode: return true
        default: return false
        }
    }

    /// The database and session id a locator names, or `nil` for an
    /// ordinary file (WorkBuddy mixes both).
    static func locate(provider: SessionProvider, url: URL) -> (database: URL, sessionID: String)? {
        switch provider {
        case .devin: return DevinSessionAdapter.locate(url)
        case .openCode: return OpenCodeSessionAdapter.locate(url)
        case .workBuddy: return WorkBuddySessionAdapter.locate(url)
        default: return nil
        }
    }

    /// The file on disk a source stands for: the database for a row
    /// locator, the URL itself otherwise, `nil` for a provider whose
    /// sessions are only ever rows and whose URL does not parse as one.
    static func physicalFile(provider: SessionProvider, url: URL) -> URL? {
        if let locator = locate(provider: provider, url: url) { return locator.database }
        return isDatabaseBacked(provider) ? nil : url
    }

    static func isRowLocator(provider: SessionProvider, url: URL) -> Bool {
        locate(provider: provider, url: url) != nil
    }

    /// Whether a source discovery no longer hands out, but which is still on
    /// disk, has been replaced by another source for the same session — or
    /// was never a session at all and an earlier build listed it anyway (a
    /// Claude workflow journal). The index prunes such a row the way it
    /// prunes a deleted file, so a session keeps one row across the switch;
    /// nothing in the v5 schema changes.
    static func isSuperseded(provider: SessionProvider, path: String) -> Bool {
        let url = URL(fileURLWithPath: path)
        switch provider {
        case .deepSeekHarness:
            guard DeepSeekHarnessSessionAdapter.formatVersion(ofFileName: url.lastPathComponent) != nil,
                  let current = DeepSeekHarnessSessionAdapter.sessionFile(in: url.deletingLastPathComponent())
            else { return false }
            return current.standardizedFileURL.path != url.standardizedFileURL.path
        case .claude:
            // Earlier builds listed a workflow journal under a session's
            // `subagents/` directory as a session of its own.
            return ClaudeSessionAdapter.isInSubagentSidecar(url)
        case .cursor:
            return CursorAgentTranscript.isTranscript(url) && CursorAgentTranscript.hasStore(forTranscript: url)
        case .mistralVibe:
            return MistralVibeSessionAdapter.legacySessionMovedToUnified(messages: url)
        case .workBuddy:
            guard let (database, sessionID) = WorkBuddySessionAdapter.locate(url) else { return false }
            return supersededRowIDs(provider: provider, database: database).contains(sessionID)
        default:
            return false
        }
    }

    /// `isSuperseded` for every row locator of one database at once: the
    /// ids whose row discovery skips because another source now stands for
    /// the session (WorkBuddy lists a session's log over its row).
    static func supersededRowIDs(provider: SessionProvider, database: URL) -> Set<String> {
        switch provider {
        case .workBuddy:
            return WorkBuddySessionAdapter.sessionIDsSupersededByLogs(database: database)
        default:
            return []
        }
    }

    /// Whether the row behind a locator is still one discovery would list.
    static func sessionIsListed(provider: SessionProvider, handle: OpaquePointer, sessionID: String) throws -> Bool {
        switch provider {
        case .devin:
            return try DevinSessionAdapter.sessionRow(handle, sessionID: sessionID)?.isHidden == false
        case .openCode:
            return try OpenCodeSessionAdapter.sessionExists(handle, sessionID: sessionID)
        case .workBuddy:
            return try WorkBuddySessionAdapter.sessionIsListed(handle, sessionID: sessionID)
        default:
            return true
        }
    }
}
