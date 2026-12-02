# Official Harness Support Matrix

This document is the authoritative capability matrix for `debrief` across all **7 supported harnesses**: **Claude Code**, **Codex**, **OpenCode**, **Antigravity (`agy`)**, **Muse**, **Cursor**, and **Pi**.

## Status Legend

| Status | Meaning |
|---|---|
| **Supported** | Implemented end-to-end with hermetic test coverage and no material harness-specific fidelity gap. |
| **Partial** | Supported for the primary runtime path, with an explicit scope boundary, optional dependency, or conditional transcript field documented in the **Why** column. |
| **Upstream Limitation** | The upstream harness does not expose the underlying signal (hook event, token field, branch metadata, or team schema); `debrief` degrades cleanly without fabricating data. |

---

## Harness Paths & Telemetry Wiring Summary

| Harness | CLI Flag | Transcript Source (Default) | Skill Install Path | Optional Telemetry (`--with-hooks`) |
|---|---|---|---|---|
| **Claude Code** | `claude` | `~/.claude/projects/**/*.jsonl` (`CLAUDE_CONFIG_DIR`) + `~/.claude/usage-data/facets/*.json` | `~/.claude/skills/debrief` (or native plugin) | `PostToolUse` (`Skill\|Read`) + `StopFailure` merged into `~/.claude/settings.json` |
| **Codex** | `codex` | `~/.codex/sessions/**/*.jsonl` + `~/.codex/archived_sessions/**/*.jsonl.zst` | `~/.codex/skills/debrief` | `PostToolUse` merged into `~/.codex/hooks.json` |
| **OpenCode** | `opencode` | `$XDG_DATA_HOME/opencode/opencode.db` (SQLite `session_v2` + legacy `session` v1) | `$XDG_CONFIG_HOME/opencode/skill/debrief` | Zero-dep V2 plugin `$XDG_CONFIG_HOME/opencode/plugins/debrief-telemetry.js` |
| **Antigravity (`agy`)** | `agy` | `~/.gemini/antigravity{,-cli,-ide}/brain/**/.system_generated/logs/transcript.jsonl` + `conversation_summaries.db` | `~/.gemini/config/skills/debrief` | Dedicated `"debrief"` block (`PostToolUse` `read_file\|view_file`) in `~/.gemini/config/hooks.json` |
| **Muse** | `muse` | `$XDG_DATA_HOME/muse/sessions/**/session.jsonl` | `~/.agents/skills/debrief` | Managed hooks `$XDG_DATA_HOME/debrief/muse-hooks.json` via `$XDG_CONFIG_HOME/muse/settings.json` (`managed_hooks_path`; `PostToolUse` `read_skill` & `read_file` + `StopFailure`; pass `--merge-muse-hooks` to safely merge into an existing foreign file) |
| **Cursor** | `cursor` | `~/.cursor/projects/**/agent-transcripts/*.jsonl` (`CURSOR_PROJECTS_DIR`, guarded by `_looks_like_cursor()`) | `~/.cursor/skills/debrief` | `postToolUse` (v1) merged into `~/.cursor/hooks.json` |
| **Pi** | `pi` | `PI_CODING_AGENT_SESSION_DIR` → `settings.json` `sessionDir` → `<config>/sessions` → `~/.pi/agent/sessions/**/*.jsonl` | `~/.pi/agent/skills/debrief` | Global extension `~/.pi/agent/extensions/debrief-telemetry.ts` (`tool_result` + `turn_end`) |

---

## Tier 1: Single-Session Capabilities

### 1A. Transcript Mining, Tokens, Skill Loads & Hook Telemetry

| Capability | Claude Code | Codex | OpenCode | Antigravity (`agy`) | Muse | Cursor | Pi | Why (`Partial` / `Upstream Limitation`) |
|---|---|---|---|---|---|---|---|---|
| **Transcript mining** | Supported | Partial | Supported | Supported | Supported | Partial | Supported | **Codex (`Partial`):** `.jsonl` rollouts work out-of-the-box; compressed `archived_sessions/*.jsonl.zst` archives require `zstd` on `PATH` (flagged by `debrief doctor`). **Cursor (`Partial`):** Mines `~/.cursor/projects/**/agent-transcripts/*.jsonl` guarded by `_looks_like_cursor()`; legacy `state.vscdb` SQLite KV blobs are explicitly excluded (see Deferred Follow-Ups). |
| **Token accounting (`in`, `out`, `cache_read`)** | Supported | Supported | Supported | Supported | Supported | Partial | Supported | **Cursor (`Partial`):** Parses `input_tokens`/`prompt_tokens`, `output_tokens`/`completion_tokens`, and `cache_read_input_tokens`/`cacheReadTokens`/`cached_tokens` when present; Cursor JSONL transcripts that omit `usage` blocks report `0`. |
| **Cache-write token accounting (`cache_write`)** | Supported | Supported | Supported | Upstream Limitation | Supported | Partial | Supported | **Antigravity (`Upstream Limitation`):** AGY protobuf-derived transcripts report `input`, `output`, and `cache_read` on `PLANNER_RESPONSE`, but do not emit `cache_write` (`tokens_cache_write` is always `0`). **Cursor (`Partial`):** Recorded when `cache_creation_input_tokens`/`cacheWriteTokens` is present in transcript `usage`. |
| **Read-only `SKILL.md` & skill invocations** | Partial | Supported | Supported | Supported | Supported | Partial | Supported | **Claude Code (`Partial`):** Captures `Skill` calls, read-only `Read` of `SKILL.md`, `Base directory for this skill:` injections, and non-builtin `<command-name>` invocations; pure system-prompt `.claude/agents/*.md` frontmatter `skills:` preloads leave no transcript evidence. **Cursor (`Partial`):** Captures `skill`/`read_skill`, read-only file reads (`read`/`read_file`/`view_file`/`readfile`), and read-only shell commands (`cat`/`head`/`tail`/`sed` without `-i`, etc.) on `SKILL.md`; workspace `.cursor/rules/*.mdc` files are not counted as skill loads. |
| **Hook telemetry: `skill-load`** | Supported | Partial | Supported | Supported | Partial | Supported | Partial | **Codex (`Partial`):** `~/.codex/hooks.json` `PostToolUse` requires interactive trust via `/hooks` inside Codex CLI. **Muse (`Partial`):** Installed via `managed_hooks_path`, which is a single-slot setting; if a user already points `managed_hooks_path` at a foreign file, `debrief` leaves it untouched by default (pass `--merge-muse-hooks` to safely merge debrief's `read_skill`/`read_file` entries without touching existing hooks; transcript mining still covers Muse). **Pi (`Partial`):** Global extension `~/.pi/agent/extensions/debrief-telemetry.ts` requires `/reload` in active Pi sessions after install or upgrade. |
| **Hook telemetry: `model-failure`** | Supported | Upstream Limitation | Supported | Upstream Limitation | Partial | Upstream Limitation | Partial | **Codex, Antigravity (`agy`), Cursor (`Upstream Limitation`):** None of these three harnesses exposes a `StopFailure` (or equivalent model-failure) hook event, so `model-failure` telemetry is not emitted. **Muse (`Partial`):** Emitted via `StopFailure` when debrief owns `managed_hooks_path` or after opting into `--merge-muse-hooks`; skipped by default when a foreign `managed_hooks_path` is preserved. **Pi (`Partial`):** Emitted on `turn_end` when `message.stopReason === "error"` or `event.error` is truthy (never normal tool errors); requires `/reload` after install/upgrade. |

### 1B. Hook Health, Compaction, Repo/Branch & Model Routing Scorecard

| Capability | Claude Code | Codex | OpenCode | Antigravity (`agy`) | Muse | Cursor | Pi | Why (`Partial` / `Upstream Limitation`) |
|---|---|---|---|---|---|---|---|---|
| **Guard blocks & hook health / causes (`broken`, `friction`, `slow`, `flaky`, `resolved_historical`, `guarding`, `why`)** | Supported | Supported | Supported | Supported | Supported | Supported | Supported | All 7 extractors wire `HookTracker(tracks_skill_loads=True)` and shell command-family triggers (`command_families`, returning `""` when unmatched). `broken` is rate-gated (`failed >= 3` and `failure_rate_pct >= 5%`, with count fallback when total runs are unobservable); historical pre-fix failures/timeouts followed by `>= 5` clean runs downgrade to `resolved_historical`. Guard blocks are separated from tool errors and diagnosed by root cause (`subagent_without_skill`, `skill_not_triggered`, `context_lost`, `re_demanded`, `post_compaction`, etc.). |
| **Compaction detection** | Supported | Supported | Supported | Supported | Supported | Partial | Supported | Claude (`compact_boundary`), Codex (`compacted`), OpenCode (compaction records), AGY (`CHECKPOINT` starting with `"Resuming from a compaction"`), Muse (compaction events), and Pi (`compaction` records) are detected natively. **Cursor (`Partial`):** Detected when `compacted: true`, `isCompaction: true`, or `subtype == "compact_boundary"` is written to JSONL. |
| **Repository / workspace detection** | Supported | Supported | Supported | Supported | Supported | Supported | Supported | Extracted from session metadata / workspace URIs / SQLite project paths / `cwd` across all 7 harnesses, with parent-to-child project inheritance via `inherit_parent_projects()`. |
| **Git branch detection** | Supported | Supported | Upstream Limitation | Upstream Limitation | Supported | Partial | Upstream Limitation | **Claude (`gitBranch`), Codex (`git.branch`), Muse (`session.workspace_branch.observed`):** Recorded natively. **Cursor (`Partial`):** Extracted when `gitBranch` or `branch` appears in JSONL records. **OpenCode, Antigravity (`agy`), Pi (`Upstream Limitation`):** Upstream transcript/SQLite schemas do not record the active git branch name (`branch` is empty). |
| **Model Routing Scorecard (`task_shape x model`) & side-effect verification** | Supported | Supported | Supported | Supported | Supported | Partial | Supported | All 7 extractors run `ModelTurnTracker` + `finalize_routing_meta()` across the 8 deterministic task shapes (`irreversible_side_effect`, `debugging`, `multi_file_impl`, `single_file_impl`, `small_edit_or_format`, `planning_or_review`, `lookup_read_only`, `conversation_only`), mid-session tier escalations, executing-turn/tier-bound irreversible side-effect checks, and within-harness `ADD_CHECK` / `ESCALATE` / `DOWNGRADE` recommendations (configurable via `DEBRIEF_MODEL_TIERS_FILE`). **Cursor (`Partial`):** Older Cursor JSONL transcripts that omit `model` or `usage` fields classify under `model="unknown"` / `tier="unknown"`. |

---

## Tier 2: Subagent Topology

All parent/child and team session relationships are resolved by a single shared module, [`scripts/lib/debrief_topology.py`](../scripts/lib/debrief_topology.py) (`build_session_tree`, `rollup_skills_for_root`, `skill_load_split`). Topology resolution is pure and side-effect free: it never copies child `skill_loads` onto parent metas, guaranteeing exact token attribution with zero double-counting and enforcing `main_loads + subagent_loads == mined_loads` on every skill row.

| Capability | Claude Code | Codex | OpenCode | Antigravity (`agy`) | Muse | Cursor | Pi | Why (`Partial` / `Upstream Limitation`) |
|---|---|---|---|---|---|---|---|---|
| **Subagent invocation counting (`subagents`, `subagent_roles`)** | Supported | Supported | Supported | Supported | Supported | Supported | Partial | Claude (`Agent`/`Task`), Codex (`spawn_agent`), OpenCode (`task`/`subagent`/`agent`), AGY (`invoke_subagent`/`swarm`/`run_workflow`), Muse (subagent runtime events), and Cursor (`task`/`agent`/`subagent`/`launch_subagent`/`run_subagent`) are counted directly. **Pi (`Partial`):** Pi core has no built-in subagent tool; `debrief` recognizes extension-defined `subagent`, `task`, and `spawn_agent` tool calls. |
| **Symmetric parent↔child linkage (`debrief_topology.py`)** | Supported | Supported | Supported | Supported | Supported | Partial | Partial | Claude (`subagents/agent-*.jsonl` path + team linkage), Codex (`parent_thread_id`/`parent_session_id`/`forked_from_id`), OpenCode (SQLite `parent_id`), AGY (`conversation_summaries.db` `parent_conversation_id`), and Muse (symmetric `parent_session` + `child_sessions`) link reliably. **Cursor (`Partial`):** Links `subagents/<child>.jsonl` paths and `parent_session`/`parentSessionId` fields when separate child JSONL files exist; inline subagents without separate transcript files count under parent `subagents` only. **Pi (`Partial`):** Links child/branched sessions via `session.parentSession`; in-process extension subagents that do not write a child session JSONL file are counted under parent `subagents` only. |
| **`main_loads` / `subagent_loads` skill split** | Supported | Supported | Supported | Supported | Supported | Partial | Partial | Computed uniformly by `skill_load_split()` for every linked child session (`main_loads + subagent_loads == mined_loads`). **Cursor & Pi (`Partial`):** Applies whenever child subagents emit separate linked JSONL transcripts (see parent↔child linkage above). |
| **`--current` / `--session` child rollups & Stage 2 `subagent_skills`** | Supported | Supported | Supported | Supported | Supported | Partial | Partial | `filter_metas_by_sessions()` auto-includes transitive descendants (unless `--no-children`), and `_rollup_children()` attaches `child_summaries`, `rolled_up_children`, and `subagent_skills` to parent Stage 2 digests. **Cursor & Pi (`Partial`):** Applies to linked child session files. |

---

## Tier 3: Workflow / Team / Swarm Topology

| Harness | Status | What `debrief` Tracks | Why (`Partial` / `Upstream Limitation`) |
|---|---|---|---|
| **Claude Code** | **Supported** | **Claude Agent Teams**: Detects `TeamCreate` tool calls, `teamName`/`team_name` record and `Agent`/`Task` attributes, and safely reads `~/.claude/teams/<team>/config.json` (with path-traversal protection) to resolve `leadSessionId` / lead member. `debrief_topology.py` Pass 2 links unparented teammates under the resolved team lead with cycle-safe ordering. | Full team topology support for runtime-recorded sessions and team config files. Pure system-prompt `.claude/agents/*.md` frontmatter `skills:` declarations remain excluded (see Deferred Follow-Ups). |
| **Antigravity (`agy`)** | **Supported** | **Workflows & Swarms**: Counts `swarm` tool calls with `action == "add"` (both single-task and multi-item `tasks` arrays) and `run_workflow` invocations into `subagents`, `subagent_roles`, and `subagent_runs`, and links spawned child conversations via `parent_conversation_id` in `conversation_summaries.db`. | Full workflow/swarm counting and parent-conversation tree linkage; `cache_write` tokens and `StopFailure` hooks remain upstream limitations. |
| **Pi** | **Partial** | **Extension Subagent Tools**: Recognizes extension-defined `subagent`, `task`, and `spawn_agent` tool calls and links child session trees via `session.parentSession`. | **Upstream Limitation (native teams):** Pi core does not ship a built-in multi-agent team or swarm config schema; orchestration depends on user-installed extensions. |
| **Muse** | **Partial** | **Hierarchical Subagent Trees**: Tracks symmetric `parent_session` and `child_sessions`, subagent roles, and `max_depth` across nested subagent runs. | **Upstream Limitation (team config):** Muse models multi-agent work as parent/child subagent trees rather than a separate multi-session team config file. |
| **Codex** | **Partial** | **Spawned Agent Threads**: Counts `spawn_agent` calls with roles and links child rollout transcripts via `parent_thread_id` / `parent_session_id` / `forked_from_id`. | **Upstream Limitation (team config):** Codex rollouts expose parent thread linkage rather than a separate multi-agent team manifest. |
| **OpenCode** | **Partial** | **Parent/Child Task Sessions**: Counts `task`/`subagent`/`agent` tool invocations and links child SQLite sessions via `parent_id`. | **Upstream Limitation (team config):** OpenCode stores parent/child session trees in SQLite without a separate multi-agent team config schema. |
| **Cursor** | **Partial** | **Subagent Tool Calls & Subagent Transcripts**: Counts `task`/`agent`/`subagent`/`launch_subagent`/`run_subagent` calls and links `subagents/*.jsonl` or `parent_session`/`parentSessionId` child JSONL transcripts. | **Upstream Limitation (team config):** Cursor does not emit a separate multi-session team/swarm manifest, and inline subagents without separate JSONL files cannot be split into child sessions. |

---

## Known Upstream Limitations & Operational Caveats

1. **Claude Code pure system-prompt `.claude/agents/*.md` frontmatter `skills:` declarations** (`Upstream Limitation`):
   - **Why:** When Claude Code preloads skills into a subagent system prompt purely via `.claude/agents/*.md` frontmatter, no `Skill` tool call, `Read` of `SKILL.md`, `Base directory for this skill:` text block, or `PostToolUse` event is emitted into the transcript. `debrief` reports only runtime-observed skill loads and refuses to fabricate loads by statically scanning agent definitions on disk.
2. **Antigravity (`agy`), Codex, and Cursor lack a `StopFailure` hook** (`Upstream Limitation`):
   - **Why:** Unlike Claude Code (`StopFailure`), OpenCode (`session.execution.failed` / `session.error`), Muse (`StopFailure`), and Pi (`turn_end` error), upstream Antigravity, Codex, and Cursor do not provide a model/turn-failure lifecycle hook. Consequently, `debrief` cannot emit `model-failure` hook telemetry events for those three harnesses (tool errors and guard blocks are still mined directly from transcripts).
3. **Antigravity (`agy`) lacks `cache_write` token reporting in protobuf transcripts** (`Upstream Limitation`):
   - **Why:** Antigravity's protobuf-derived `transcript.jsonl` records expose `input`, `output`, and `cache_read` usage on `PLANNER_RESPONSE` turns, but omit cache creation (`cache_write`) token counts. `debrief` records `tokens_cache_write: 0` rather than estimating it.
4. **Cursor legacy `state.vscdb` SQLite KV blobs and `.cursor/rules/*.mdc` workspace rules** (`Upstream Limitation` / `Partial`):
   - **Why:** Legacy VS Code/Electron `state.vscdb` SQLite blobs use undocumented, version-shifting internal key/value schemas that lack reliable tool-call and token parity; `_looks_like_cursor()` explicitly rejects SQLite and binary files and mines only modern Cursor Agent JSONL transcripts (`~/.cursor/projects/**/agent-transcripts/*.jsonl`). Likewise, `.cursor/rules/*.mdc` workspace rule files are static prompt attachments without runtime skill-load telemetry and are not counted as skill loads.
5. **Codex `/hooks` interactive trust requirement and optional `zstd` binary** (`Partial`):
   - **Why:** Installing telemetry hooks writes to `~/.codex/hooks.json`, but Codex CLI requires the user to run `/hooks` interactively inside Codex to review and trust the hooks before Codex executes them. Additionally, Codex archives older rollouts as `.jsonl.zst`; because `debrief` has zero external dependencies, decompressing those archives shells out to the system `zstd` binary when present on `PATH`. `debrief doctor` explicitly prints both the `/hooks` trust reminder and a warning whenever `.jsonl.zst` archives exist without `zstd` in `PATH`.
6. **Muse single `managed_hooks_path` constraint** (`Partial`):
   - **Why:** Muse's `$XDG_CONFIG_HOME/muse/settings.json` supports only a single `managed_hooks_path` pointer rather than a mergeable array of hook files. If `managed_hooks_path` already points to a non-debrief hooks file, `debrief install --with-hooks` preserves it untouched by default and `debrief doctor` reports `hooks=external`. Pass `--merge-muse-hooks` to opt into safely merging debrief's tagged telemetry entries (`read_skill`, `read_file`, and `StopFailure`) into that existing file without touching foreign hooks (and `debrief uninstall` strips only debrief's entries). Muse transcript mining remains unaffected.
7. **Pi extension-defined subagent tools and `/reload` requirement** (`Partial`):
   - **Why:** Pi core delegates subagent orchestration to user extensions, so `debrief` detects the common extension tool names (`subagent`, `task`, `spawn_agent`) and links child sessions via `parentSession`. In addition, Pi loads global extensions at startup, so installing or updating `~/.pi/agent/extensions/debrief-telemetry.ts` takes effect only after running `/reload` (or restarting Pi).

---

## Deferred Follow-Ups (Arbiter Rulings)

The following three scope boundaries are binding arbiter rulings. Do not implement heuristic workarounds for them without an explicit architecture revision:

- `DEFER: Legacy Cursor state.vscdb SQLite KV parsing — Only Cursor Agent JSONL transcripts (~/.cursor/projects/**/agent-transcripts/*.jsonl, guarded by _looks_like_cursor()) are mined; legacy VS Code/Electron state.vscdb SQLite blobs are explicitly excluded due to undocumented, version-shifting internal schemas and missing tool/token parity.`
- `DEFER: Static parsing of Claude Code .claude/agents/*.md frontmatter skills: declarations — Debrief records only runtime-observed skill loads (Skill tool calls, read-only Read of SKILL.md, Base directory for this skill: injections, non-builtin <command-name> invocations, and optional PostToolUse telemetry); skills preloaded silently into subagent system prompts via .claude/agents/*.md frontmatter without transcript evidence are not inferred from disk.`
- `DEFER: Static parsing of Cursor .cursor/rules/*.mdc files as skill loads — Cursor skill loads are attributed exclusively from runtime-observed read-only SKILL.md reads, skill/read_skill tool calls, and optional ~/.cursor/hooks.json postToolUse telemetry; workspace .cursor/rules/*.mdc files are not statically scanned or counted as skill loads.`
