---
name: debrief
description: "Use when asked for a skills debrief, /debrief, a usage-insights-style report, or workflow recommendations across Claude Code, Codex, OpenCode, Antigravity (agy), Muse, Cursor, and Pi. Runs debrief (Stage 1 meta + Stage 2 cached semantic facets + optional hook telemetry) and renders an offline interactive HTML report."
---

# Multi-Harness Agent Debrief

Generate an `/insights`-grade operational debrief across **Claude Code**, **Codex**, **OpenCode**, **Antigravity (`agy`)**, **Muse**, **Cursor**, and **Pi** sessions. Deterministic scripts extract session metadata, cache semantic facets locally under `$DEBRIEF_DATA_DIR/debrief-cache/` (default `$XDG_DATA_HOME/debrief/debrief-cache/`), merge optional hook telemetry (`skills-usage.jsonl`) and git history, and render an offline interactive HTML report. Your job is to orchestrate parallel fast-tier facet extraction for uncached sessions and write the high-signal narrative synthesis and actionable workflow fixes.

By default, debrief runs across **all 7 mining harnesses (`muse,agy,claude,codex,opencode,pi,cursor`)** and **all repos** over the last **30 days**. Narrow or widen scope as requested:
- Current active session: `--current` (resolves via harness session env var or fail-closed CWD recency; pass `--harness` if two harnesses are active simultaneously).
- Explicit session(s): `--session ID` (repeatable, comma-separated, exact ID, unique >=8-char prefix, or `<harness>:<id>`) or `--sessions-file PATH`. Linked child subagents are auto-included unless `--no-children` is passed. Use `debrief sessions [--days N|--all-time] [--harness ...] [--limit N]` to list discoverable IDs.
- Single provider or all-time: `--harness <name[,name...]|all>` (strict validation; unknown names exit 2), `--since YYYY-MM-DD`, `--days N`, `--all-time`, or `--project SUB`.
- Optional skill alias mapping, skill directories, Cursor projects override, and model-tier overrides: pass `--aliases FILE` (or `DEBRIEF_ALIASES_FILE`). Skill directories are auto-discovered across existing global harness skill dirs plus repo-local `.claude/skills`, `.agents/skills`, `.cursor/skills`, and `skills/` for any `--repo` paths; passing repeatable `--skills-dir DIR` (or `DEBRIEF_SKILLS_DIRS`) strictly overrides auto-discovery. Set `CURSOR_PROJECTS_DIR` to override Cursor's projects directory (default `~/.cursor/projects`). Set `DEBRIEF_MODEL_TIERS_FILE` (default unset -> built-in `fast`/`standard`/`frontier` name heuristic) to a JSON map of exact model name, glob pattern, or substring -> `"fast"` | `"standard"` | `"frontier"`; missing, unreadable, or malformed files are safely ignored and fall back to the built-in heuristic.

Privacy boundary: local transcripts and cached facets stay under `$DEBRIEF_DATA_DIR/debrief-cache/` (never committed, never uploaded). Hook telemetry in `skills-usage.jsonl` stays content-free. Cite short session IDs in the report; never paste raw message text or secrets.

## Workflow (5 Steps)

### Step 1: Resolve Debrief CLI & Prepare Batches

Resolve the CLI in order:
1. If `debrief` is on `PATH` (installed via `npm i -g @linuxdynasty/debrief` or `~/.local/bin/debrief`), set `DEBRIEF="debrief"`.
2. Otherwise follow symlinks from this `SKILL.md` (`readlink -f`) and go up two levels (`skills/debrief/SKILL.md` -> package root containing `scripts/debrief.sh`), setting `DEBRIEF="bash $ROOT/scripts/debrief.sh"`.
3. Otherwise if `~/.local/bin/debrief` or `~/.local/share/debrief/runtime/scripts/debrief.sh` exists, use it directly (`DEBRIEF="$HOME/.local/bin/debrief"` or `DEBRIEF="bash $HOME/.local/share/debrief/runtime/scripts/debrief.sh"`).
4. Otherwise invoke `npx -y @linuxdynasty/debrief@latest` (always include `@latest` so `npx` does not reuse a stale `_npx` cache).

Run Stage 1 extraction and batch preparation first so cached session metadata is fresh, then run best-effort GitHub sync (auto-discovers active repositories from in-window sessions with a 15-minute freshness TTL — fails open with zero impact for offline or non-GitHub repos):

```bash
$DEBRIEF prepare --days 30 --max-new 100 --batch-size 10
$DEBRIEF sync-github --days 30 --best-effort
```

`sync-github` accepts the same scoping flags as `prepare`/`aggregate` (`--since`, `--all-time`, `--harness`, `--project`, `--current`, `--session`, `--sessions-file`, `--no-children`) plus `--min-repo-sessions`, `--max-repos`, `--no-auto-repos`, and `--force` (to bypass the 15-minute cache TTL). Pass repeatable `--repo` or `--gh-repo owner/name` anytime to explicitly restrict/override auto-discovery. `sync-github` caches content-free PR review metadata (universal across human reviewers, `reviewd`, ChatGPT/Codex, Claude, Cursor Bugbot, Copilot, and CodeRabbit) plus `papercut`-labeled issues under `$DEBRIEF_DATA_DIR/debrief-cache/github/`; `aggregate` auto-loads those local caches offline for all active repositories (pass `--no-github-cache` to ignore them).

Add `--since`, `--all-time`, `--project`, `--harness`, `--current`, `--session`, or `--sessions-file` if requested. `prepare`:
- Extracts/caches Stage 1 metadata (`tools`, `error_categories`, `languages`, `response_gaps`, `message_hours`, `skill_loads`, `turns_after_skill_load`, `post_load_attribution`, `git_commits`, `subagents`, and token/cache usage across all 7 mining harnesses) incrementally by file `mtime`.
- Auto-imports existing `~/.claude/usage-data/facets/*.json` so Claude sessions are not re-classified.
- Rolls child subagents into their parent coordinator digest (unless `--no-children`).
- Skips trivial sessions (`prompts < 2` and `tool_calls < 3`).
- Emits up to `--max-new` (default 100, newest first) uncached digests into `batch-01.json`, `batch-02.json`, ... and prints a JSON manifest.

### Step 2: Parallel Fast-Tier Facet Extraction (Stage 2)

If `manifest.facets_queued == 0`, skip directly to Step 3.

Otherwise, dispatch **one fast-tier subagent per `batch-XX.json` in parallel** (`haiku` on Claude, `flash` on `agy`, `muse-ember` on Muse, or a fast model on Codex/OpenCode). Give each subagent its batch file path and ask it to return strict JSON `{"facets": [...]}` with one object per digest in the batch using this exact schema:

```json
{
  "session_id": "<exact digest session_id>",
  "harness": "muse|agy|claude|codex|opencode|pi|cursor",
  "source_mtime": 0,
  "underlying_goal": "1 concise sentence describing what the user wanted",
  "goal_categories": {"<snake_case_category>": 1},
  "outcome": "fully_achieved|mostly_achieved|partially_achieved|not_achieved|unclear",
  "satisfaction": "satisfied|likely_satisfied|dissatisfied|frustrated|unsure",
  "friction_counts": {"<friction_type>": 1},
  "friction_detail": "1-2 sentences naming the concrete failure mode (or empty string)",
  "primary_success": "multi_file_changes|good_debugging|correct_code_edits|good_explanations|proactive_help|fast_accurate_search|none",
  "session_type": "single_task|multi_task|iterative_refinement|exploration|quick_question",
  "brief_summary": "1-2 sentences summarizing what happened and how it ended"
}
```

Use concrete `goal_categories` (e.g. `bug_fix`, `feature_implementation`, `ci_workflow_maintenance`, `pr_review_and_merge`, `performance_investigation`, `docs_and_process`, `refactoring`, `testing_and_verification`) and canonical `friction_counts` keys (`buggy_code`, `wrong_approach`, `hook_or_env_retry`, `stale_status`, `tool_failure`, `misunderstood_request`, `missing_path_probe`, `excessive_changes`, `context_loss`, `user_rejected_action`).

**Hooks are not friction by default.** Each digest carries `hook_health` (`failed`, `timed_out`, `blocked`, `retry_loops`). A guard hook that blocks an action once and the agent then complies is the hook working: do not record it as friction. Count `hook_or_env_retry` only when a hook failed to run or timed out (`hook failed (...)` in `error_samples`), when `retry_loops` is above zero (the agent hit the same guard 3+ times in a row), or when the retry was caused by missing local tool/env setup. Say which of those it was in `friction_detail`.

As each subagent replies, validate and write its facets atomically:

```bash
$DEBRIEF cache-write /path/to/batch-01-facets.json
```

(Or pipe JSON on stdin with `cache-write -`.) Re-run or fix any rejected record before proceeding.

### Step 3: Aggregate Across Harnesses, Hooks & Git

```bash
$DEBRIEF aggregate --days 30 --compare-prev --out "$WORK/aggregate.json"
```

Active git repositories are auto-discovered from in-window sessions (default `--min-repo-sessions 2`, capped at `--max-repos 10`, with `--no-auto-repos` to disable). Pass repeatable `--repo` to explicitly restrict/override auto-discovery, `--log` for extra telemetry logs, `--skills-dir` for explicit skill trees, and the same scoping flags used in Step 1.

`--transcript-root` is accepted by `sessions` and `prepare` but **not** by `aggregate`. If you used `--transcript-root` in Step 1, scope Step 3 by writing the prepare manifest's session IDs to a file and passing `--sessions-file PATH` (one ID per line), or use `--project` / `--harness` / `--all-time` if they isolate the same set.
- **Report Diff & Accountability**: `--compare-prev` auto-matches the most recent saved snapshot for this scope (or `--compare SNAPSHOT.json`) to compute KPI deltas, overlaid 6-axis **Trajectory Radar** movement, Pareto hypervolume delta (`ΔHV`), and deterministic recommendation accountability (`implemented_verified`, `implemented_ineffective`, `implemented_pending_data`, `not_done` with `carry_over_count`, `resolved_externally`). Diff any two snapshots directly via `$DEBRIEF diff --prev A.json --curr B.json`.
- **Git Change-Point Attribution**: automatically detects per-skill `SKILL.md` and `hooks/` last-edit commits, splitting each edited target into `pre` vs `post` sessions (`improved`, `awaiting_data`, `insufficient_baseline`, `unchanged`, `regressed`) so pre-fix history does not trigger stale `MODIFY` nags. Pass `--ignore-changepoints` for raw unsplit history or `--since-last-edit` to filter sessions to post-change runs.
- **Multi-Objective Pareto Fronts**: computed over effectiveness, overhead/load, and friction/load (plus per-`(skill, harness)` version fronts with `HEAD` regression alerts and hypervolume `HV` when `--evals` / `--eval-history` is supplied).
- **Optional Joins**: `--papercuts FILE` (offline JSON export of labeled issues), `--evals PATH` (A/B replay-eval summaries), `--trigger-evals PATH` (trigger precision/recall JSON), `--eval-history [PATH]` (version trend JSONL), `--routing-evals PATH` (repeatable JSON/JSONL of strong-model shadow-rerun comparisons to compute silent miss rates). Use `$DEBRIEF sample-routing --days 30 --tier fast,standard --limit 10` to sample clean cheap-tier sessions stratified across task shapes for shadow-rerun audits.

Read `$WORK/aggregate.json` — key top-level sections: `meta`, `by_harness`, `hooks`, `hook_health`, `failure_evidence`, `skill_inventory`, `charts`, `interjections`, `skill_table`, `skill_costs`, `repositories`, `skill_recommendations`, `changepoints`, `pareto`, `radar_profile`, `diff_from_prev`, `session_health`, `model_routing`, `coaching_playbook`, `review_escapes`, `papercuts`, `facet_summaries`. When `review_escapes` is present, highlight real escaped defect classes separately from CI-timing/sandbox noise, repeat-P1 loops, unanswered threads, and which skills/hooks to tighten.
- **Main vs. Subagent Skill Splits (`skill_table` `main_loads` / `subagent_loads`)**: Each row in `skill_table` partitions mined session loads into `main_loads` and `subagent_loads` (`main_loads + subagent_loads == mined_loads`) via shared session topology with zero double-counting. Check whether skills are loading in main sessions, child subagents, or both — especially when diagnosing subagent guard blocks or skills that only fire in delegated runs.
- **Model Routing Scorecard (`model_routing`)**: Inspect `by_shape_model` (8 deterministic task shapes crossed with harness/model/tier, including `tier_source`, concrete `check_failures`, `check_retry_loops`, `non_path_errors`, `top_failures`, and multi-signal joined `review_escapes`), `by_role_model` (main vs. subagent model roles), `escalations` (mid-session upward/downward model switches and preceding errors), `unchecked_side_effects` (unverified irreversible actions lacking passing checks or a stronger-tier gate), `overrouted_frontier_pct` (frontier-tier share on simple tasks), optional `shadow_audit` (silent miss rate from `--routing-evals`), and `recommendations` (`ADD_CHECK` P1 cost-of-mistake gates — demoted to P2 in the Agent Brief when a single heuristic-fast session has zero check failures or escapes in a `>=50`-session window — causal `ESCALATE`, observational `INVESTIGATE` proof packets, and `DOWNGRADE` P2 routing moves — strictly within each harness, never cross-harness).
- **Evidence-Backed Diagnosis Inputs (`failure_evidence`, `skill_inventory`, and `INVESTIGATE` `evidence_packet`)**: Before proposing any workflow, skill, hook, or model change, inspect:
  1. `aggregate["failure_evidence"]` (`top`, `by_shape_model`, `by_skill`) to see the actual redacted failing commands/tools, sanitized first-line error reasons, counts, and recovery counts (`recovered` out of `count`).
  2. `aggregate["skill_inventory"]` (`frontmatter_quality`, `description_words`, `has_trigger_cues`, `has_guard_hook`, `guard_hooks`, `hook_demand_blocks`) to verify whether a skill's `SKILL.md` frontmatter is already `strong` or actually `weak`/`missing`, and whether a guard hook already exists.
  3. Every `INVESTIGATE` and `ADD_CHECK` `evidence_packet` (`top_failures`, `escaped_pr_categories`, `check_runs`, `check_failures`, `check_retry_loops`, `non_path_error_rate_pct`, `review_escapes`, `tier_source`, `higher_tier_available`, `sample_sessions`) before blaming model capability.

`hook_health` lists each hook with a verdict, and `hook_health.summary` states the overall picture in plain sentences: lead the hook part of the report with it. Each hook carries `failing` and `last_failed` (failures only) and `ongoing` and `last_seen` (any problem: failure, timeout, or retry loop), each judged against the last two days of the window and dated from the hook events themselves. Use `failing`/`last_failed` to say which hooks are still broken and when the others stopped failing; a repaired hook that later loops is `ongoing` but not `failing`. Report hooks from this section, not from raw block counts: `broken` requires `failed >= 3` **and** `failure_rate_pct >= 5%` (falling back to the count rule only when total runs are unobservable; missing script, crash, rejected output) and `slow` (timed out 3+ times) are environment bugs to repair, and `first_seen`/`last_seen` say whether they are still happening; `flaky` covers rare or sub-threshold failures/timeouts (including `< 5%` failure rate when total runs are observable); `resolved_historical` marks historical pre-fix failures or timeouts followed by `>= 5` clean runs (`recent_ok_after_last_fail >= 5`), rendered with a `RESOLVED` badge and `resolved_note` and suppressed from active coaching cards and problem summaries; `friction` means agents looped on that guard 3+ times in a row, so re-brief the agents or narrow the hook; `guarding` means it only blocked actions and agents complied, which is a hook doing its job and belongs under what is working, never under friction. For every guard with a `why` block, explain to the user why it fired, in plain words, before recommending anything: hooks usually exist to cover a harness gap (a skill that did not load, context lost at compaction, a subagent started without what it needs), and `why` says which gap each block was evidence of. `why.causes` gives the shares (`subagent_without_skill`, `skill_not_triggered`, `context_lost` when the session compacted, `re_demanded` when a skill was re-demanded without compaction, `post_compaction`, `skill_demanded` when a session was extracted without skill-load tracking, plus session-phase causes such as `cold_start` / `mid_session` for guards that demand no skill), `why.demands` names the skills asked for, `why.reason` is the hook's own message with paths removed, and `why.trigger` is the tool it stopped, or for shell lines the command the hook's message appears to be about — unmatched shell lines yield an empty trigger (`""`) rather than silently blaming the first command on the line. The shell trigger is an inference, so present matcher-narrowing suggestions as leads to verify, not findings. `hook_health.compaction.failing_hooks` lists compaction hooks that are failing to run. Turn each cause into a concrete upstream change that would make the hook fire less: which skill goes in which role brief, which skill description needs to trigger earlier, what must be restored after compaction, or which matcher is broader than intended. The goal is fewer blocks because the cause is fixed, never a weaker guard. Do not recommend pre-loading skills to fix a `broken` hook, and do not total guard blocks into an error count. The `changepoints.hooks` verdict compares hook problems (failures, timeouts, retry loops) per session before and after the last `hooks/` edit; when its source is `mtime` it is only a file timestamp, so check `last_seen` before crediting an edit with a fix.

### Step 4: Synthesize Usage-Driven Recommendations & Render HTML

Write `$WORK/synthesis.json` grounded strictly in `aggregate.json`. When `aggregate.diff_from_prev` is present, **audit prior recommendations first**: highlight `implemented_verified` wins, flag `implemented_ineffective` edits, and escalate `not_done` items with high `carry_over_count` before proposing net-new work. Call out any `pareto.head_regressions` and strictly dominated skills from `pareto.portfolio_dominated`. When `model_routing` has findings, highlight P1 cost-of-mistake `ADD_CHECK` gates, causal within-harness `ESCALATE` / `DOWNGRADE` moves, and diagnosed `INVESTIGATE` findings, and note notable main-session vs. subagent skill load splits (`main_loads` / `subagent_loads`) where they explain workflow or guard behavior.

**Evidence-Backed Diagnosis Protocol (mandatory before writing recommendations):**
For every recurring failure cluster in `failure_evidence`, every missed/nudged skill in `skill_recommendations` / `skill_inventory`, and every `INVESTIGATE` `evidence_packet`, explicitly diagnose *why* it happened and classify the concrete root-cause verdict — always citing the sanitized command/tool, error reason, count, and recovery rate:
- **`CREATE_HOOK`**: The skill already has `strong` `SKILL.md` frontmatter (adequate words + trigger cues) and no enforcing guard hook, yet was repeatedly missed or nudged. Recommend adding a `PreToolUse` or `UserPromptSubmit` hook instead of rewriting already-strong frontmatter.
- **`EDIT_FRONTMATTER`**: `skill_inventory` confirms `SKILL.md` frontmatter is `weak` or `missing` (few words or no trigger cues). Recommend specific trigger keywords to add.
- **`FIX_WORKFLOW`**: Failing commands, check retry loops, or PR review escapes stem from missing verification steps, broken local tooling/environment, stale instructions, or a missing pre-action check/guard hook — not model capability. Recommend the exact check, hook, rule, or skill recovery step.
- **`MODEL_ESCALATE`**: Recommend moving a task shape up a model tier **only** when `higher_tier_available` is true (a stronger model actually exists in that harness) AND the failure evidence + check failures / mid-session escalations / shadow misses / low reviewed outcome rate implicate model reasoning rather than environment or workflow gaps. Never suggest upgrading to a model that does not exist in that harness.
- **`DISMISS`**: Normal TDD red-green cycles (low error rate with high recovery and passing checks) or benign transient races — explicitly note why no action is needed so noise is not turned into busywork.

Every recommendation must cite the pattern, count, sanitized command/error proof, or short session IDs that motivate it. Never rank people or harnesses, and never confuse correlation with causation.

Required `synthesis.json` keys: `at_a_glance` (`working`, `hindering`, `quick_wins`, `ambitious`), `project_areas`, `narrative_paragraphs`, `key_insight`, `wins_intro`, `big_wins`, `friction_intro`, `friction_categories` (each with `title`, `description`, `examples`, `remediation`), `agents_md_additions`, `features_to_try`, `usage_patterns`, `horizon_intro`, `horizon_workflows`.

Keep `synthesis.json` crisp, plain-English, and scannable for both humans and downstream optimization agents:
- **Plain language only (no internal schema jargon):** Most readers do not know debrief's internal pipeline names. In `synthesis.json` and your Step 5 chat reply, write **"reviewed sessions"** (never "facets" or "analyzed facets"), **"missing file reads"** (never `missing_path_probe`), **"comparison to the previous report"** (never `diff_from_prev`), **"outperformed by"** (never "strictly Pareto-dominated"), **"hook failures"** (never `hook_health.failed`), **"main vs. subagent loads"** (never `main_loads`/`subagent_loads`), and **"model routing"** / **"unchecked fast-tier side effects"** (never `by_shape_model` or `unchecked_side_effects`). Cite concrete numbers, hook/skill/model names, and short session IDs without dumping raw JSON field names.
- **`key_insight`**: 1–2 punchy sentences (shown at the top of `01 Summary`).
- **`at_a_glance` (`working`, `hindering`, `quick_wins`, `ambitious`)**: 1–2 crisp sentences **or** a list of 2–3 short bullet strings per card (`<= 240` chars per card when using prose). Never dump long multi-clause paragraphs into `at_a_glance`; put deeper evidence in `narrative_paragraphs` and `friction_categories`.
- **`narrative_paragraphs`**: 2–4 short paragraphs (2–3 sentences each), leading with any prior-snapshot accountability or scope-mismatch note before diving into themes.

Render the offline HTML report (and persist the scope-keyed content-free snapshot under `$DEBRIEF_DATA_DIR/debrief-reports/snapshots/`):

```bash
$DEBRIEF render \
  --aggregate "$WORK/aggregate.json" \
  --synthesis "$WORK/synthesis.json"
```

By default, `render` writes `$XDG_DATA_HOME/debrief/debrief-reports/report-YYYY-MM-DD-HHMMSS.html`, updates `report-latest.html`, embeds a machine-readable `<script type="application/json" id="debrief-agent-brief">` workflow-optimization payload plus a one-click copyable Markdown Agent Optimization Brief inside `01 Summary`, and prints a human-legible terminal summary with the exact report/snapshot paths, coverage, 6-axis Trajectory Radar scores, post-edit change-point verdicts, Pareto stats, hook health, key insight, and top recommended actions. Pass `--json` for compact machine JSON paths, or run `$DEBRIEF summary --aggregate "$WORK/aggregate.json" --synthesis "$WORK/synthesis.json" [--format text|markdown|json]` anytime to emit a terminal summary or an agent-ready Markdown/JSON optimization brief. Override output paths with `--out PATH`, `--snapshot-out PATH`, or `--no-snapshot`.

### Step 5: Chat Summary

Reply concisely with:
1. Clickable `file://` link to the generated HTML report (and `report-latest.html`).
2. Coverage line (window, harnesses, main sessions, reviewed sessions, any deferred by `--max-new`).
3. The **Key Insight** and **Top 3 Actionable Fixes** (leading with accountability results when `--compare-prev` was used).
4. What the data could not answer (`not_tracked` items and correlation caveats).
