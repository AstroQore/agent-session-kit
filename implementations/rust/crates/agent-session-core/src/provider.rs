use serde::{Deserialize, Serialize};

/// Mirror of the Swift `SessionProvider` enum. Raw values are storage keys in
/// `session_index.sqlite3` — they must match the Swift implementation
/// byte-for-byte and never change without a coordinated schema note.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum SessionProvider {
    #[serde(rename = "claude")]
    Claude,
    #[serde(rename = "claudeCowork")]
    ClaudeCowork,
    #[serde(rename = "codex")]
    Codex,
    #[serde(rename = "grok")]
    Grok,
    #[serde(rename = "cursor")]
    Cursor,
    #[serde(rename = "gemini")]
    Gemini,
    #[serde(rename = "antigravity")]
    Antigravity,
    #[serde(rename = "grokBot")]
    GrokBot,
    #[serde(rename = "muse")]
    Muse,
    #[serde(rename = "devin")]
    Devin,
    #[serde(rename = "mistralVibe")]
    MistralVibe,
    #[serde(rename = "museAgent")]
    MuseAgent,
    #[serde(rename = "deepSeekHarness")]
    DeepSeekHarness,
    #[serde(rename = "openCode")]
    OpenCode,
    #[serde(rename = "workBuddy")]
    WorkBuddy,
}

impl SessionProvider {
    pub const ALL: [SessionProvider; 15] = [
        SessionProvider::Claude,
        SessionProvider::ClaudeCowork,
        SessionProvider::Codex,
        SessionProvider::Grok,
        SessionProvider::Cursor,
        SessionProvider::Gemini,
        SessionProvider::Antigravity,
        SessionProvider::GrokBot,
        SessionProvider::Muse,
        SessionProvider::Devin,
        SessionProvider::MistralVibe,
        SessionProvider::MuseAgent,
        SessionProvider::DeepSeekHarness,
        SessionProvider::OpenCode,
        SessionProvider::WorkBuddy,
    ];

    /// Storage raw value — identical to Swift's `rawValue`.
    pub fn raw_value(self) -> &'static str {
        match self {
            SessionProvider::Claude => "claude",
            SessionProvider::ClaudeCowork => "claudeCowork",
            SessionProvider::Codex => "codex",
            SessionProvider::Grok => "grok",
            SessionProvider::Cursor => "cursor",
            SessionProvider::Gemini => "gemini",
            SessionProvider::Antigravity => "antigravity",
            SessionProvider::GrokBot => "grokBot",
            SessionProvider::Muse => "muse",
            SessionProvider::Devin => "devin",
            SessionProvider::MistralVibe => "mistralVibe",
            SessionProvider::MuseAgent => "museAgent",
            SessionProvider::DeepSeekHarness => "deepSeekHarness",
            SessionProvider::OpenCode => "openCode",
            SessionProvider::WorkBuddy => "workBuddy",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.iter().copied().find(|p| p.raw_value() == raw)
    }

    /// Harness display name — mirrors `HarnessCatalog` on the Swift side.
    /// (Codex sessions with the ChatGPT Work originator carry the harness
    /// column value "ChatGPT Work" in the index; this mapping is the default
    /// per provider.)
    pub fn default_harness(self) -> &'static str {
        match self {
            SessionProvider::Claude => "Claude Code",
            SessionProvider::ClaudeCowork => "Claude Cowork",
            SessionProvider::Codex => "Codex",
            SessionProvider::Grok => "Grok Build",
            SessionProvider::Cursor => "Cursor",
            SessionProvider::Gemini => "Gemini CLI",
            SessionProvider::Antigravity => "AntiGravity",
            SessionProvider::GrokBot => "Grok Bot",
            SessionProvider::Muse => "Muse Code",
            SessionProvider::Devin => "Devin",
            SessionProvider::MistralVibe => "Mistral Vibe",
            SessionProvider::MuseAgent => "Muse",
            SessionProvider::DeepSeekHarness => "DeepSeek Harness",
            SessionProvider::OpenCode => "OpenCode",
            // A `~/.codebuddy` session carries the "CodeBuddy Code" harness
            // in its own row; this is the provider default.
            SessionProvider::WorkBuddy => "WorkBuddy",
        }
    }

    /// The stand-in title the Swift adapters write when a store gave them
    /// nothing to show, or `None` for a provider that has none. Mirrors
    /// Swift `SessionSummary.placeholderTitle(provider:sessionID:)`.
    pub fn placeholder_title(self, session_id: &str) -> Option<String> {
        let head = session_id.split('-').next().unwrap_or(session_id);
        let head: String = head.chars().take(8).collect();
        match self {
            SessionProvider::Antigravity => Some(format!("Conversation {head}…")),
            SessionProvider::Cursor => Some(format!("Agent {head}…")),
            _ => None,
        }
    }

    /// Mirrors Swift `SessionProvider.supportsDeletion` — kept here so a
    /// future deletion feature fails closed for the read-only stores even if
    /// the UI forgets to check.
    pub fn supports_deletion(self) -> bool {
        matches!(
            self,
            SessionProvider::Claude
                | SessionProvider::Codex
                | SessionProvider::Grok
                | SessionProvider::Gemini
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn raw_values_round_trip_and_match_serde() {
        for provider in SessionProvider::ALL {
            assert_eq!(
                SessionProvider::from_raw(provider.raw_value()),
                Some(provider)
            );
            assert_eq!(
                serde_json::to_string(&provider).unwrap(),
                format!("\"{}\"", provider.raw_value())
            );
        }
        assert_eq!(SessionProvider::Devin.raw_value(), "devin");
        assert_eq!(SessionProvider::MistralVibe.raw_value(), "mistralVibe");
        assert_eq!(SessionProvider::Devin.default_harness(), "Devin");
        assert_eq!(
            SessionProvider::MistralVibe.default_harness(),
            "Mistral Vibe"
        );
        assert_eq!(SessionProvider::MuseAgent.raw_value(), "museAgent");
        assert_eq!(SessionProvider::MuseAgent.default_harness(), "Muse");
        assert_eq!(
            serde_json::from_str::<SessionProvider>("\"museAgent\"").unwrap(),
            SessionProvider::MuseAgent
        );
        // Muse (the desktop agent app) and Muse Code (the `muse` CLI) are
        // different stores and must never collapse onto one key.
        assert_ne!(
            SessionProvider::Muse.raw_value(),
            SessionProvider::MuseAgent.raw_value()
        );
        assert_ne!(
            SessionProvider::Muse.default_harness(),
            SessionProvider::MuseAgent.default_harness()
        );
    }

    #[test]
    fn read_only_providers_refuse_deletion() {
        for provider in [
            SessionProvider::ClaudeCowork,
            SessionProvider::Cursor,
            SessionProvider::Antigravity,
            SessionProvider::GrokBot,
            SessionProvider::Muse,
            SessionProvider::Devin,
            SessionProvider::MistralVibe,
            SessionProvider::MuseAgent,
            SessionProvider::DeepSeekHarness,
            SessionProvider::OpenCode,
            SessionProvider::WorkBuddy,
        ] {
            assert!(!provider.supports_deletion(), "{provider:?}");
        }
    }
}

/// `contracts/providers/session-providers.json` is the shared naming
/// contract; Swift's `SessionProviderContractTests` reads the same file.
#[cfg(test)]
mod contract_tests {
    use super::*;
    use crate::resume;

    fn contract() -> serde_json::Value {
        serde_json::from_str(include_str!(
            "../../../../../contracts/providers/session-providers.json"
        ))
        .unwrap()
    }

    #[test]
    fn providers_match_the_contract() {
        let contract = contract();
        let providers = contract["providers"].as_array().unwrap();
        let raw: Vec<&str> = providers
            .iter()
            .map(|p| p["rawValue"].as_str().unwrap())
            .collect();
        let ours: Vec<&str> = SessionProvider::ALL.iter().map(|p| p.raw_value()).collect();
        assert_eq!(ours, raw);

        let harnesses = contract["harnesses"].as_array().unwrap();
        for entry in providers {
            let provider = SessionProvider::from_raw(entry["rawValue"].as_str().unwrap()).unwrap();
            let harness_raw = entry["defaultHarness"].as_str().unwrap();
            let display = harnesses
                .iter()
                .find(|h| h["rawValue"].as_str() == Some(harness_raw))
                .and_then(|h| h["displayName"].as_str())
                .unwrap();
            assert_eq!(provider.default_harness(), display, "{provider:?}");
            assert_eq!(
                provider.supports_deletion(),
                entry["supportsDeletion"].as_bool().unwrap(),
                "{provider:?}"
            );

            let uuid = entry["sessionIDCharset"].as_str() == Some("uuid");
            let probe = if uuid {
                "6529ee47-1111-2222-3333-444455556666"
            } else {
                "ses_A.b-1"
            };
            let variant = (provider == SessionProvider::Antigravity)
                .then_some(resume::ANTIGRAVITY_CLI_VARIANT);
            let expected = entry["resume"].as_str().map(|r| r.replace("{id}", probe));
            assert_eq!(
                resume::command(provider, probe, variant).ok(),
                expected,
                "{provider:?}"
            );
            if uuid {
                assert!(resume::command(provider, "ses_A", variant).is_err());
            }
            let placeholder = entry["placeholderTitle"]
                .as_str()
                .map(|t| t.replace("{id8}", "6529ee47"));
            assert_eq!(
                provider.placeholder_title("6529ee47-1111-2222"),
                placeholder,
                "{provider:?}"
            );
        }
        assert_eq!(
            contract["subagentVariantPrefix"].as_str(),
            Some(crate::index::SUBAGENT_VARIANT_PREFIX)
        );
    }
}
