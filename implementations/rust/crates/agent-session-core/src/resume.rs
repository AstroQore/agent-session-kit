//! Mirror of Swift `SessionResumeCommandBuilder`. Pure string construction —
//! nothing here spawns a process. The host decides whether to copy the line
//! to the clipboard or hand it to a terminal.

use crate::error::SessionCoreError;
use crate::provider::SessionProvider;

pub const ANTIGRAVITY_CLI_VARIANT: &str = "cli";
const MAX_SESSION_ID_LENGTH: usize = 200;

/// Builds the shell command that reopens a session in its own CLI.
pub fn command(
    provider: SessionProvider,
    session_id: &str,
    variant: Option<&str>,
) -> Result<String, SessionCoreError> {
    let id = session_id.trim();
    if !is_valid(id, provider) {
        return Err(SessionCoreError::InvalidSessionId);
    }
    match provider {
        SessionProvider::Claude => Ok(format!("claude --resume {id}")),
        SessionProvider::Codex => Ok(format!("codex resume {id}")),
        SessionProvider::Grok => Ok(format!("grok --resume {id}")),
        SessionProvider::Gemini => Ok(format!("gemini --resume {id}")),
        SessionProvider::Antigravity => {
            // Only the CLI surface takes a conversation id; the IDE sessions
            // have no documented command-line entry point.
            if variant != Some(ANTIGRAVITY_CLI_VARIANT) {
                return Err(SessionCoreError::ResumeUnavailable);
            }
            Ok(format!("agy --conversation {id}"))
        }
        SessionProvider::Muse => Ok(format!("muse resume {id}")),
        SessionProvider::Devin => Ok(format!("devin --resume {id}")),
        SessionProvider::MistralVibe => Ok(format!("vibe --resume {id}")),
        SessionProvider::OpenCode => Ok(format!("opencode --session {id}")),
        SessionProvider::ClaudeCowork
        | SessionProvider::Cursor
        | SessionProvider::GrokBot
        | SessionProvider::MuseAgent
        | SessionProvider::DeepSeekHarness
        | SessionProvider::WorkBuddy => {
            // Cowork runs inside Claude.app and Cursor's agents inside Cursor;
            // neither publishes a "reopen this conversation" command. Grok Bot
            // has no CLI at all, and Muse's agent runs in a VM on Meta's
            // servers. DeepSeek Harness documents `--resume` only for an
            // optional terminal profile that may not be installed.
            Err(SessionCoreError::ResumeUnavailable)
        }
    }
}

/// Builds a POSIX-shell-only `cd '<dir>' && <command>` line.
///
/// This is intentionally not a cross-platform launcher. Windows hosts must
/// pass the command and working directory as process arguments, or implement
/// quoting for their selected shell.
pub fn posix_shell_line(cwd: Option<&str>, command: &str) -> String {
    match cwd {
        Some(dir) if !dir.trim().is_empty() => {
            format!("cd {} && {command}", posix_single_quoted(dir))
        }
        _ => command.to_string(),
    }
}

/// Backward-compatible alias for [`posix_shell_line`].
///
/// Deprecated because its old generic name made POSIX quoting look safe for
/// Windows shell launchers.
#[deprecated(note = "use posix_shell_line; Windows hosts must not reuse POSIX shell quoting")]
pub fn shell_line(cwd: Option<&str>, command: &str) -> String {
    posix_shell_line(cwd, command)
}

/// POSIX single-quoting: everything between the quotes is literal, and an
/// embedded quote is spelled `'\''` — close, escape, reopen.
pub fn posix_single_quoted(value: &str) -> String {
    format!("'{}'", value.replace('\'', "'\\''"))
}

fn is_valid(id: &str, provider: SessionProvider) -> bool {
    if id.is_empty() || id.chars().count() > MAX_SESSION_ID_LENGTH {
        return false;
    }
    match provider {
        SessionProvider::Claude
        | SessionProvider::ClaudeCowork
        | SessionProvider::Codex
        | SessionProvider::Cursor
        | SessionProvider::Antigravity
        | SessionProvider::GrokBot
        | SessionProvider::Muse
        | SessionProvider::MistralVibe => id.chars().all(|c| c.is_ascii_hexdigit() || c == '-'),
        // Devin names a session with a word pair (`quiet-harbor`), not a UUID;
        // Muse's is its cache file's stem (`hatch-main`).
        SessionProvider::Grok
        | SessionProvider::Gemini
        | SessionProvider::Devin
        | SessionProvider::MuseAgent
        | SessionProvider::DeepSeekHarness
        | SessionProvider::OpenCode
        | SessionProvider::WorkBuddy => id
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-')),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn builds_known_commands() {
        assert_eq!(
            command(
                SessionProvider::Codex,
                "0199a2b3-1111-2222-3333-444455556666",
                None
            )
            .unwrap(),
            "codex resume 0199a2b3-1111-2222-3333-444455556666"
        );
        assert_eq!(
            command(SessionProvider::Claude, "ABCDEF01-2345", None).unwrap(),
            "claude --resume ABCDEF01-2345"
        );
        assert_eq!(
            command(
                SessionProvider::Antigravity,
                "abc123",
                Some(ANTIGRAVITY_CLI_VARIANT)
            )
            .unwrap(),
            "agy --conversation abc123"
        );
        assert_eq!(
            command(
                SessionProvider::Muse,
                "01a0ac0d-5355-7c41-bc77-3b55f0e77ea1",
                None
            )
            .unwrap(),
            "muse resume 01a0ac0d-5355-7c41-bc77-3b55f0e77ea1"
        );
        assert_eq!(
            command(SessionProvider::Devin, "quiet-harbor", None).unwrap(),
            "devin --resume quiet-harbor"
        );
        assert_eq!(
            command(
                SessionProvider::MistralVibe,
                "5c0ffee1-7a1b-4c2d-8e3f-0123456789ab",
                None
            )
            .unwrap(),
            "vibe --resume 5c0ffee1-7a1b-4c2d-8e3f-0123456789ab"
        );
    }

    #[test]
    fn new_providers_resume_or_refuse_like_swift() {
        assert_eq!(
            command(SessionProvider::OpenCode, "ses_0000example0000Ab", None).unwrap(),
            "opencode --session ses_0000example0000Ab"
        );
        assert!(matches!(
            command(
                SessionProvider::DeepSeekHarness,
                "session-5c0ffee1-7a1b-4c2d-8e3f-0123456789ab",
                None
            ),
            Err(SessionCoreError::ResumeUnavailable)
        ));
        assert!(matches!(
            command(SessionProvider::OpenCode, "ses_x; rm -rf /", None),
            Err(SessionCoreError::InvalidSessionId)
        ));
    }

    #[test]
    fn refuses_unresumable_and_invalid() {
        assert!(matches!(
            command(SessionProvider::Cursor, "abc", None),
            Err(SessionCoreError::ResumeUnavailable)
        ));
        assert!(matches!(
            command(SessionProvider::Antigravity, "abc123", None),
            Err(SessionCoreError::ResumeUnavailable)
        ));
        assert!(matches!(
            command(SessionProvider::Codex, "abc; rm -rf /", None),
            Err(SessionCoreError::InvalidSessionId)
        ));
        assert!(matches!(
            command(SessionProvider::Codex, "", None),
            Err(SessionCoreError::InvalidSessionId)
        ));
        assert!(matches!(
            command(SessionProvider::MistralVibe, "quiet-harbor", None),
            Err(SessionCoreError::InvalidSessionId)
        ));
        assert!(matches!(
            command(SessionProvider::Devin, "quiet harbor; rm -rf /", None),
            Err(SessionCoreError::InvalidSessionId)
        ));
        assert!(matches!(
            command(SessionProvider::MuseAgent, "hatch-main", None),
            Err(SessionCoreError::ResumeUnavailable)
        ));
        assert!(matches!(
            command(SessionProvider::MuseAgent, "hatch main; rm -rf /", None),
            Err(SessionCoreError::InvalidSessionId)
        ));
    }

    #[test]
    fn posix_shell_line_quotes_cwd() {
        assert_eq!(
            posix_shell_line(Some("/tmp/it's here"), "codex resume x"),
            "cd '/tmp/it'\\''s here' && codex resume x"
        );
        assert_eq!(posix_shell_line(None, "codex resume x"), "codex resume x");
        assert_eq!(
            posix_shell_line(Some("  "), "codex resume x"),
            "codex resume x"
        );
    }

    #[allow(deprecated)]
    #[test]
    fn deprecated_shell_line_alias_remains_posix_compatible() {
        assert_eq!(
            shell_line(Some("/tmp/it's here"), "codex resume x"),
            posix_shell_line(Some("/tmp/it's here"), "codex resume x")
        );
    }
}
