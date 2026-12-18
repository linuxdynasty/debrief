---
name: debrief
description: "Use when asked for a skills debrief, /debrief, a usage-insights-style report, flow determinism audit, or workflow recommendations across Claude Code, Codex, OpenCode, Antigravity (agy), Muse, Cursor, and Pi. Runs debrief (Stage 1 meta + Stage 2 cached semantic facets + optional hook telemetry) and renders an offline interactive HTML report."
---

# Multi-Harness Agent Debrief

Generate an `/insights`-grade operational debrief and **Flow Determinism** audit across **Claude Code**, **Codex**, **OpenCode**, **Antigravity (`agy`)**, **Muse**, **Cursor**, and **Pi** sessions. Deterministic scripts extract session metadata, cache semantic facets locally under `$DEBRIEF_DATA_DIR/debrief-cache/` (default `$XDG_DATA_HOME/debrief/debrief-cache/`), merge optional hook telemetry (`skills-usage.jsonl`) and git/PR history, and render an offline interactive HTML report.

**Determinism Hierarchy (core operating rule):**
> **1. Check / Test / CI Gate > 2. Script / Make Target > 3. Hook Guard > 4. Lean Skill / `AGENTS.md` (<15 KB) > 5. Model Escalation**

Large prose skills (>15 KB) degrade after compaction and still fail probabilistically even with hooks. Always recommend pushing mechanical, repeatable work into deterministic code before adding prose or escalating models.

**Defaults & Privacy:** Runs across all 7 harnesses (`muse,agy,claude,codex,opencode,pi,cursor`) and all repos over the last 30 days. Scope with `--current`, `--session ID`, `--sessions-file PATH`, `--harness ...`, `--since YYYY-MM-DD`, `--days N`, `--all-time`, or `--project SUB`. Transcripts and facets stay local and content-free; cite short session IDs, never raw message text or secrets. See [`references/cli-options-and-joins.md`](references/cli-options-and-joins.md) for all flags, env overrides, and optional eval/PR joins.

## Workflow (5 Steps)

### Step 1: Resolve Debrief CLI & Prepare Batches

Resolve the CLI in order:
1. If `debrief` is on `PATH`, set `DEBRIEF="debrief"`.
2. Else follow symlinks from this `SKILL.md` (`readlink -f`), go up two levels (`skills/debrief/SKILL.md` -> package root), and set `DEBRIEF="bash $ROOT/scripts/debrief.sh"`.
3. Else if `~/.local/bin/debrief` or `~/.local/share/debrief/runtime/scripts/debrief.sh` exists, use it directly.
4. Else invoke `npx -y @linuxdynasty/debrief@latest` (always include `@latest`).

Run Stage 1 extraction + batch preparation, then best-effort GitHub sync (15-min TTL, fails open offline):

```bash
$DEBRIEF prepare --days 30 --max-new 100 --batch-size 10
$DEBRIEF sync-github --days 30 --best-effort
```

Pass the same scope flags (`--since`, `--all-time`, `--project`, `--harness`, `--current`, `--session`, `--sessions-file`, `--repo`) to both commands. `prepare` incrementally extracts Stage 1 metadata (including post-edit verification and content-free command chains), auto-imports Claude native facets, rolls up child subagents (unless `--no-children`), skips trivial sessions, and emits up to `--max-new` uncached digests into `batch-01.json...`.

### Step 2: Parallel Fast-Tier Facet Extraction (Stage 2)

If `manifest.facets_queued == 0`, skip to Step 3.

Otherwise dispatch **one fast-tier subagent per `batch-XX.json` in parallel** (`haiku` on Claude, `flash` on `agy`, `muse-ember` on Muse, or a fast model on Codex/OpenCode). Ask each to return strict JSON `{"facets": [...]}` with one object per digest:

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

Use canonical `friction_counts` keys (`buggy_code`, `wrong_approach`, `hook_or_env_retry`, `stale_status`, `tool_failure`, `misunderstood_request`, `missing_path_probe`, `excessive_changes`, `context_loss`, `user_rejected_action`).

**Hooks are not friction by default.** A guard hook that blocks once and the agent complies is the hook working — do not record it as friction. Count `hook_or_env_retry` only when a hook failed/timed out, `retry_loops > 0` (3+ consecutive hits), or missing local tool/env setup caused retries.

Write each subagent's validated batch atomically (or pipe via `cache-write -`):

```bash
$DEBRIEF cache-write /path/to/batch-01-facets.json
```

### Step 3: Aggregate Across Harnesses, Hooks & Git

```bash
$DEBRIEF aggregate --days 30 --compare-prev --out "$WORK/aggregate.json"
```

Read `$WORK/aggregate.json` — prioritizing `flow_determinism`, `diff_from_prev`, `hook_health`, `review_escapes`, `failure_evidence`, `skill_inventory`, `model_routing`, `changepoints`, and `pareto`. See [`references/diagnosis-and-hook-guide.md`](references/diagnosis-and-hook-guide.md) for full section semantics, `hook_health` verdict rules, and the complete diagnosis protocol.

### Step 4: Synthesize Determinism-First Recommendations, Render & Audit

Write `$WORK/synthesis.json` grounded strictly in `aggregate.json`:
1. **Audit prior recommendations first** when `diff_from_prev` is present (`implemented_verified`, `implemented_ineffective`, carried-over `not_done`).
2. **Lead with deterministic upgrades** from `flow_determinism` (`ADD_VERIFICATION`, `FALSE_GREEN`, `PROMOTE_TO_CHECK`, `SCRIPT_IT`, `SHRINK_TO_CODE`) before suggesting hook tricks, skill prose edits, `AGENTS.md` additions, or model escalations.
3. **Classify every recurring cluster** with sanitized command/error proof, counts, and recovery rates using the root-cause verdicts in [`references/diagnosis-and-hook-guide.md`](references/diagnosis-and-hook-guide.md) (`ADD_VERIFICATION`, `SCRIPT_IT`, `PROMOTE_TO_CHECK`, `SHRINK_TO_CODE`, `FALSE_GREEN`, `CREATE_HOOK`, `EDIT_FRONTMATTER`, `FIX_WORKFLOW`, `MODEL_ESCALATE`, `DISMISS`). Never rank people/harnesses or recommend cross-harness model upgrades.
4. **Plain English only (zero schema jargon):** Write "reviewed sessions" (never "facets"), "checks after last edit", "repeated command chains", "false-green chats", "missing file reads", "comparison to the previous report", "outperformed by", "hook failures", "main vs. subagent loads", and "model routing" / "unchecked fast-tier side effects".

Required `synthesis.json` keys: `at_a_glance` (`working`, `hindering`, `quick_wins`, `ambitious` — 1-2 crisp sentences or 2-3 short bullets, `<=240` chars if prose), `project_areas`, `narrative_paragraphs` (2-4 short paragraphs), `key_insight` (1-2 punchy sentences), `wins_intro`, `big_wins`, `friction_intro`, `friction_categories` (`title`, `description`, `examples`, `remediation`), `agents_md_additions`, `features_to_try`, `usage_patterns`, `horizon_intro`, `horizon_workflows`.

Render the offline HTML report and verify report-truth invariants:

```bash
$DEBRIEF render --aggregate "$WORK/aggregate.json" --synthesis "$WORK/synthesis.json"
$DEBRIEF audit --aggregate "$WORK/aggregate.json" --html "$REPORT_HTML"
```

### Step 5: Chat Summary

Reply concisely with:
1. Clickable `file://` link to the generated HTML report (and `report-latest.html`).
2. Coverage line (window, harnesses, main sessions, reviewed sessions, checks-after-last-edit rate, any deferred by `--max-new`).
3. The **Key Insight** and **Top 3 Actionable Fixes** (leading with accountability wins/gaps and deterministic code/script upgrades before prose/model tweaks).
4. What the data could not answer (`not_tracked` items and correlation caveats).
