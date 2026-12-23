# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project
adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.17.0] - 2026-12-24

The Swift reader now finds the two stores Grok Build writes today: the
unified CLI's `~/.grok/agent-host` and the desktop app's
`~/.grok/agent-host-daemon`. Their sessions are listed, indexed and read from
the host metadata and the main JSONL export; the older Grok and Cursor stores
read as before. A host that pins this version should read "What a host has to
change" below before it bumps.

### Added

- Unified Grok Build CLI sessions stay `grok` / `grokBuild`; desktop sessions
  stay `cursor` / `cursor` and offer no CLI resume command. A session whose
  metadata id differs from its directory name is refused, and one with no
  export is listed with its summary alone.
- `SessionProviderAdapter.transcriptFileURL(for:)`: the file a session's
  transcript is read from, which for these stores is not `sourcePath`. For a
  database-row locator a non-nil answer does not mean a file exists.
- `SessionProviderAdapter.supportsDeletion(for:)`: whether one session can be
  deleted. Unified CLI and desktop sessions cannot.
- `SessionSummary.isArchived`, set from the host metadata.
- A discovery result says when it stopped at the session or project limit, so
  a host can tell "no transcript" from "not scanned".

### Changed

- A desktop session that the app migrated from an older Cursor store replaces
  its old index row only when the lineage is certain: the migration mark, the
  exact id, exactly one old source across both old formats, and an export
  shown to contain the old transcript. Anything less keeps both rows.
- Host transcripts are read within a byte, line and line-length budget. A page
  stops early, a truncated transcript says so, and a total that was not
  counted is reported as unknown.
- A line with the user role that holds only injected context blocks
  (`<dynamic_tools>` and the like) is a system line and stays out of
  user-scoped search.
- The fingerprint of a host session covers which file its transcript came
  from, so sessions from these two stores are read once more after the
  upgrade.

### What a host has to change

- Read transcripts through `transcriptFileURL(for:)`. Anything that measures,
  watches or versions `sourcePath` sees only a small metadata file for these
  sessions.
- Ask `supportsDeletion(for:)` per session instead of per provider.
- A migrated desktop session appears under a new `source_path` while its old
  one goes away: a cache keyed by path treats it as a removal and an addition.

## [0.16.1] - 2026-12-22

The `0.16.0` tag was pushed onto the 0.15.0 commit by mistake and never
released; this is the first release of these changes.

Session lists get cleaner and better titled. Claude Code workflow journals
stop showing up as sessions, Codex threads pick up the names Codex gives
them while the host runs, and untitled Codex rollouts find their first
prompt. Bounded index passes also stop leaving large-headed Codex rollouts
for a full pass. Additions only: a defaulted `revalidationInterval` on
`CodexTitleHydrator`'s `init`, `JSONLHeadTail.headLines(url:count:guaranteedCount:softMaxBytes:)`,
and a `session_index_meta` key, `codex_title_backfill`, that readers may
ignore.

### Fixed

- **Claude Code workflow journals are no longer sessions.** Discovery
  skipped only `agent-*.jsonl` below a session's `subagents/` directory, so
  each workflow run's `subagents/workflows/wf_<run>/journal.jsonl` (run
  events, no conversation) was indexed as a session — named `journal`, or
  under its parent's id so one id pointed at two files. Nothing below
  `<session id>/subagents/` is discovered now, and the next completed
  refresh prunes the rows an earlier build wrote, although the journals
  are still on disk.
- **Codex titles follow Codex's own index.** `CodexTitleHydrator` loaded
  `session_index.jsonl` and the state database once per process and never
  again (`invalidate()` had no caller), so every thread named after the
  host started kept no title. The merge now re-stats both sources (the
  database with its `-wal`) at most once per `revalidationInterval`
  (default 5 s, a new defaulted `init` parameter) and reloads only when one
  moved.
  A reload adds to what the process already loaded, so a source that
  cannot be read for a moment (Codex holding the database) no longer
  drops titles until that source next moves.
- **Codex fallback titles look past the rollout preamble.** A current
  rollout writes `session_meta`, settings, developer, world-state and
  turn-context records first, and the first user message lands around line
  13 — past the ten-line head the title fallback searched. The header,
  timestamps and model still come from those ten lines; the prompt search
  goes on to 40 lines, inside the caller's `headByteLimit` or, without one,
  512 KiB, and keeps `HumanPromptText`'s filtering. It reads past the ten
  lines only when they hold no prompt, continuing from where they ended, so a
  rollout whose prompt is already there costs no more than before. The Rust
  lane's `discover_codex` does the same: ten head records, and only without a
  title on to 40 (inside its existing 1 MiB bound).
- **Untitled Codex rows are re-read once.** Rows an earlier build indexed
  without a title rarely see their rollout change again, so the first
  refresh after upgrading clears their cursors (recorded under the
  `codex_title_backfill` key in `session_index_meta`, which readers may
  ignore) and the following passes re-read them within their usual budgets.
- **Bounded passes no longer starve Codex rollouts with a large head.** A
  guardian rollout that Codex Desktop forks with its parent's history
  (`subagent_history_start_ordinal`) carries that history as its second
  record, often larger than a host's metadata head budget. The Codex
  adapter defers such a bounded read, and only a full pass revisited a
  deferred source — so in a host that runs bounded passes and full passes
  only on request, these rollouts never reached the index. When a read
  plan's metadata throws `SessionIndexReadDeferred`, a bounded pass now
  reads the metadata with the adapter's unbounded `extractMetadata(fileURL:)`
  if the remaining budget covers the plain source's whole size (charged
  against `maxBytes`, capped by `maxFileBytes`). When only the rest of the
  batch's budget falls short, the batch ends there, as it does for a plan
  that does not fit, and the next batch (`nextCandidateOffset`) starts at that
  source; when not even a fresh batch could pay for both reads, it defers as
  before.

## [0.15.0] - 2026-12-13

The stdio bridge outlives its socket connection. A host that links this
version no longer loses an MCP client's whole session when the app restarts,
updates, or reclaims an idle client. The default behaviour of
`MCPStdioBridge.run` changes: it returns when the client closes stdin, not
when the socket closes. Pass `reconnectTimeout: nil` to keep the old exit.

### Changed

- **`MCPStdioBridge` reconnects on demand.** The bridge used to exit zero as
  soon as the app closed the socket, on the assumption that this meant the
  app had quit. It also happens when the app restarts or updates, and when
  `MCPSocketServer` reclaims an idle client (`idleTimeout`) — and MCP clients
  such as Claude Code and Codex do not respawn a stdio server that exits
  mid-session, so every later tool call failed (`Transport closed`,
  `MCP server … is not connected`) until the user started a new session. The
  bridge now stays alive without a connection, holding no client slot, and
  connects again when the client sends its next line. The client's
  `initialize` request and `notifications/initialized` are replayed on each
  new connection; that `initialize` response is not forwarded again.
- **Requests the app cannot answer get a JSON-RPC error.** A request sent
  while the app is away waits up to `reconnectTimeout`, then is answered with
  `notRunningMessage` as error `-32097`; later requests fail at once until a
  connection succeeds. A request the app had taken but not answered when the
  connection closed is answered with `connectionLostMessage` as `-32096` and
  is not sent again. A full listener on reconnect answers with `-32098` and
  `connectionLimitMessage`. Failing to connect at start, and a full listener
  at start, still exit 1 and 2 with the message on stderr.
- The bridge reads the `id` and `method` of each line to know which requests
  are unanswered. Lines are still forwarded byte for byte, and a line that is
  not JSON is forwarded untouched. A line cut off by a closing connection is
  dropped instead of being glued to the next message.

### Added

- `MCPStdioBridgeConfig.reconnectTimeout` (default 5 s; `nil` restores the
  one-connection bridge) and `MCPStdioBridgeConfig.connectionLostMessage`.
  Both have defaults, so existing initializer calls compile unchanged.

## [0.14.0] - 2026-11-30

Cursor's new agent transcripts, Mistral Vibe 3.1's unified store, and three
new providers — DeepSeek Harness, OpenCode, and WorkBuddy / CodeBuddy Code —
are listed, read, and searched. New provider and harness raw values
(`deepSeekHarness`, `openCode`, `workBuddy`, and harness `codeBuddy`) land in
host caches; hosts with an exhaustive `switch` over `SessionProvider`,
`Harness`, or `SessionParseError` must add the new cases. The session-index storage contract is unchanged (still v5).

### Added

- **Cursor agent transcripts.** Since 2026-10 Cursor writes agent
  conversations to `~/.cursor/projects/<slug>/agent-transcripts/<id>/<id>.jsonl`
  and no longer creates `~/.cursor/chats/**/store.db`. `CursorSessionAdapter`
  lists both under `SessionProvider.cursor`; when an agent id has both, the
  store is listed and the transcript skipped. Prompts lose Cursor's
  `<timestamp>` / `<user_query>` envelope (the timestamp dates the message),
  tool calls become `.tool` messages, and an errored turn end a `.system` one.
  The project directory comes from the project's `.workspace-trusted` marker,
  and only when it slugs back to the folder's name (`CursorAgentTranscript.
  projectSlug(forWorkspacePath:)`: every non-alphanumeric run becomes one
  `-`). The format records no model, no usage, and no tool results; those stay
  empty. Sub-agent transcripts (`<id>/subagents/`) are not listed.
- **`CursorPromptEnvelope`** — the prompt envelope parser, promoted from
  `AgentSessionLive.CursorPromptText` (which now forwards to it).
- **Mistral Vibe unified store.** Vibe 3.1's `~/.vibe/logs/session/unified/<id>/`
  sessions list beside the legacy ones under `SessionProvider.mistralVibe`.
  The session file is the directory's `CURRENT` pointer; metadata comes from
  the current generation's `projection-state.json` and `runtime-state.json`
  (and `meta.json` when present); the transcript is the projection's
  `harness.public-session-state/v1` history (content-addressed chunks, each
  checked against its SHA-256 name) plus the journal's in-flight
  `append_entry` records. A `store_format` other than
  `mistral.vibe.unified-session-store/v1` still lists; its transcript throws
  the new `SessionParseError.unsupportedVersion`. Sub-agents are listed with
  `subagent:<parent id>` in `providerVariant`.
- **`DeepSeekHarnessSessionAdapter`** — `SessionProvider.deepSeekHarness` /
  `Harness.deepSeekHarness` ("DeepSeek Harness"): the `dsh` CLI and app,
  `~/.dsh/sessions/<cwd>/<id>/session[.v<N>].jsonl[.zstd]` (newest format file
  only; multi-frame zstd, a frame still being appended tolerated). Title from
  `session/title`, else the first typed prompt; model from the reply's own
  response; a fork's inherited events (`session/end-seed`, or `seedLength`
  before format 2) are dropped from transcript and usage; delegated sessions
  carry `subagent:<parent id>`. Read-only, no resume command.
- **`OpenCodeSessionAdapter`** — `SessionProvider.openCode` /
  `Harness.openCode` ("OpenCode"): one SQLite database,
  `~/.local/share/opencode/opencode.db`, addressed per row like Devin
  (`…/opencode.db/<session id>`). Reads `session` (and `session_v2` when
  present) plus `message` / `part`, or OpenCode 2's `session_message`; missing
  tables degrade to a list without transcripts. Child sessions carry
  `subagent:<parent id>`. Read-only; resumes with `opencode --session <id>`.
- **`WorkBuddySessionAdapter`** — `SessionProvider.workBuddy` with harnesses
  `Harness.workBuddy` ("WorkBuddy") and `Harness.codeBuddy` ("CodeBuddy
  Code"); variants `workbuddy`, `workbuddy-ai`, `codebuddy`. Lists rows of
  `workbuddy.db`'s `sessions` table (no transcript there: the transcript
  throws `unsupportedVersion`) and reads `projects/**/<id>.jsonl` logs.
  **The JSONL mapping is not verified against real data** — no machine
  examined had any. Read-only, no resume.
- **`SessionUsageReporting`** and **`SessionTokenUsage`** — per-reply token
  usage from stores that record it, normalised (input excludes cache;
  output + reasoning is the whole output): DeepSeek Harness, OpenCode,
  WorkBuddy logs, and Mistral Vibe's unified session total
  (`isSessionTotal`).
- **`SessionSummary.subagentVariantPrefix`**, `subagentVariant(parentSessionID:)`,
  and `parentSessionID`.
- **`SessionSummary.hasPlaceholderTitle`** and
  `placeholderTitle(provider:sessionID:)` — whether a title is the adapter's
  stand-in (AntiGravity's `Conversation 6529ee47…`, Cursor's `Agent
  ef677032…`), so hosts need not copy the rule. Computed, so rows read back
  from the index answer too.
- **`contracts/providers/session-providers.json`** — provider and harness raw
  values, display names, deletability, resume commands, id charsets, and
  placeholder titles, checked by both lanes.
- The Rust lane knows the new providers and harnesses (raw values, default
  harness, read-only, resume / refusal, harness filters), plus
  `SessionSummary::parent_session_id()` and `has_placeholder_title()`.

### Changed

- **AntiGravity usage fields (host action required).** `AntigravityGenMetadataReader.Turn`
  now names the `gen_metadata` usage fields by what they hold, confirmed
  against agy's own per-step `transcript_full.jsonl`:
  `outputTokens` is the request's **total** output, reasoning included
  (field 3 = field 9 + field 10); `reasoningTokens` (9) and
  `visibleOutputTokens` (10) are its two parts; `cacheReadTokens` (5) is
  **this request's** cache read, not a running pool (it drops back to 0 on a
  cache miss); `inputTokens` (2) is fresh input, the prompt less the cache
  read; `cacheCreationTokens` (4) follows the reference readers' naming and
  was zero in every record examined. The old names `thoughtsTokens`,
  `toolTokens`, and `cumulativeCacheReadTokens` (and the initializer taking
  them) remain as deprecated aliases with the same values. **Hosts must
  switch to the new fields, stop adding reasoning / visible output to
  `outputTokens` (that counted output twice), stop differencing the cache
  read across turns (that under-counted it about fourfold), and invalidate
  any cached AntiGravity parse results so they are recomputed.**
- A record whose field 3 is missing reports `outputTokens` as reasoning +
  visible output.

- `SessionIndexStore.search` is cancellable: a cancelled caller interrupts
  the running statement (notably the one- and two-character `LIKE` scan) and
  gets `CancellationError` instead of a late result — also when the interrupt
  lands inside `sqlite3_step`, which used to surface as a store failure.
- `SessionLogByteReader` decodes `.zstd` as well as `.zst`.
- `ZstdStreamDecoder.read` returns the bytes decoded before a truncated final
  frame and throws `.truncated` on the next call, so a log whose last frame is
  still being written reads up to it.

### Fixed

- The stores added in this release never read through a symlink. Every
  file they open — Vibe's `CURRENT`, `meta.json`, `generations/<N>/*.json`,
  `chunks/*`, and `journal/*`; Cursor's `<id>/<id>.jsonl` and
  `.workspace-trusted`; dsh's session file; OpenCode's database; WorkBuddy's
  database and logs — is checked component by component from the store's
  root down with `lstat` (**`SessionPathGuard`**), so a link at any level
  (`generations`, `generations/<N>`, a journal segment, a transcript file),
  not only the last, is refused. Directory enumeration refuses a linked
  directory the same way (`SessionParsing.isRealDirectory`).
- A session keeps one index row when its source moves: a dsh session carried
  over to a newer format file, a Cursor transcript whose agent id gains a
  store, a legacy Vibe session that reappears in the unified store, a
  WorkBuddy database row whose session gains a log. The old
  file stays on disk, so it used to stay indexed beside the new one; the
  index now prunes a source its adapter has superseded. Discovery also lists
  a legacy Vibe session only when the unified store has no directory for its
  id. The v5 index contract is unchanged.
- Sessions whose transcript is refused as `unsupportedVersion` (an unknown
  Vibe store format, a WorkBuddy database row) are indexed with their
  metadata and no excerpts, instead of being skipped when body indexing is
  on.
- dsh metadata reads go through the same bounded line scan, so the 32 MiB
  budget is enforced while reading and a record past 4 MiB is skipped rather
  than buffered; OpenCode stops decoding a message's parts before they would
  overrun the 64 MiB transcript budget and reports the read as truncated.
- Vibe unified sessions read their recovery journal through a bounded line
  scan (`JSONLLineScanner.scanLines(in:maxBytes:maxLineBytes:while:)`): the
  history byte budget covers the journal as well as the chunks, a record past
  4 MiB — or one with no newline — is skipped as it streams past rather than
  buffered, and the walk stops at the budget keeping what it read. A list row
  reads at most 1 MiB of history; past that it keeps what the pointer,
  `meta.json`, and the snapshot say and leaves the last reply and message
  count empty.
- A DeepSeek Harness fork gathers nothing while still inside its inherited
  prefix. A metadata walk that stops before `session/end-seed` (a prefix
  past the 20,000-line / 32 MiB budget, or a seed still being written) used
  to report the source session's title, prompt, reply, and model as the
  fork's; it now leaves them empty. Before format 2, an event without a
  `seq` is not trusted to be past `seedLength`.
- WorkBuddy usage without a model of its own takes one only from another
  line of the same reply (`messageId`), never from an earlier reply; with
  none, the model is `nil` rather than a guess a host would price wrongly.

- AntiGravity CLI conversations take their project directory from the user
  step's workspace URI when the side stores have none. agy CLI builds since
  2026-10 stopped attributing `history.jsonl` lines to conversations and
  leave `conversation_summaries.workspace_uris` empty, which is why nearly
  every CLI row had no project directory; most still have none, because the
  step records it only sometimes.

### Not yet

- The Rust lane discovers and parses only Codex and Claude Code, as before:
  the new stores are readable there only through an index the Swift lane
  built.

## [0.13.0] - 2026-11-06

Hosts can refresh cached sessions in bounded, resumable batches while cached
queries stay responsive. The session-index storage contract is unchanged.

### Added

- Resumable Swift session index refresh batches with independent source-check,
  parse, estimated source-byte and elapsed-time budgets. Hosts can also check
  trusted candidate paths from the cache without enumerating the session tree,
  and declare bounded JSONL reads for large active sessions.

### Fixed

- Bounded Codex archive reads keep existing session metadata. The Swift indexer
  records partial metadata in the existing control table so a full refresh can
  complete it without a schema change or reseeding existing indexes.
- Cached candidate paths are checked against the adapter roots before reading.
- Session index discovery and parsing yield to queries. Unchanged cursors skip
  all metadata and FTS writes, and full refreshes reconcile confirmed missing
  sources only after discovery finishes.
- Cowork discovery scopes a canonical workspace to its own transcript tree,
  avoiding copies of projects and output artifacts beside it.

## [0.12.0] - 2026-10-11

Codex rollouts compressed by the CLI's experimental
`local_thread_store_compression` feature (`rollout-*.jsonl.zst`) are listed,
read, searched and deleted like plain ones. New `CZstd` target (vendored
zstd decoder, BSD); new public reader types.

### Added

- **Compressed Codex rollouts.** With `[features] local_thread_store_compression
  = true` in `~/.codex/config.toml`, every Codex start-up rewrites rollouts
  idle for a week as `rollout-<stamp>-<uuid>.jsonl.zst` (the same JSONL,
  zstd-framed) and removes the `.jsonl`. `CodexSessionAdapter` now discovers
  both spellings; metadata, transcript paging, the search index and the
  deletion plan all read through the decoder. The summary's `sourcePath` is
  the compressed file and `sizeBytes` is its on-disk (compressed) size.
- **`CZstd`** — the decompression half of Zstandard 1.5.7, vendored unmodified
  as a C target (`lib/common` + `lib/decompress`, no compressor, no legacy
  formats, no assembly). macOS ships no zstd library, so this is what makes
  the above possible; see `THIRD_PARTY_NOTICES.md`.
- **`ZstdStreamDecoder`** — streaming zstd decoder over a file: `read(upToCount:)`,
  `skip(toOffset:)`, `offset`; throws `.truncated` for a frame the file ends
  inside and `.corrupt(_:)` with zstd's own error name otherwise. Memory is
  bounded by zstd's two recommended buffer sizes regardless of content size.
- **`SessionLogByteReader`** — sequential byte access that picks plain
  `FileHandle` or the zstd decoder from the `.zst` suffix: `read(upToCount:)`,
  `seek(toOffset:)` (decompressed offsets; forward decodes and discards,
  backward restarts), `isCompressed`, `contents(of:)`. `JSONLLineScanner` and
  `JSONLHeadTail` read through it, so every adapter inherits compressed
  support; hosts with their own offset-aware readers should too — a turn's
  byte offset recorded against the `.jsonl` is still right after Codex
  compresses it.
- **`CodexRolloutFile`** — the naming rules in one place: `isRollout`,
  `isJSONL`, `isCompressed`, `stem(of:)` (drops `.jsonl` or `.jsonl.zst`) and
  `canonicalPath(_:)` (`.jsonl.zst` → `.jsonl`). Anything a host keys on the
  rollout path — a scan cache, a usage ledger's per-file digests — should key
  on the canonical path, or the rename reads as a brand-new session and
  double-counts.

### Changed

- `JSONLHeadTail.tailLines` on a compressed log is one streaming pass through
  a fixed ring of `count` lines, and `lineCountIfSmall` streams the count;
  both stop and report nothing (`[]` / `nil`) once
  `JSONLHeadTail.compressedReadBudget` (32 MiB) of decompressed bytes have
  gone by, so metadata extraction stays bounded however large the
  transcript. For such a rollout `lastActiveAt` falls back to the file's
  modification date and the model to the head window.
- `JSONLLineScanner.scanLines(in:while:)` — the same walk, stopping as
  soon as the body returns `false`.

### Not yet

- The Rust lane (`agent-session-core`) still discovers and reads only plain
  `.jsonl` rollouts; compressed ones are invisible to it until it grows a zstd
  decoder of its own. Nothing in `contracts/` changed.
- `AgentSessionLive`'s Codex tailer deliberately ignores `.jsonl.zst`: a
  rollout Codex compresses is one nobody has written to for a week, so it is
  never live.

## [0.11.0] - 2026-09-23

Meta's Muse app (muse.ai's Mac client) joins the session list as a read-only
provider distinct from Muse Code. New provider and harness raw value
(`museAgent`) lands in host caches.

### Added

- **`MuseAgentSessionAdapter`** — Meta's desktop agent app, `Muse.app`
  (muse.ai's Mac client, bundle `com.meta.endo`), is a listed, readable,
  searchable provider: **`SessionProvider.museAgent`** / **`Harness.museAgent`**
  (raw value `museAgent`, display name "Muse", `HarnessCatalog.museAgent`). It
  is not Muse Code — the `muse` CLI keeps its own provider and harness. The app
  caches each conversation at `~/Library/Caches/ConversationCache/` as one JSON
  array of messages (`storeRelativePath`); the directory is shared with the
  consumer `Meta AI.app`, so discovery lists only `hatch-<id>.json` files, flat,
  without following links, and never the UUID-named Meta AI chats beside them.
  The session id is the file stem (`hatch-main`). Messages are ordered by
  `sortSeq`; roles come from `isUser`; text is `content`, or the message's
  markdown blocks when that is empty. Timestamps are seconds since the Apple
  reference date and are converted as such. An `isUser` that is not a JSON
  boolean marks an entry as foreign and it is skipped. The title is the first prompt,
  since the cache has none. Read-only (`supportsDeletion == false`), no resume
  command, and no model, token counts, or project directory: the agent runs in
  a VM on Meta's servers and the cache may hold only part of the history.
- The Rust lane knows the provider: `SessionProvider::MuseAgent` (raw value
  `museAgent`, default harness "Muse"), read-only, no resume, and the index
  reader's harness filter accepts "Muse" and `museAgent`.

## [0.10.0] - 2026-09-17

Cognition's Devin and Mistral AI's Mistral Vibe join the session list. Devin
is the first provider whose sessions are rows in one shared database rather
than files, so adapters can now say for themselves what changed; both are
read-only. New provider and harness raw values (`devin`, `mistralVibe`) land
in host caches.

### Added

- **`DevinSessionAdapter`** — Cognition's Devin is a listed, readable,
  searchable provider. The `devin` CLI and the Devin desktop app (whose
  "Devin Local" agent drives the CLI over ACP) keep every session as rows in
  one WAL-mode database, `~/.local/share/devin/cli/sessions.db`. Discovery
  hands out one locator per visible session, `…/sessions.db/<session id>`,
  which names a row rather than a file. Metadata comes from the `sessions` row
  (title, working directory, unix-second timestamps) and a bounded window at
  each end of the main chain (first typed prompt, last reply, the model that
  generated it). The transcript is the one chain from
  `sessions.main_chain_id` back to its root — not compaction's abandoned
  prefixes, retried siblings, or sub-agent trees — with system blocks,
  injected user turns, and reasoning dropped. Sessions Devin marks
  `hidden = 1` (its own helper agents' runs) are not listed.
- **`MistralVibeSessionAdapter`** — Mistral AI's Vibe CLI (`vibe`) is a listed,
  readable, searchable provider. A session is
  `~/.vibe/logs/session/session_<UTC stamp>_<first 8 of id>/`, and its file is
  `messages.jsonl`; `meta.json` beside it supplies the id (which the directory
  must agree with), title, working directory, start and end times, and the
  model the active alias resolves to (`config.models[active_model].name`).
  Without a recorded title, the first prompt a person typed is the title.
  `injected` lines — compaction summaries, hook messages — stay out of the
  transcript. Sub-agent sessions nested under a parent's `agents/` directory
  are not listed.
- **`Harness.devin`** / **`SessionProvider.devin`** ("Devin") and
  **`Harness.mistralVibe`** / **`SessionProvider.mistralVibe`** ("Mistral
  Vibe"). Both are read-only, and resume with `devin --resume <id>` and
  `vibe --resume <id>`. Devin's ids are word pairs, validated against the
  loose `[A-Za-z0-9._-]` charset; Vibe's are UUID-shaped hex.
- **`SessionProviderAdapter.changeFingerprint(fileURL:)`** and
  **`SessionChangeFingerprint`** — what the incremental index compares to
  decide whether a session must be re-read. The default is the file's
  nanosecond mtime and size with a `-wal` sibling folded in, exactly as
  before. Mistral Vibe folds `meta.json` in, so a rename re-indexes the row;
  Devin answers per session, so a turn in one conversation re-reads only that
  one. A host adapter that wraps another should forward it; a wrapper that
  does not still indexes Devin, at the coarser granularity of the whole
  database.
- The Rust lane knows both providers: raw values `devin` and `mistralVibe`,
  the same harness storage keys, resume commands, and id validation.
- `JSONLHeadTail.headLines(url:count:maxBytes:)` — an optional byte budget
  for the head read. A spent budget ends at the last whole line, so one
  oversized or newline-free first record cannot pull a log into memory;
  Mistral Vibe's title scan reads at most 1 MiB.

### Changed

- `SessionIndexService` fingerprints each session through its adapter's
  `changeFingerprint` rather than a `stat` of its own.
- `LiveSQLiteReader.read(at:snapshotFallback:_:)` can give up after the direct
  read instead of copying the database, for a probe that runs once per
  session against a store many sessions share.
- `LiveSQLiteReader` reads a WAL database whose last writer closed cleanly (no
  `-wal` left behind) in place with `immutable=1`. A read-only connection
  cannot recreate the journal, so that read used to fail and fall back to a
  full snapshot copy; it now neither copies nor leaves a file behind.

## [0.9.0] - 2026-09-17

Meta's Muse Code joins the session list: its sessions are listed, searched,
read and resumed like the other harnesses, and — like AntiGravity and Cursor —
never deleted, because the CLI indexes and locks its own store. New provider
and harness raw values (`muse`, `museCode`) land in host caches.

### Added

- **`MuseSessionAdapter`** — Meta's Muse Code CLI (`muse`) is a listed,
  readable, searchable provider. Its sessions live at
  `~/.local/share/muse/sessions/YYYY/MM/DD/<id>/session.jsonl`, an append-only
  record log; the adapter reads the session id from the records' own stream
  and requires the directory to agree, takes the workspace, model, first
  prompt, and last reply from a bounded head and tail, and unwraps
  `retained_frame` children. The transcript is the `run` events: `started`
  prompts, committed assistant messages, and tool calls with their results.
  Reminder and verifier children under `<id>/subagent/` belong to their parent
  and are not listed as sessions.
- **`Harness.museCode`** / **`SessionProvider.muse`** ("Muse Code"). Muse Code
  is read-only — the CLI's own `session-index.db` references every log and a
  running `muse` holds locks inside the directory — and resumes with
  `muse resume <id>`.
- The Rust lane knows the new provider: raw value `muse`, harness storage key
  `museCode`, the same resume command and id validation.

### Changed

- `SessionParsing.date` reads epoch numbers in microseconds as well as
  seconds and milliseconds; Muse Code stamps every record's `recorded_at` in µs.

## [0.8.1] - 2026-09-07

An AntiGravity session says what it was about. Its rows used to read
"Conversation <uuid>" — the name the file already had — and its transcripts
showed no user messages at all.

### Fixed

- AntiGravity sessions take their title from the user's own first prompt.
  Step type 14 is the user's turn and carries the prompt at a known place in
  its payload; the previous reading looked for prose in steps whose type this
  build did *not* recognize, which a real conversation has none of, so every
  row fell back to "Conversation &lt;uuid&gt;" — the name the file already had.
  The same step type is now mapped to `.user` rather than `.system`, so
  AntiGravity transcripts show the user's messages as the user's.

## [0.8.0] - 2026-09-03

The Rust lane can now delete a whole session, fenced exactly as the Swift
`SessionDeleter` — the piece a second client needs before it may offer
deletion at all.

### Added
- **Rust: `deletion` module.** `agent-session-core` can now remove a whole
  session's own log files — the Rust counterpart of the Swift
  `SessionDeleter`, fenced the same way: every target must resolve strictly
  below one of the provider's roots under the given home, a target that is
  itself a symlink is refused, the session file is re-parsed immediately
  before removal so a stale summary cannot delete a different session, and
  only Codex and Claude sessions (`supports_deletion`) are ever candidates.
  Claude removes the sidecar directory of the same stem when it exists; a
  directory is walked without following links. Hosts call it only at the
  person's explicit request.

## [0.7.0] - 2026-08-31

Swift and Rust become peer implementation lanes. The repository now says out
loud what it had already become when the Rust crate landed: one set of
session-reading semantics with two implementations, neither generated from
the other, and a `contracts/` directory holding the facts both must honour.

### Changed
- **Layout: `implementations/swift/` and `implementations/rust/`.** The Swift
  sources and tests moved out of the repository root, and the Rust crates
  moved out of `crates/`. Both manifests stay at the root and reach in with
  explicit paths, so **no consumer changes anything**: the git URL, the
  `exact:` pin, `import AgentSessionKit`, and both product names are
  unaffected. `crates/` at the root became `implementations/rust/crates/`,
  which does move the Cargo path for anyone depending on the crate by path
  rather than by git.
- `ci.yml` is now `ci-swift.yml`, and both lane workflows are scoped to their
  own paths plus `contracts/`.

### Added
- **`contracts/storage/session-index-v5.sql`** — the canonical index DDL and
  `user_version`, extracted from the Swift writer that had been its only
  definition. Both lanes are now tested against it: `SessionIndexContractTests`
  checks that Swift creates exactly the objects the contract names, and
  `index::contract_tests` builds a database from the file and opens it with the
  Rust reader. A schema change in either lane alone now fails CI.

### Fixed
- `AgentSessionKitInfoTests` resolved the repository root by walking three
  directories up from `#filePath`, which the new layout broke. It is five now,
  and the failure was real: the test could not find `CHANGELOG.md`.

### Fixed
- **Rust discovery/search/transcript parity.** The first Rust session-core
  slice now mirrors Swift's default title/user/assistant search scopes,
  explicit system/tool opt-in, project include/exclude filtering, and title
  metadata branch. Codex and Claude transcript shapes are flattened more
  tolerantly, and discovery validates bounded head/tail JSON, regular files,
  tail metadata, stable ordering, and normalized 80-character titles.
  **Intentional first-slice limitation:** filesystem discovery still exposes
  only file `modified_at`; it does not yet expose parsed `createdAt` or
  `lastActiveAt`, and must not be presented as full timestamp parity. Index
  rows retain their stored `created_at` / `last_active_at` fields.
- **Rust session core hardening.** Transcript pages now stream into a bounded
  result, report an explicit truncated state instead of a partial total, and
  cap scan bytes/messages, page size, and rendered message text. Index list,
  search, and excerpt queries clamp untrusted page arguments before SQLite
  binding; short `LIKE` searches use the Swift store's 200-row cap.
- **Rust session core parity and IPC safety.** Index search now includes
  title/session-id metadata and deduplicates body and metadata results.
  Unknown providers are reported through an explicit compatibility status;
  opaque row references can resolve a transcript without treating a raw path
  supplied by a UI as authority. Direct readers reject symlink and
  non-regular leaves (while documenting the remaining same-user TOCTOU
  limitation).
- **Rust reproducibility.** The workspace now commits `Cargo.lock`, pins the
  toolchain to Rust 1.98.0, and runs CI with `--locked`.

### Added
- **`crates/agent-session-core` — the Rust implementation lane.** A new
  Cargo workspace rooted at `Cargo.toml` carries `agent-session-core`
  (v0.1.0), a dependency-light Rust crate mirroring the session-reading
  semantics cross-platform hosts need without the Swift runtime: read-only
  `session_index.sqlite3` access (schema v5; any other version is refused,
  never rebuilt), lightweight Codex/Claude Code filesystem discovery,
  tolerant JSONL transcript paging, and a byte-compatible mirror of
  `SessionResumeCommandBuilder`. The Swift package is untouched; the two
  lanes are peer implementations and this repository is the shared source
  of truth. First consumer: `vibe-bar-desktop`.

## [0.6.3] - 2026-08-30

### Fixed

- MCP sockets set `SO_NOSIGPIPE` on the server's listening and accepted
  file descriptors and on the stdio bridge's connect descriptor. A peer
  vanishing between poll and write used to raise SIGPIPE, killing the
  host process with no crash report — observed as a menu bar host's
  recurring silent exits. Writes to a gone peer now fail with `EPIPE`
  and run the ordinary teardown path. Hosts should still ignore
  SIGPIPE process-wide; this is defense in depth.

## [0.6.2] - 2026-08-28

An AntiGravity turn gets its clock back. agy CLI ~1.1.18 (2026-08) stopped
writing the per-turn wall time, and every cost scanner reading these stores
went dark from that day; the offset it writes instead is now resolved
against the trajectory's own start time, so a host that bumps its pin
recovers dated usage for the affected conversations with no API change.

### Fixed
- **`AntigravityGenMetadataReader` dates the relative-clock records agy
  ~1.1.18 writes.** Those builds replace the wall clock at `1.9.4` with a
  `UInt64.max` sentinel at `1.9.2` and an elapsed-milliseconds offset at
  `1.9.10.1`, measured from the trajectory's start. The reader now reads
  that base from the store's own `trajectory_metadata_blob` table (path
  `2.1`, exposed as `trajectoryBaseDate(at:)`) and resolves each turn as
  base + offset — `readGenMetadata(at:)` callers get dated turns again
  without code changes. A store with neither clock still yields nothing:
  an undatable usage row cannot be billed to a day, and `decodeTurn(blob:)`
  keeps that contract (`decodeTurn(blob:baseDate:)` is the new
  offset-aware entry point). The live session paths (`metadataSummary`,
  transcript turn cards) resolve the same way, so first/last activity and
  turn cards return for the affected conversations too.

## [0.6.1] - 2026-08-21

A task notification is not an instruction, and Fable 5 has a million-token
window.

### Fixed
- **`HumanPromptText` strips Claude Code's background-task envelopes.** A
  subagent's completion arrives as a user turn wrapped in `<task-notification>`
  (`<task-id>`, `<tool-use-id>`, `<output-file>`, `<status>`, `<summary>`,
  `<result>`) and a peer message in `<cross-session-message>`; a session whose
  first "prompt" was one of those showed the XML as its assignment.
- **`ModelContextWindows.standard` knows `claude-fable-5` and `claude-mythos-5`
  are 1M-token models** without a `[1m]` marker — Claude Code's own `/context`
  panel reports them so. A derived fill that read 425 % was this.

## [0.6.0] - 2026-08-21

Every session can now say how full its context window is — measured where
the harness records it (Codex, Grok Build), derived from usage where it
does not (Claude Code) — plus Codex's rate limits as a quota, and a
compaction count. `eventSchemaVersion` is 3: hosts re-seed stored snapshots.

### Added
- **Per-session context-window usage — the `/context` gauge.**
  `SessionSnapshot.contextUsage` is a `ContextUsage`: `used`, `window`,
  `cached`, the timestamp it was read at, and whether the window was
  `measured` or `derived`. One definition of `used` across every harness —
  the tokens that were in the model's context when it was last called, cached
  prefix included, the reply just generated excluded, because that lands in
  the next call's input. Folded by `SessionStateReducer` from a new
  `AgentEventKind.contextUsage(used:window:cached:source:)`, which is a
  *level* and never summed; `usage` remains the delta it always was. A reading
  stamped before the one on record is dropped, so a gauge cannot flicker
  backwards when a file-mtime-stamped reading is merged behind a log line.
- **`SessionSnapshot.compactions`**, folded from `AgentEventKind.compaction`.
  One compaction is normal; four in an afternoon is the shape of a session
  that keeps forgetting what it was told. A compaction does not zero
  `contextUsage` — the window really did empty, but by how much is not on
  disk, and the next model call says so within a step.
- **`ModelContextWindows`**, the model-id → window lookup for the stores that
  record the token counts but not the size of the window they filled. Prefixes,
  a marker rule for the long-context variants (`claude-…[1m]`), a documented
  default of 200,000 for the Claude family, and `nil` — not a plausible guess —
  for a model nothing matches. Hosts pass their own with
  `ModelContextWindows.standard.overriding(…)`, accepted by `ClaudeLiveAdapter`
  and `ClaudeCoworkLiveAdapter`.
- **`SessionSnapshot.quota`** and `AgentEventKind.quota(usedPercent:resetsAt:plan:)`,
  from Codex's `rate_limits`. Read off the rollout; nothing here asks a network
  what a limit is. Only the `primary` window becomes an event — a row with two
  percentages and no room to label them is worse than one showing the limit a
  person is about to hit — and `resets_in_seconds`, which older rollouts write
  instead of `resets_at`, is resolved against the *record's* clock so a
  replayed rollout does not claim its limits reset an hour from now.
- **`GrokSignalsReader`**, which turns `signals.json`'s `contextTokensUsed` and
  `contextWindowTokens` into a measured reading. Not a tailer: the file is
  rewritten in place, so there is no cursor to advance and no history to
  replay. It stats on every poll and parses only when the stamp moved, and
  rides along inside `GrokSessionTailer` rather than earning a watch of its
  own — `signals.json` stays out of `mightBeSessionFile` and out of the
  source's auxiliary paths, because Grok rewrites it many times a minute and a
  host waking on each rewrite is the storm that rule exists to prevent.
- **`CodexJSON.double`**, for the fractional percentages Codex writes.

### Changed
- **`AgentSessionLive.eventSchemaVersion` is 3.** Two cases were added to
  `AgentEventKind` and three fields to `SessionSnapshot`, both of which are
  encoded structurally, so a host that persisted rows re-seeds rather than
  decoding a model it no longer speaks.

## [0.5.0] - 2026-08-21

AntiGravity sessions arrive with a workspace and a model again, and a Codex
Auto Review names the thread it reviewed in its live identity.

### Added
- **`AntigravityGenMetadataReader.modelNames(blob:)`** — the model a
  `gen_metadata` record names, without the rest of the turn having to decode.
  `decodeTurn(blob:)` answers `nil` for a record with no wall-clock timestamp,
  which is right for a cost scanner: a usage row that cannot be placed in a day
  cannot be billed to one. AntiGravity builds from 2026-08 write exactly that
  record — field `1.9` carries no `4` — while `1.19` and `1.20["model_enum"]`
  name the model as they always did, so every recent conversation on the corpus
  this was found on answered "no model" to a question its store could answer.
  `ModelNames.display` orders the three names for a reader — label, router
  alias, internal enum — rather than for a price list, which is `Turn.model`'s
  order and is unchanged.
- **`AntigravityConversationReader.recentModel(limit:)`** — the newest model a
  conversation billed against, decoded from a bounded window at the end of
  `gen_metadata`. `steps` does not record it: a reply and a tool call look the
  same whichever model served them.

### Fixed
- **An AntiGravity session arrives with the directory it was launched in.**
  `conversation_summaries.workspace_uris` is the conversation's own row and
  still wins, but it is populated for a fraction of the databases on disk — the
  store goes stale, and a conversation the CLI opened non-interactively never
  reaches it — so a live board filed most of a day's AntiGravity work under no
  project at all. Two side files the CLI writes answer for the rest:
  `history.jsonl`, which records the directory a person typed a prompt in, and
  `log/cli-<stamp>.log`, whose startup banner names the directories the server
  was launched over and whose body names every conversation that run handled.
  One server, one workspace. Both are read bounded and cached against their own
  mtimes, so the run still being written is the only one re-read, a sweep that
  changes nothing reads nothing, and a conversation whose row already had a
  workspace costs neither. The conversation database is not a third source — it
  records a trajectory, a cascade, and a project label, and nowhere in it is the
  directory the CLI was launched in.
- **A live AntiGravity identity carries its model.** Discovery seeds
  `SessionIdentity.model` from the conversation's own `gen_metadata`, cached
  against the store and its WAL. Nothing else in the live layer could: the
  tailer reads `steps`, and the summaries index records no model at all.

### Changed
- **The live layer names an Auto Review run the same way the index does.**
  `CodexLiveAdapter` seeds a guardian rollout's `SessionIdentity.variant` with
  `auto-review:<root session id>` rather than its originator, so
  `CodexSessionAdapter.autoReviewParentSessionID(providerVariant:)` is one
  parse for a session whichever layer produced it. 0.4.0 added the encoding to
  `SessionSummary.providerVariant` only, which left a host tailing live
  sessions unable to tell a review from an ordinary thread without reading the
  rollout header itself. An ordinary thread still carries its originator, and
  nothing consults the variant for a Codex resume. `parent_thread_id` is now
  read as the root as well — but only for a rollout whose header already
  identifies it as a guardian run, where it is the last thing pointing
  anywhere; on an ordinary thread it can name an intermediate sub-agent and is
  still not trusted.

## [0.4.2] - 2026-08-20

Full-text session indexing now rebuilds large derived indexes with a bounded
working set while preserving the complete existing search surface.

### Fixed
- **Full-text session rebuilds now have a bounded working set.** Schema v5
  still indexes every eligible session and the same title, user, assistant,
  system, tool, and file-operation excerpts, but commits them in transactions
  capped at 4 MiB or 128 sessions instead of one FTS5 segment per session.
  Each batch releases SQLite caches and applies malloc-zone pressure relief,
  preventing a large first-run rebuild from retaining a multi-gigabyte heap.
  SQLite temporary storage is file-backed and its page cache is capped at
  32 MiB; search semantics, snippets, roles, and the existing 512 KiB
  per-session body policy are unchanged.

## [0.4.1] - 2026-08-20

Release validation no longer races an FSEvents stream rearm when a watched
session-store root appears for the first time.

### Fixed
- **Late-root FSEvents integration coverage is deterministic.** The test now
  waits until the watcher has narrowed from the nearest existing ancestor to
  the newly created root before writing its probe file, matching the
  production restart/rescan contract and removing the stream teardown/startup
  gap from the assertion.

## [0.4.0] - 2026-08-20

Session indexing becomes a reusable, role-aware host capability with related
Codex reviews, bounded AntiGravity metadata, accurate Cowork paths, and MCP
connections that fail and clean up explicitly under desktop-scale load.

### Added
- **Codex Auto Review relationships.** Guardian rollouts now encode their
  original root session id in `providerVariant` as `auto-review:<session-id>`,
  and `CodexSessionAdapter.autoReviewParentSessionID(providerVariant:)` exposes
  the stable parse. Hosts can merge review runs into the originating session
  without guessing from project names or timestamps; `parent_thread_id` is
  intentionally not trusted when `session_id` names the root directly.
- **Scoped session search and directory filters.** Hosts can independently
  search titles, user prompts, assistant replies, system prompts, and
  tool/file operations. Summary pages and searches accept safe project-path
  include/exclude filters, and related `providerVariant` rows can be hidden,
  listed, and resolved back to an exact root session.
- **MCP client diagnostics and safe disconnects.**
  `MCPSocketServer.clientConnections` reports a private connection id, the
  kernel-reported peer pid when available, connection time, and last byte
  activity — never a command line or path. `onConnectionsChange` publishes the
  same snapshots, and `disconnectClient(id:)` closes exactly that socket
  without signalling or killing its process.
- **`SourceCursorStore.save(changed:all:)`** — the call the periodic cursor
  save makes. `changed` is what actually moved; `all` is the complete set, so
  a store that can only replace still has what it needs. The default writes
  `all`, which is exactly the old behaviour, so an existing conformance keeps
  working untouched. An implementation is expected to apply `changed` in one
  transaction.
- **`ProcessTable.environmentReadCount()` and `rememberedEnvironmentCount()`**
  — how many `KERN_PROCARGS2` reads the environment path has made, and how many
  pids the current snapshot window holds answers for. Diagnostics, and what
  makes the claim below assertable rather than timed.

### Changed
- **Static session titles now mean a person spoke.** Codex user-role records
  are passed through the same machine-context stripping used by live session
  briefs, including `recommended_plugins`, AGENTS/skills/permissions blocks,
  and environment context. A metadata-side title that is only injected
  context is rejected too. AntiGravity no longer picks known system,
  assistant, or tool steps as its fallback title; without a preserved user
  prompt it uses an honest conversation-id fallback.
- **AntiGravity session-list metadata is bounded.** Listing a conversation no
  longer decodes every `gen_metadata` protobuf or materializes the entire
  `steps` table just to show its newest model and fallback title. SQLite counts
  rows directly, only bounded first/recent turn windows are decoded, and only
  the first twelve steps are read for title fallback. Full tables remain
  available when the user explicitly opens the transcript.
- **Claude Cowork reports the working folder the user actually touched.**
  Cowork's isolated `outputs` cwd is replaced, when structured tool paths are
  available in the bounded transcript head, by their common external project
  directory. The isolated path remains the safe fallback when no evidence is
  present.
- **A desktop-sized MCP client budget, optional idle reclamation, and explicit
  refusal.** The default cap is 64 rather than 16 because desktop clients may
  keep one stdio bridge per open task; hosts can tune it. Idle expiry is now an
  opt-in timeout for hosts that know their clients reconnect after EOF. Closing
  a socket makes `MCPStdioBridge` return immediately even when its stdin owner
  forgot to close the pipe, while real EOF and transport errors still clean up
  immediately. At the configured client cap the
  listener now sends an explicit JSON-RPC capacity error before closing, and a
  stdio bridge turns that private frame into an actionable stderr message and
  exit code 2 instead of exiting 0 with empty stdout.
- **The periodic save writes the cursors that moved, not all of them.** The
  save had one bit of state — "something moved" — and answered it by writing
  every cursor the coordinator held. One harness appending a transcript line a
  second moves exactly one, so a board with seven hundred sources rewrote seven
  hundred every two seconds to record it, which on a live host showed up as
  `ftruncate` and `guarded_pwrite_np` near the top of the profile. The flag is
  a set of paths now. Shutdown still writes everything, which is what makes a
  source that was registered and never produced an event resume rather than
  re-seed. A refused save re-owes its paths, and the set is taken and cleared
  before the store is awaited, so a source that moves during a write stays
  owed. Two hundred sources with one gaining a line: one cursor written per
  save, where it was two hundred.
- **A pid's environment is read once per snapshot window.** Three adapters
  follow a session id through the environment — AntiGravity's `agy`, Cursor's
  worker, Claude Cowork's helper — and each asks about the same handful of pids
  once per *session*. `ProcessTable` cached its snapshot but not this, so six
  hundred sessions meant six hundred `KERN_PROCARGS2` calls per tick to read
  the same few environments. The answers live on the snapshot now, so they and
  the records they belong to are the same age and `refresh()` clears both.
  Unreadable is remembered too — "another user's process" is the question asked
  most. Our own pid is still answered from `ProcessInfo` and never cached,
  because that dictionary is live. 600 sessions × 4 pids: 2400 questions, 4
  reads.

## [0.3.0] - 2026-08-19

Sessions learn to say what they were asked for and how to get back into
them, Grok Bot goes live, discovery and liveness stop paying per-session for
answers that are per-machine, and the package learns how to cut its own
releases.

### Added
- **`SessionBrief` on every `SessionSnapshot`.** The state machine says what a
  session is *doing*; it could not say what anybody asked it for. The brief
  carries the assignment (`firstPrompt`, with the `firstPromptAt` it was given
  at), the latest instruction, the last thing the model said in prose, and when
  a turn last closed — folded by `SessionStateReducer` from `userPrompt`,
  `assistantText`, and `turnEnded`, the three events all eight live adapters
  already emit. No adapter changed.
- **A filter for the things a person did not type.** Half of what a harness
  records as a "user message" is machinery: Claude Code spells a slash command
  as `<command-name>…</command-name>`, injects context as `<system-reminder>`,
  and spills hook output into `<local-command-…>`; Codex prepends
  `<environment_context>` and `<user_instructions>`.
  `SessionBrief.instruction(_:)` strips those blocks — including the ones a
  200-character preview cut in half, from either end — and refuses what is left
  when it is empty or a bare slash command. A rejected prompt moves nothing:
  not the assignment, not the latest prompt, not `lastPromptAt`. Every field
  guards its own clock, so a turn flushed out of order cannot overwrite a newer
  one, and the brief survives an explicit restart.
- **`SessionResume`** — "how do I get back to this one?", answered from a
  `SessionIdentity`. `resumeCommand(for:)` returns a cwd-aware
  `cd '<dir>' && <command>` or `nil`; `availability(for:)` returns the same
  answer plus the sentence to put in a disabled menu item, because Claude
  Cowork, Cursor, and Grok Bot have no command-line entry point at all and a
  menu item that quietly disappears explains nothing. `Harness.sessionProvider`
  is the inverse of `SessionProvider.defaultHarness`, which is not injective —
  Codex and ChatGPT Work share one rollout tree.
- **`SourceAdapter.discover(home:activeSince:under:)`** — discovery narrowed to
  one directory. `nil` means the whole store, and the default implementation
  sweeps, so an adapter outside this package is unaffected and merely as
  expensive as it always was. Every adapter here narrows: Grok reads a scope
  positionally against `~/.grok/sessions`, Codex recognises a `<yyyy>/<MM>/<dd>`
  directory by shape, Claude Code and Cowork resolve a project directory from
  any path below it, Cursor resolves a workspace or an agent, and AntiGravity
  resolves which of its two roots a change was in. Each of them refuses to
  narrow what it cannot — `~/.claude/sessions`, Codex's lock directory,
  AntiGravity's summaries store — and sweeps instead, because an entry
  appearing in any of those can make a session far older than the cutoff worth
  tailing.
- **`FSEventBatch.isDirectory(_:)`** — whether FSEvents said a delivered path is
  itself a directory. Meaningful only under `CreateFlags.fileEvents`, which is
  what makes FSEvents report per-item flags at all.
- **`IngestConfiguration.discoveryDebounce`** — how long a routed discovery
  waits for the rest of its burst. Default 250 ms.
- **`GrokBotLiveAdapter`** — Grok Bot is now live, not just indexed. A
  conversation is a JSON document the desktop client rewrites whole, so
  `GrokBotTranscriptTailer` diffs the file against itself rather than walking
  it: a poll asks which entries are new and which of the ones already read have
  stopped streaming, and the cursor is `.blobHead(<id of the last entry
  consumed>)` because entry ids survive a rewrite and a byte offset does not.
  Two `stat` calls short-circuit a poll with nothing to read — the client
  rewrites the file on every step of a streaming reply. A streaming entry
  produces `thinking` and nothing else; the words come out of the read that
  finds the flag cleared. `send-message` is the bot answering the person and a
  `message` with `role: "user"` is inbound, matching `GrokBotSessionAdapter`
  exactly, and renames, automations, widgets, secret requests, and attachments
  ride in `note` rather than pretending to be turns.
- **A needs-you signal for Grok Bot.** The roster slice travels as an auxiliary
  path and its `awaitingUserResponse` becomes
  `permissionRequested(id: "grokbot:<bot>", tool: nil)`, resolving when the flag
  clears, stamped with the roster file's own mtime. It is the only field
  anywhere in this store that says a person is needed, and a conversation
  carrying it is discovered however old its timestamps are.
- **Liveness about the client, not the conversation.** The conversation runs on
  xAI's servers, so no `Grok Bot` process and no fresh
  `~/.grokbot/local-exec-supervisor.json` heartbeat ends every conversation at
  once, a running client with a replica written in the last two minutes is
  alive, and a running client with a quiet conversation answers `unknown`
  however long the quiet has lasted — idle is not ended. That heartbeat is the
  only file in `~/.grokbot` this package opens, and the directory is
  deliberately not watched: its neighbours hold a daemon token and a
  credential.
- **`AgentSessionKitInfo`** — the version of the package, written down where
  a statically linked host can read it. There is nothing else to ask: once
  this code is compiled into somebody's binary there is no bundle, no
  `Info.plist`, and no dylib left to interrogate. `version` is pinned to the
  top released section of this file by `AgentSessionKitInfoTests`, so the
  constant and the changelog cannot drift apart without failing the suite.
  `repositoryURL` and `releaseNotesURL(for:)` are there so a host showing the
  number has somewhere to send the reader; the tag normalizer tolerates the
  `v` prefix this project does not use, because a caller reading a tag out of
  the GitHub API should not have to know that.
- **A release workflow.** Pushing a bare `X.Y.Z` tag runs
  `.github/workflows/release.yml`: it refuses the tag unless
  `AgentSessionKitInfo.version` and a `## [X.Y.Z]` changelog section both
  agree with it, builds, tests, and then publishes a GitHub Release whose
  notes are that changelog section. Every check fails loudly — a tag that
  does not match its own source is not a release, and the workflow would
  rather publish nothing than publish a lie.
- **[RELEASING.md](RELEASING.md)** — the semver policy while this package is
  0.x, the exact steps to cut a version, what a consumer has to do
  afterwards, and the rule that a published tag never moves.

### Changed
- **The periodic save writes the cursors that moved, not all of them.** The
  save had one bit of state — "something moved" — and answered it by writing
  every cursor the coordinator held. One harness appending a transcript line a
  second moves exactly one, so a board with seven hundred sources rewrote seven
  hundred every two seconds to record it, which on a live host showed up as
  `ftruncate` and `guarded_pwrite_np` near the top of the profile. The flag is
  a set of paths now. Shutdown still writes everything, which is what makes a
  source that was registered and never produced an event resume rather than
  re-seed. A refused save re-owes its paths, and the set is taken ang checked containment before, and `mightBeSessionFile` is a rule
  about names: Codex's "any `*.lock` could be a thread" claimed every writer
  lock Grok rewrites and every presence file AntiGravity heartbeats, and
  Cursor's "any `*.jsonl`" claimed every Claude Code transcript. Each of those
  was a full sweep. FSEvents also announces every watch root as a directory
  event the moment a stream arms, which woke every adapter once per launch for
  news that was not news.
- **`IngestConfiguration.rediscoverEvery` is 60 s, was 15 s.** It is the safety
  net now rather than the mechanism: a session that appears while the pipeline
  runs is found by routing, in well under a second. It is also still the only
  pass that drops a source, because "nobody discovered this" needs somebody to
  have looked everywhere. `rediscoverThrottle` still defaults to 3 s and is now
  per adapter — Grok being rewritten is no reason to make Claude Code wait.
- **Discovery does not re-read what cannot have changed.** Each adapter keeps
  what it derived from a file until that file moves: Claude Code and Cowork key
  a transcript's head on the *inode*, because an append-only file that grew by
  a thousand lines has the same first three; Grok keys a source on its
  `summary.json`; Cursor keys the conversation card on the store's own stamp;
  AntiGravity keys the summaries index on the store *and* its WAL, since in WAL
  mode that is where the writes land.
- **Grok's writer-lock probe is asked last, and remembered.** It is a `readdir`
  plus an `F_GETLK` per lock file, Grok keeps one lock per mutable file, and it
  ran for every session in the store on every pass — about seven hundred
  syscalls, and the single most expensive thing the pipeline did at rest. It is
  asked only after the mtimes and the registry have failed to answer, and only
  when the answer can have changed: taking a lock creates a file, which moves
  the directory's mtime, and a session doing anything moves one of its logs. A
  *held* verdict additionally expires after thirty seconds, because a lock is
  released without leaving a trace on disk.
- **Codex's second pass no longer re-walks history for the same unresolvable
  ids.** The whole-tree walk that finds a locked thread whose rollout predates
  the cutoff kept running, every year of it, for lock files left behind by
  threads whose rollouts are long gone. `CodexRolloutIndex` remembers where a
  rollout was found and which ids have none; a rollout that appears later is
  found by the first pass, on the notification that creates it.
- **A liveness probe reads a machine-wide registry once per pass, not once per
  session.** `ClaudeLiveAdapter.probeLiveness` answers by reading
  `~/.claude/sessions` — a directory listing, a JSON parse per entry, a
  `ctime(3)` parse per entry — and it is asked once per session, so two hundred
  sessions read the same directory two hundred times every three seconds. Grok
  did the same with `active_sessions.json`. `RegistrySnapshot` holds such an
  answer while the file or directory it came from has not moved *and* it was
  read within a second, which is well under the interval a resolver ticks at.
  Discovery does not use it: it asks once per pass and wants the freshest
  answer there is.
- **AntiGravity asks the cheap questions first.** Whether a conversation is
  worth tailing is a disjunction of five facts, four of them `stat`s already
  half in hand and the fifth an `open`/`F_GETLK`/`close` on somebody else's
  presence file. The probe was asked first, so it was paid for every
  conversation in the store on every pass. Same answer, asked last.
- **`GrokBotSessionAdapter`'s key vocabulary is public.** The store path, the
  blob extension, the variant, `decodedKey`, `transcriptKey`, `rosterKey`,
  `rosterURL`, and `rosterRows` are what the live adapter reads the same
  directory with; a second copy of any of it is how a store ends up listed on
  one screen and missing from the other. No behaviour changed and nothing was
  renamed. `RosterRow` gains `awaitingUserResponse`, absent reading as `false`.

Measured over a synthetic home of 743 sources across five stores, a second
sweep with nothing changed went from 494 directory listings, 301 lock probes
and 677 file reads to 271, 1 and 0. On a real machine with 645 sessions
across six harnesses, the ingest pipeline leaves a `sample` of a live host at
rest altogether: no `discover` frame anywhere, and the liveness tick down from
886 samples to 74, of which three are Claude Code's probe rather than 715.

### Note
- Nothing here is breaking, so 0.3.0 is a minor bump over 0.2.0 (`fd0c95a`).
  It is the first tag to carry a published GitHub Release; 0.1.0 and 0.2.0
  exist as tags only. A host pinning this package `exact:` sees none of it
  until it bumps the pin and ships a build of its own — see
  [RELEASING.md](RELEASING.md).

## [0.2.0] - 2026-08-19

Grok Bot joins the provider list, Claude Cowork and ChatGPT Work become
first-class in the live layer, and the suite is green on CI for the first
time.

### Added
- **`GrokBotSessionAdapter`** — xAI's standalone `Grok Bot.app` is a listed
  provider. Its client caches every conversation under
  `~/Library/Application Support/Grok Bot/sand-client-persistence/`, where each
  file is named after the lowercase, unpadded RFC 4648 base32 of the key it
  holds, so discovery decodes stems through a new `Base32` and claims only
  `sand.client.slice.account.<account>.transcript.replicas.<bot uuid>`. The
  per-account `roster.last-roster` slice supplies the name a transcript does
  not carry, cached against its own mtime and size so a scan parses it once
  rather than once per bot. Entries are read from the transcript owner's point
  of view: `send-message` is the bot's own turn, an inbound `fromAgent`
  message is another bot prompting this one (name-prefixed, still `.user`), an
  `assistant` turn with a `toAgent` is this bot answering that one
  (`→ Name: …`), and renames and attachments count as turns without being
  shown. File order is kept, because a couple of conversations have
  `timestampMs` running backwards. `lastActiveAt` is the later of the newest
  entry and the roster's `lastActivityAt` — the two clocks disagree in both
  directions.
- **Grok Bot is read-only, and says so.** `SessionProvider.grokBot` reports
  `supportsDeletion == false`, the adapter fails closed with
  `SessionDeleteError.providerIsReadOnly(.grokBot)`, and
  `SessionResumeCommandBuilder` refuses on every variant: the conversation
  runs on xAI's servers and there is no CLI to hand it back to. `model` is
  always `nil` for the same reason — the run left no local trace of what
  answered.
- **`Harness.grokBot`** — Grok Bot is its own harness, not a second name for
  Grok Build. They share a company and nothing else: one is a local CLI with
  rollouts on disk, the other a cloud bot whose client caches conversations.
- **`ClaudeCoworkLiveAdapter`** — Claude Cowork is now live, not just indexed.
  Discovery walks `~/Library/Application Support/Claude/local-agent-mode-sessions/**/.claude/projects`
  through `ClaudeCoworkPaths`, the same sweep the on-disk index uses, so a
  transcript can never be live here and missing there. Cowork writes
  byte-identical JSONL to Claude Code, so the record mapper, the tailer, and
  the seeding rules are shared through a new `ClaudeSourceBuilder` rather than
  copied; only the roots and the liveness rule are the adapter's own.
  Liveness has no pid file and no writer lock to read, so it is taken from the
  process that launched the run: a binary under `/Applications/Claude.app`
  whose environment carries this session's `CLAUDE_CODE_SESSION_ID` → alive
  with that pid; otherwise a transcript written in the last two minutes →
  alive, longer than ten → dead, and `unknown` in between.
- **ChatGPT Work is its own harness in the live layer.** `CodexLiveAdapter`
  keys a rollout by `session_meta.originator` through `CodexOriginator`, so a
  thread written by ChatGPT Work mode in the desktop app
  (`originator == "codex_work_desktop"`) becomes
  `SessionKey(.chatgptWork, …)` and every event, child link, and cursor
  follows that key. Anything unrecognised — including a rollout with no header
  — stays on `.codex` rather than being invented as ChatGPT Work usage.
- **`SourceAdapter.handledHarnesses`** — the harnesses an adapter can key and
  probe, defaulting to `[harness]`. `CodexLiveAdapter` reports
  `[.codex, .chatgptWork]`, and `LivenessResolver` now indexes adapters by
  this rather than by the primary harness; without it every ChatGPT Work
  session would get no probe at all and resolve `unknown` forever.

### Fixed
- The two `ClaudeProjectPath` round-trip tests no longer depend on the shape of
  `NSTemporaryDirectory()`. A GitHub runner's temp path contains `_`
  (`/var/folders/df/…wsm_g8s…gn/T/`), which `encode` maps to `-` like every
  other lossy character and no decode can put back, so both expectations
  failed on CI for a reason that was never the decoder's. Those two fixtures
  are rooted at `/private/tmp`, every component of which survives the
  encoding; the rest of the suite still builds its trees under
  `NSTemporaryDirectory()`.

## [0.1.0] - 2026-08-19

First tagged release: the extraction from Vibe Bar plus the whole live layer.

### Fixed
- Discovery no longer runs hot: an unknown-path FSEvent triggers rediscovery only when some adapter's new `SourceAdapter.mightBeSessionFile(path:)` says the path could be a session (sidecars such as Grok's `summary.json`, Claude's `tool-results/`, and AntiGravity's presence locks no longer do); the rediscovery throttle is 3 s; each adapter's `discover` runs off the coordinator's actor; `CodexLiveAdapter` caches rollout seeds by inode; `GrokLiveAdapter` probes writer locks only for directories written within three days of the cutoff.
- `SessionStateReducer`: a `liveness` verdict no longer counts as a heartbeat (a hung session can go stale again), and a `sessionStarted` stamped before a session's `endedAt` merges identity instead of reviving it. `LivenessResolver` re-asserts every verdict every 10 ticks (`reassertEvery`) so a host whose state moved underneath it hears "still dead" again.
- `IngestCoordinator` now emits a `sessionStarted` carrying the adapter's seed identity when it registers a source, stamped with the process start or the file's birth time — pids, parents, and directory-decoded cwds finally reach the host. `SessionStateReducer` treats a `sessionStarted` for a live, already-tracked session as an identity merge rather than a restart.

### Added
- **`ProcessLinker`** — infers the parent/child links between sessions that no
  log records, which is the only way a Claude Code tool call that ran
  `codex exec` is ever seen as one pair. Given the current identities and a
  `ProcessTableReading` it proposes one `ProcessLink` per parentless session:
  first from the environment (a well-known session-id variable in the child's
  own environment naming a session on the board → `.envInherited`, high
  confidence), then from the spawn tree (`ancestors(of:)`, or a pid-carrying
  variable for a child that was re-parented → `.spawnedProcess`, medium).
  Refuses self-links, cycles through recorded *or* proposed parents, and every
  ambiguous match — two sessions on one pid, one id claimed by two harnesses.
  Ordered by child key, so two runs over the same inputs agree.
  - `linkFromToolCommand(parent:command:startedAt:candidates:)` is the pure
    hook for the case with no pid at all: a shell command from the parent's log
    matched against a candidate of the harness that command launches, whose
    `procStart` is within ±10 s and whose cwd matches the parent's. Ambiguity
    answers `nil` rather than guessing. A host wires it to its own event
    stream; `infer` never calls it.
  - `identityPatches(from:)` turns links into `SessionIdentityPatch`es a host
    feeds back through `AgentEventKind.identityUpdated`.
- **`SessionEnvironmentVariables`** — one table of the variables each harness
  passes to the processes it launches (`CLAUDE_CODE_SESSION_ID`,
  `CODEX_SESSION_ID` / `CODEX_THREAD_ID`, `GROK_SESSION_ID`,
  `CURSOR_AGENT_CHAT_ID`, `ANTIGRAVITY_CONVERSATION_ID` /
  `ANTIGRAVITY_TRAJECTORY_ID`, plus `CLAUDE_PID` for the pid-carrying kind).
  `CursorLiveAdapter.chatIDVariable` and
  `AntigravityLiveAdapter.conversationEnvironmentKey` now read from it rather
  than spelling their own name, so the cross-harness linker and the
  per-harness probes cannot disagree.
- `ParentLink.precedence` — `manual` > `subagent` > `envInherited` >
  `spawnedProcess`, written down once so everything that has to choose between
  two answers chooses the same way.
- `SessionIdentityPatch` gains `parent`, `parentLink`, `gitRoot`, and
  `worktreePath`. Backward compatible: a patch encoded before they existed
  still decodes, and `isEmpty` accounts for them. `applied(to:)` applies the
  parent by `ParentLink.precedence` rather than last-writer-wins, which is
  what makes `.manual`'s "never overwritten" true whoever emits the patch and
  stops a three-second liveness tick from demoting a logged spawn.
- `AgentEventKind.textBody(role:text:toolCallID:)` + `TextBodyRole` — full-text bodies for hosts that keep a searchable index; reducer treats it as a heartbeat; adapters cap at `AgentEventKind.textBodyLimit` (32 KiB).
- **`ClaudeLiveAdapter`** — the first live `SourceAdapter`. Discovers transcripts under `~/.claude/projects` and `~/.config/claude/projects`, counting a session active when it was written to since the cutoff *or* when `~/.claude/sessions` names a process driving it; returns subagent transcripts as sessions of their own, keyed `<session id>/agent-<agent id>`.
  - `ClaudeRecordMapper` — pure, stateless translation of one transcript line into events: prompts (`isMeta` context excluded), thinking, assistant prose, tool calls normalised to `ToolKind` by `ClaudeToolMapping`, tool results with their `toolUseResult` sidecar text, usage with cache reads and writes folded together, `end_turn` turn ends, compaction, pinned titles, worktree moves, and queued prompts.
  - `ClaudeTranscriptRecord` — lenient parsing: unknown record types and fields cost nothing, `message.content` is tolerated as a string or a block array, and `tool_use` inputs are narrowed to a whitelist so an `Edit` does not pull a file body into memory.
  - `ClaudeSessionsDirectory` / `ClaudeLiveSession` — the pid ↔ session ↔ cwd table liveness rests on, since Claude Code holds no lock on its transcript. Its `procStart` is parsed as **UTC**, which is how Claude Code writes it.
  - `ClaudeSubagentLinker` — joins the parent's `Task` tool-use id to the child's `agent-<id>.meta.json` at discovery, and announces `subagentStarted` / `subagentFinished` on the parent's stream.
  - `ClaudeProjectPath` — best-effort, file-system-checked decoding of the lossy project-directory encoding, for the last-resort case where neither the sessions entry nor the transcript head names a cwd.
- **`CodexLiveAdapter`** — the second live `SourceAdapter`. Discovers
  `~/.codex/sessions/<yyyy>/<MM>/<dd>/rollout-*.jsonl` and
  `~/.codex/archived_sessions` by directory name so a machine with years of
  transcripts costs a `readdir` per day rather than a `stat` per file, and
  always includes a thread whose `~/.codex/thread-writer-locks/<id>.lock` is
  held, however old its rollout. Liveness comes from that lock — Codex is Rust,
  so it is a `flock(2)` the kernel will not attribute, which
  `LockFileProbe.LockState.heldByUnknownOwner` reports and this adapter reads
  as held; with no lock file at all it falls back to the rollout's age.
- `CodexRecordMapper` — pure, static, `Sendable` mapping from one rollout line
  to `AgentEvent`s, with the duplicate halves of Codex's two-audience log
  resolved by choosing a source: prompts from `event_msg.user_message`, prose
  from `response_item.message`. A `patch_apply_end`, `web_search_end`, or
  `mcp_tool_call_end` carrying a non-`call_`-prefixed id is expanded into a
  tool-call pair, because work the desktop app's JavaScript sandbox did is
  recorded nowhere else. Token usage is taken from `last_token_usage`, which is
  the per-step delta the reducer sums, never the running total.
- `CodexRolloutRecord` / `CodexJSON` — a lenient, `Sendable` value tree for
  records whose shape changes between Codex vintages and between surfaces.
- `CodexSubagentLinker` — remembers `sub_agent_activity` spawn edges so a child
  thread discovered on its own is seeded with the parent that spawned it and
  the call id that did it.
- **`GrokLiveAdapter`** — the third live `SourceAdapter`, and the first whose
  session is several files rather than one. Discovers
  `~/.grok/sessions/<percent-encoded cwd>/<session id>/`, seeding the working
  directory from the directory's own name and the title, model, and agent name
  from `summary.json`. A session listed in `~/.grok/active_sessions.json` or
  holding one of its per-file writer locks is discovered whatever its mtime
  says.
  - `GrokSessionTailer` — a `JSONLTailer` per file, merged into one stream
    ordered by the source's own timestamp and re-stamped with one monotonic
    sequence. Its cursor is a `SourceCursor.composite` keyed by path, so one
    file rotating re-seeds that file and leaves the others where they were.
  - `GrokRecordMapper` — pure, static, `Sendable` mapping for
    `events.jsonl`, `updates.jsonl`, and `chat_history.jsonl`, with a
    documented table naming which file each fact is read from. Prompts, prose,
    reasoning, and the whole tool-call lifecycle come from `updates.jsonl`;
    turn boundaries, permissions, and the model come from `events.jsonl`;
    nothing is read from `chat_history.jsonl`, whose every fact appears in
    `updates.jsonl` stamped and in a shape that has not changed between
    releases. `phase_changed` is dropped by default — two of its phases fire
    per token — and `Options.includePhaseNotes` turns on a note for the rest.
    `turn_started` deliberately does not open a turn: it is not written once
    per prompt, and the prompt is.
  - `GrokToolCall` — resolves a call's name, `ToolKind`, and target from the
    three places Grok records them, preferring the `_meta["x.ai/tool"]`
    descriptor over the ACP `kind` over the display title. A descriptor
    `namespace` that is not the harness's own names an MCP server.
  - `GrokRecords` — `GrokJSON` plus lenient decoders for the three line shapes,
    for `summary.json` and `signals.json`, and for the `active_sessions.json`
    registry, whose entries are matched by any string field so that a renamed
    field degrades into "listed" rather than into "nothing is running".
  - `GrokSessionsPath` — exact, lossless decoding of the percent-encoded
    working directory a session directory is named for.
  - Liveness: the registry first — a listed pid missing from the process table
    is an entry that outlived a killed process, and is read as dead — then the
    per-file `flock(2)` locks, which the kernel will not attribute because Grok
    is Rust, then the session directory's age.
- **`CursorLiveAdapter`** — the third live `SourceAdapter`, and the first over a
  database rather than a log. Discovers `~/.cursor/chats/*/*/store.db` by
  `meta.json`'s `updatedAtMs` and the store's own mtime, and includes a store
  whatever its age when a `cursor-agent-worker-*.pid` names a live process and
  the store's project has a `worker.sock`. A session's `primaryPath` is the
  `.db`, so `IngestCoordinator` registers the `-wal` / `-shm` siblings that
  actually move during a turn. Liveness: a worker pid whose environment carries
  `CURSOR_AGENT_CHAT_ID` for this agent (or whose cwd is the session's) is
  alive; failing that a WAL written in the last 30 s is alive, a `worker.sock`
  that accepts a connection is unknown, and a store quiet for ten minutes is
  dead. The command line is never read — `cursor-agent` carries its API key in
  argv.
  - `CursorStoreReader` — read-only access to the store through
    `LiveSQLiteReader`, and the incremental walk of its content-addressed blob
    graph. Split in two on purpose: `walk` finds where the messages are without
    parsing any JSON, `decode` parses only the ones a caller needs. A second
    walk carrying the first one's visit set fetches only the new turn, which
    holds whether a new head re-lists the conversation or chains to its
    predecessor.
  - `CursorSessionTailer` — composes the store walk with a `JSONLTailer` over
    the thin transcript, under one `.composite` cursor. The store's half is
    `.blobHead("<head>|<anchor>")`: the head answers "did anything change" for
    the price of one small query, and the anchor — the id of the last message
    emitted, stable because the store is content-addressed — is what a
    relaunched host resumes from without re-emitting or re-parsing a
    conversation.
  - `CursorMessageMapper` / `CursorToolMapping` — pure translation of one store
    message: the `<user_query>` wrapper stripped off a prompt, reasoning
    reported as a state and never as text, tool calls normalised to `ToolKind`
    with arguments narrowed to a whitelist, tool results paired on Cursor's own
    call id, and a `system` message dropped whole.
  - `CursorThinTranscriptMapper` — the turn skeleton. It owns `userPrompt` and
    `turnEnded` and the store owns everything else, because the reducer counts
    a turn per prompt and two sources reporting one would double every turn. An
    IDE-started agent has no transcript, and then the store owns `userPrompt`
    too.
  - `CursorPaths` / `CursorStoreMeta` / `CursorAgentMeta` / `CursorWorkerProbe`
    — the cwd slug that joins a store to its transcript, the hex-JSON
    conversation card, the `meta.json` sidecar, and the two probes that tell a
    live `cursor-agent` from the pid file and socket one leaves behind when it
    crashes.

### Changed
- `LiveSQLiteReader` and `ProtobufWireReader` are `public`. Both are read by
  `AgentSessionLive`'s Cursor adapter, and a second copy of the open flags, the
  busy timeout, the snapshot fallback, and varint framing is how two modules
  end up disagreeing about somebody else's live database. Behaviour is
  unchanged.
- **`AntigravityLiveAdapter`** — the third live `SourceAdapter`, and the first
  over a store that rewrites rather than appends. Covers both data roots —
  `~/.gemini/antigravity-cli` (`variant` `"cli"`) and `~/.gemini/antigravity`
  (`"ide"`) — with discovery unioning the CLI's `conversation_summaries.db`
  against a walk of both `conversations` directories, since that index names
  only a fraction of the databases on disk. Freshness is the newer of a store's
  own mtime and its `-wal` sibling's, because in WAL mode the `.db` can sit
  untouched through a busy hour. Liveness takes, in order: a held
  `presence/<id>.lock`, an `agy` process whose `ANTIGRAVITY_CONVERSATION_ID`
  names the conversation (which also yields a pid), a presence file touched
  within a minute, the index's `killed` / `not_fully_idle` flags, and last the
  store's age.
- `AntigravityConversationTailer` — diffs instead of walking. A tool call is one
  `steps` row whose `status` column walks `PENDING → RUNNING → DONE` in place,
  so each poll re-reads the rows still open behind its cursor and emits only
  the transitions. Cursor is `.rowID(<highest idx>)`; a resume re-reads the last
  32 rows and adopts them without replaying, which leaves one documented gap —
  a step that opened *and* closed while the host was down produces neither half.
- `AntigravityStepMapper` — pure mapping of one row plus its previous state to
  events: `USER_INPUT` to a prompt and a turn, `PLANNER_RESPONSE` to thinking
  and then prose, tool rows to a matched start/finish pair, `WAITING` (and an
  unfinished `ASK_QUESTION`) to a permission request and its resolution, and
  `ERROR_MESSAGE` to a note. Usage carries prompt tokens only, and only for a
  step that names the model request it billed against — the payload records no
  completion count this decoder is willing to claim.
- `AntigravityStepType` / `AntigravityStepStatus` / `AntigravityStepSource` /
  `AntigravityTrajectorySource` / `AntigravityTrajectoryType` — the complete
  enum tables (118 step types among them), decoded from the `agy` binary's
  embedded `FileDescriptorProto` on 2026-08-19 rather than inferred from a
  corpus, each with a `label` and, for step types, a `ToolKind`.
- `AntigravityStepPayload` — a shallow, tolerant decode of the undocumented
  `steps.step_payload` protobuf: start and end timestamps, step source, the
  `ToolCall` submessage, the repeated status-transition log, prompt tokens, the
  request id, and a text preview that refuses anything reading as an identifier
  rather than guessing.
- `AntigravityConversationReader` / `AntigravitySummariesReader` — read-only
  SQLite over a conversation database and over the CLI's side index, tolerating
  a live `-wal` and an older build missing the newer summary columns.
- `AntigravityConversationRegistry` — holds what only the summaries store knows
  (parent conversation, `killed`, `not_fully_idle`) so a poll and a synchronous
  liveness probe can have it without running SQL, and turns a
  `parent_conversation_id` into `subagentStarted` on the parent's stream.

### Changed

- `ProtobufWireReader` and `LiveSQLiteReader` are `public`. Both were internal
  to `AgentSessionKit`; the live adapters over SQLite-backed stores need them,
  and a second copy of either would drift. Visibility only — no behaviour
  changed.

### Added

Initial extraction from [Vibe Bar](https://github.com/AstroQore/vibe-bar),
where this code lived inside the application target.

- **`AgentSessionKit`** — session discovery, parsing, and indexing for eight
  harnesses across seven on-disk providers: Codex / ChatGPT Work, Claude Code,
  Claude Cowork, Gemini CLI, AntiGravity, Grok Build, and Cursor.
  - `SessionProviderAdapter` and `SessionProviderRegistry`, one adapter per
    provider, each taking an explicit `homeDirectory`.
  - `SessionIndexStore` — SQLite + FTS5 (`trigram`) index over sessions and,
    optionally, message bodies. No default location: the caller names the
    file.
  - `SessionIndexService` — incremental refresh keyed on a nanosecond
    mtime + size fingerprint, with the WAL sibling folded in so a live SQLite
    store is not mistaken for an unchanged one.
  - `SessionDeleter` and `SessionDeletionPlan` — deletion described as data
    and re-verified at execution time; refuses symlinked targets, paths
    outside a provider root, and the three providers whose stores another
    running app owns.
  - `SessionResumeCommandBuilder` — the shell line that reopens a session.
  - `Harness` / `HarnessCatalog` — naming only. The billing axis stays with
    the host application.
  - Utilities: `JSONLLineScanner`, `JSONLHeadTail`, `RealHomeDirectory`,
    `ClaudeCoworkPaths`, `CodexOriginator`, `KitLog`.
- **MCP transport** — `MCPSocketServer` (newline-delimited JSON-RPC over a
  0600 `AF_UNIX` socket, with stale-socket recovery that will not unlink a
  live peer), `MCPStdioBridge` (byte pump for clients that spawn a command),
  and the wire types `MCPJSON`, `MCPRequest`, `MCPResponse`, `MCPRPCError`,
  `MCPTool`, `MCPResource`, `MCPToolFailure`, `MCPArguments`. Dispatch,
  tool catalogs, and DTOs stay with the host.
- **`AgentSessionLive`** — the unified event model, the state reducer, and
  the source protocols for the file-watching and incremental-tailing layer.
  The watcher and the per-harness adapters are still to come; everything they
  will speak is here.
  - `SessionKey` — a harness plus that harness's own session id, with a
    stable `"<harness>:<id>"` string form that survives ids containing
    colons. `SessionIdentity` and its sparse `SessionIdentityPatch` carry
    everything else known about a session, and `ParentLink` records *why*
    two sessions are believed to be parent and child.
  - `AgentEvent` / `AgentEventKind` — one harness-agnostic vocabulary for
    prompts, turns, thinking, tool calls, permission prompts, subagents,
    usage, compaction, session end, and liveness. `RawRef` points back into
    the source for drill-down; `ToolKind` normalises the tool names eight
    harnesses spell eight ways.
  - `SessionStateReducer` — a pure, total fold from events to a
    `SessionSnapshot`: derived `SessionState`, the `PendingSet` of open tool
    calls / children / permission prompt, turn and tool counters, token
    totals, and staleness recomputed against an injected clock.
  - `SourceAdapter`, `SessionTailer`, `SessionSource`, `SourceCursor`,
    `LivenessHint`, and `ProcessTableReading` / `ProcessRecord` — the
    protocols a per-harness adapter implements, with the process table
    injected so that liveness is testable without depending on what happens
    to be running.
  - `EventText` and `ArgvSanitizer` — preview truncation, and credential
    redaction for command lines and process environments by both flag
    position and value shape.
  - `FSEventsWatcher` — one recursive watch over a set of roots, delivered as
    `AsyncStream<FSEventBatch>` with per-path coalescing. Roots that do not
    exist yet are watched through their nearest existing ancestor and the
    stream re-arms when they appear, so a harness installed after launch does
    not need a restart. Paths are filtered against the declared roots and
    rewritten back into the caller's own vocabulary, because FSEvents reports
    canonical paths (`/private/var/…` for a `/var/…` root) and a naive prefix
    filter would drop every event.
  - `JSONLTailer` — incremental tailing of one append-only JSONL file, given a
    `(Data, JSONLLineRef) -> [AgentEvent]` decoder. Detects rotation by inode
    and truncation by size, holds a half-written trailing line until its
    newline arrives, keeps the cursor at a record boundary so a persisted one
    always resumes cleanly, and seeds a cold start from a bounded window at
    the end of the file. A source that vanished yields nothing and keeps its
    cursor; a line the decoder rejects is skipped.
  - `SQLiteChangeWatcher` — change ticks for a `.db` and its `-wal` / `-shm`
    siblings, driven by an FSEvents batch, by a poll, or by both.
  - `IngestCoordinator` — the one thing a host starts. Owns the watcher, a
    tailer registry keyed by primary path, a per-path debounce (50 ms; 250 ms
    for database files), a safety-net poll (2 s for SQLite-backed sources,
    10 s for file-backed ones), and a rediscovery pass every 15 s. Emits
    `AsyncStream<AgentEvent>` and a second `AsyncStream<IngestNotice>` for
    diagnostics. Nothing inside the pipeline drops an event; see
    `TailerBackpressure`.
  - `SourceCursorStore`, with `InMemoryCursorStore` and `JSONFileCursorStore`
    — resume points persisted every two seconds when dirty and once more on
    `stop()`. A host with its own database implements the protocol instead.
  - `ProcessTable` — the real `ProcessTableReading`, over `proc_listpids`,
    `proc_pidinfo`, `proc_pidpath`, and `sysctl KERN_PROCARGS2`. Command
    lines, environments, and working directories are read only for the
    current user's own processes; the snapshot is cached so a liveness tick
    costs one read rather than one per session.
  - `LockFileProbe` — who holds an advisory lock on a file, via
    `fcntl(F_GETLK)`, distinguishing a named POSIX record-lock holder from a
    `flock(2)` lock the kernel will not name.
  - `LivenessResolver` — combines each adapter's `probeLiveness` with a
    generic `(pid, startTime)` check and emits `liveness` events only on a
    transition, because pids are recycled and a board that re-states an
    unchanged answer every three seconds is a board that re-renders forever.

### Changed from the Vibe Bar originals

- `MCPSocketServer` takes an `MCPLineHandler` and an explicit `socketPath`
  plus an `ensureDirectory` hook, instead of a concrete server type and a
  hard-coded `~/.vibebar/mcp.sock`.
- `MCPStdioBridge` is parametrized by `MCPStdioBridgeConfig` (flag,
  environment key, default socket path, and the not-running message) rather
  than hard-coding Vibe Bar's.
- `SessionIndexStore.init` requires a `url`.
- `CostUsageScanner.forEachJSONLLine` became `JSONLLineScanner.forEachLine`
  with identical semantics and return value.
- `AntigravitySessionReader` became `AntigravityGenMetadataReader`.

### Changed

- `PrivacyPreservingHash` is now `public`, for hosts that want the same
  content-addressed, unlinkable component the kit uses internally for
  session paths.
- `MCPStdioBridgeConfig.defaultSocketPath` is now `@Sendable () -> String`
  rather than a stored `String`, so a default that depends on the real home
  directory is resolved lazily, only when the socket path is actually
  needed, instead of being baked in when the config is built. A
  backward-compatible `String` initializer overload is still there for
  existing callers.
- `MCPStdioBridge` gained an instance API — `init(config:)` plus unlabeled
  `isRequested(arguments:)`, `socketPath(environment:)`, and `run(...)` — as
  a thin convenience over the unchanged static functions of the same names.
