# Debrief Diagnosis Protocol, Hook Health & `aggregate.json` Reference

Reference companion to `skills/debrief/SKILL.md`.

## Determinism Hierarchy (Enforce in Every Diagnosis)

Large prose skills (>15 KB) degrade after compaction and still fail probabilistically even when hooks force-load them. Always recommend the highest deterministic layer that permanently eliminates the failure:

1. **Check / Test / CI Gate** (`ADD_VERIFICATION`, `PROMOTE_TO_CHECK`, `FALSE_GREEN`, `ADD_CHECK`) — impossible to forget, 0 tokens.
2. **Wrapper Script / Make Target** (`SCRIPT_IT`, `SHRINK_TO_CODE`) — 1 command replaces multi-step improvisation.
3. **Hook Guard** (`CREATE_HOOK`, `guard_upstream_fix`) — enforces mechanically when repo code cannot catch it earlier.
4. **Lean Skill / `AGENTS.md` Prose (<15 KB)** (`EDIT_FRONTMATTER`, `MODIFY`) — only for genuine judgment calls.
5. **Model Escalation** (`MODEL_ESCALATE`) — last resort when reasoning (not missing checks/tooling) is the bottleneck.

## Evidence-Backed Root-Cause Verdicts

Before writing recommendations in Step 4, inspect `flow_determinism`, `failure_evidence` (`top`, `by_shape_model`, `by_skill`), `skill_inventory` (`frontmatter_quality`, `has_trigger_cues`, `has_guard_hook`), `review_escapes`, and every `INVESTIGATE` / `ADD_CHECK` `evidence_packet`. Classify every recurring issue with sanitized command/error proof, counts, and recovery rates:

- **`ADD_VERIFICATION`**: Code-editing sessions repeatedly ended without a passing build/test/lint check after the last edit (especially when correlated with PR escapes). Wire a single deterministic repo verify command (`make verify` / pre-push / CI gate).
- **`SCRIPT_IT`**: Agents repeatedly improvised the same multi-step shell sequence across `>=3` sessions in a repo. Wrap it in a `Makefile` target, `package.json` script, or `scripts/*.sh`.
- **`PROMOTE_TO_CHECK`**: Recurring mechanical failures, PR review escapes, or high-churn guard hooks keep firing despite prose instructions. Graduate the rule into a linter, schema check, unit test, or pre-push gate and delete the redundant prose.
- **`SHRINK_TO_CODE`**: Skill exceeds `15 KB` on disk or is repeatedly violated/re-demanded even after loading. Extract mechanical steps/checks into runnable scripts/tests, move reference tables to `references/`, and shrink `SKILL.md` under `15 KB`.
- **`FALSE_GREEN`**: Reviewed "achieved" sessions still shipped real non-timing-noise P0/P1 PR escapes. Split `unverified_false_greens` (add verification gate) from `weak_check_false_greens` (tighten test assertions/linters).
- **`CREATE_HOOK`**: Skill already has `strong` frontmatter and no enforcing guard hook, yet was repeatedly missed/nudged. Add a `PreToolUse` / `UserPromptSubmit` hook instead of rewriting strong frontmatter.
- **`EDIT_FRONTMATTER`**: `skill_inventory` confirms `SKILL.md` frontmatter is `weak` or `missing`. Add concrete trigger keywords.
- **`FIX_WORKFLOW`**: Failing commands, check retry loops, or PR escapes stem from broken local tooling/environment or missing workflow steps — not model capability.
- **`MODEL_ESCALATE`**: Recommend upgrading a task shape **only** when `higher_tier_available` is true within that harness AND spread-checked failure evidence implicates model reasoning (never single-session env outliers, never cross-harness).
- **`DISMISS`**: Benign TDD red-green cycles (low error rate, high recovery, passing checks) — state why no action is needed.

## Hook Health Semantics (`aggregate["hook_health"]`)

Lead the hook section with `hook_health.summary` (plain sentences). Report hooks from `hook_health`, never raw block counts:
- **`broken`**: `failed >= 3` **and** `failure_rate_pct >= 5%` (count fallback when total runs are unobservable). Environment bug to repair.
- **`slow`**: timed out `>= 3` times.
- **`flaky`**: rare or sub-threshold failures/timeouts (`< 5%` failure rate when total runs are observable).
- **`resolved_historical`**: historical pre-fix failures/timeouts followed by `>= 5` clean runs (`recent_ok_after_last_fail >= 5`), rendered `RESOLVED` and suppressed from active coaching.
- **`friction`**: agents looped on that guard `3+` times in a row — re-brief agents or promote the invariant to a deterministic check.
- **`guarding`**: blocked actions and agents complied — belongs under what is working, **never** friction.
- **Recency:** `failing`/`last_failed` (failures only) and `ongoing`/`last_seen` (any problem) are judged against the last 2 days of the window.
- **`why` root causes:** Explain why busy guards fired before recommending fixes: `subagent_without_skill`, `skill_not_triggered`, `context_lost` (session compacted), `re_demanded` (zero compactions), `post_compaction`, `skill_demanded`, `cold_start`, `mid_session`, plus `why.demands`, redacted `why.reason`, and `why.trigger` (`""` when shell trigger unmatched — present shell-trigger matcher tips as leads to verify, not findings). Check `hook_health.compaction.failing_hooks`. For `changepoints.hooks`, check `last_seen` when source is `mtime`.

## `aggregate.json` Sections & Plain-Language Glossary

Key sections: `meta`, `by_harness`, `hooks`, `hook_health`, `failure_evidence`, `skill_inventory`, `charts`, `interjections`, `skill_table` (`main_loads + subagent_loads == mined_loads`), `skill_costs`, `repositories`, `skill_recommendations`, `changepoints`, `pareto`, `flow_determinism`, `model_routing`, `radar_profile`, `diff_from_prev`, `session_health`, `coaching_playbook`, `review_escapes`, `papercuts`, `facet_summaries`.

In `synthesis.json` and chat summaries, use **plain English only** (never internal schema keys):
- **"reviewed sessions"** (never `facets` or `analyzed facets`)
- **"checks after last edit"** (never `last_edit_seq`, `last_edit_turn`, `last_passing_check_turn`, `code_edits_confirmed`)
- **"repeated command chains"** / **"flow determinism"** (never `flow_determinism`, `shell_chain_sigs`)
- **"false-green chats"** (never `false_green_sessions`)
- **"missing file reads"** (never `missing_path_probe`)
- **"comparison to the previous report"** (never `diff_from_prev`)
- **"outperformed by"** (never `strictly Pareto-dominated`)
- **"hook failures"** (never `hook_health.failed`)
- **"main vs. subagent loads"** (never `main_loads`/`subagent_loads`)
- **"model routing"** / **"unchecked fast-tier side effects"** (never `by_shape_model`, `unchecked_side_effects`, `sessions_with_check_failure`)
