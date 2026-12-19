# Changelog

All notable changes to `@linuxdynasty/debrief` are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.4.0] - 2026-12-19

### Added
- **Flow Determinism Engine & Routing Spread Guard (#70)**:
  - Measures post-edit verification rates (`Checks After Last Edit` with `edited_after_last_pass`, `no_checks_run`, and `ended_on_check_failure` breakdowns by harness and repo), repeated improvised shell chains (`SCRIPT_IT`), oversized (`>15 KB`) and P1-leaking prose skills (`SHRINK_TO_CODE`), and false-green session joins (`PROMOTE_TO_CHECK` / `ADD_VERIFICATION`).
  - Added routing spread guard and lean `SKILL.md` discipline checks.
- **Deterministic Pre-Push Verification Hook & `make verify` (#72)**:
  - Added `Makefile` (`make verify`, `make install-hooks`), `npm run verify`, and a clean-HEAD tree-SHA-stamped `.githooks/pre-push` hook with command-keyed stamp poison resistance, empty-HEAD guard, CI ShellCheck coverage, and `scripts/tests/test-debrief-prepush-hook.sh`.

### Fixed
- **Flow Determinism Calibration, Muse Discovery & Worktree Attribution (#71)**:
  - Calibrated live repeated-chain noise, fixed Muse sharded transcript discovery, tightened false-green PR joins, and normalized T3 worktree repository attribution.

## [0.3.0] - 2026-12-03

### Added
- **Unified Multi-Repo Auto-Discovery & Per-Repo Dashboard (`scripts/lib/debrief_repos.py`)**:
  - Automatically discovers active git repositories from the already scope-filtered session window (`--min-repo-sessions 2` with automatic fallback to `>= 1`, capped at `--max-repos 10`, or disabled via `--no-auto-repos`), collapsing worktrees via `git rev-parse --git-common-dir`, decoding Claude hyphen-encoded project paths against real directories, and keeping explicit `--repo` / `--gh-repo` as a strict restriction.
  - Added scope-flag parity (`--since`, `--all-time`, `--harness`, `--project`, `--current`, `--session`, `--sessions-file`, `--no-children`) plus `--force` and window-aware 15-minute freshness TTL to `sync-github`, with per-repo `try/except` isolation under `--best-effort` and explicit sync coverage reporting.
  - Unified **03 Work (`Activity by Repository`)** across sessions, tool errors, commits & churn, PRs reviewed, PRs with bugs caught, and top skills, and added **Breakdown by Repository** plus theme-native offline **Repo Filter Pills** and repo-qualified PR badges on **05 Skills (`Post-Push PR Review Catches & Escape Rate`)**.
- **Two-Tab Offline Dashboard: "Since Last Run" Delta Strip & "History & Progress" (`scripts/lib/debrief_history.py`, `scripts/lib/debrief_render_history.py`)**:
  - Added a net-window **Since Last Run** delta strip inside `Current Report` showing honest window deltas (`Chats in window`, `Serious PR bugs in window`, `+N net` / `-N net`) alongside earliest measured `Start -> Now` baselines across snapshot history.
  - Added a plain-English **History & Progress** tab with dynamic masthead & `.site-nav` swapping, weekly trend charts, and per-PR event-week deduplicated serious P0/P1 stacked bars excluding CI-timing noise, backed by extended `debrief audit` invariants (`history_kpi_journey_missing` and delta-strip guards).
- **Deterministic `07 Next` (`On the Horizon`) Fallback**:
  - Populates up to 4 evidence-grounded action cards in **07 Next** from PR review escapes, active/ongoing hook health issues, actionable model-routing recommendations (`ADD_CHECK`, `ESCALATE`, `DOWNGRADE`), and skill removal recommendations whenever `--synthesis` omits horizon content, while preserving verbatim precedence for non-empty explicit synthesis.

### Changed
- **Warm-Path Performance, SQLite `HEAD`-Keyed Git Cache & No-Op Snapshot Deduplication**:
  - Replaced unbounded `os.walk` with fixed-depth `os.scandir` discovery for Antigravity (`agy`) and Muse transcripts, added single-query bulk SQLite pre-checking and lazy digest loading, and introduced a thread-safe `HEAD`-keyed `git_cache` in `meta_index.db`.
  - Added SHA-256 `run_fingerprint` tracking and no-op `snap-*.json` deduplication (with `--force-snapshot` and `--snapshot-out` overrides), delivering ~4x+ warm-path total speedup on 2,000-session workloads with byte-identical HTML output.
- **Accurate `not_tracked` Privacy Boundary**:
  - Replaced the stale `"Per-hook firing counts"` caveat with the real privacy boundary: telemetry logs and snapshots stay content-free by design, while local HTML outlier drill-downs show bounded, redacted prompt snippets, goal summaries, and sanitized failure samples.
- **Count-Sorted Repo Attribution & Worktree-Safe Concurrency**:
  - Ranked top-2 `(+N more)` repo attribution by finding count on **05 Skills** and Agent Brief PR recommendations, parallelized git stat collection across deduplicated git common dirs with bounded timeouts, isolated repo-level `hooks/` and `skills/` changepoints per repository, and exposed cross-repo skill name collisions explicitly.

### Fixed
- Fixed Claude-encoded and `.claude/worktrees/*` project path matching in PR review joins (`_session_matches_repo`) and enforced fail-closed deleted-checkout GitHub cache fallback (matching only unambiguous 1-to-1 basenames).
- Fixed UTC-safe ISO week bucketing (`_iso_week_from_ts`) and per-snapshot pre-window week pruning (`_snapshot_min_iso_week`) in **History & Progress** stacked bars, and fixed earliest measured `Start -> Now` KPI baselines across pre-v3 snapshots.

## [0.2.3] - 2026-12-03

### Added
- **Deterministic Report Truth Auditor (`debrief audit`)**:
  - Added a standalone `debrief audit` CLI command (plus an adversarial end-to-end test suite and CI home-directory leak gate) that checks 13 invariant groups across both `aggregate.json` and the rendered HTML report — catching broken anchor links, unredacted paths or raw error objects, empty headings, signed zeros, duplicate actions, and metric-conservation mismatches automatically on every run.
- **Clickable Runaway Thread Drill-Downs**:
  - Turned **Session**, **Prompts**, **Skills**, and **Errors** counts in the **Runaway & High-Friction Threads (Top Outliers)** table into clickable links that open and scroll to a per-thread breakdown drawer below the table showing the thread's goal summary, follow-up steering breakdown, sanitized prompt snippets, loaded skills with disk sizes, and humanized failing commands.
- **Skill Scope & Location Labels**:
  - Classified every discovered skill as **Project**, **Global**, or **System** and displayed its scope and `~/`-redacted `SKILL.md` path directly in **Recommended Skill Actions** and **Diff & Recommendation Accountability**.

### Changed
- **Real Size-Based Skill Context Footprint**:
  - Replaced blind skill-count bloat bars with **Skill Context Footprint (Size & Impact)** measured from actual `SKILL.md` disk byte sizes (so six tiny 1 KB skills are never confused with two 30 KB skills), showing median tokens and errors per size bucket, routing partially-sized sessions honestly to `Size partial/unknown`, and listing the **Heaviest Loaded Skills (on disk)**.
- **Higher-Signal Agent Optimization Brief & Plain-English Recommendations**:
  - Tagged repo-scoped actions with `[repo: <name>]` (normalizing worktree and temp paths), suppressed unactionable `"general"` catch-all guard spam while keeping `"general"` visible in breakdowns, and calibrated isolated heuristic fast-tier `ADD_CHECK` items to `P2` in large windows.
  - Diagnosed protected-branch hook regex false positives on read-only git subcommands (`git merge-base`, `git merge-tree`, `git status`, etc.) while keeping dominant mutating-trigger hints intact.
  - Gated `CREATE <repo> workflow skill` recommendations to real main-session error/redirect signal, surfaced concrete `escaped_pr_categories` on routing `INVESTIGATE` actions (dropping 100%-recovered tool-retry noise), removed hardcoded repo-specific script names from coaching, and rewrote PR-review recommendations in plain English with repo, PR numbers, severity counts, and touched files.
- **Immediate Post-Edit Diff Verification & Domain-Accurate Metrics**:
  - Evaluated edited skills immediately against recent post-edit sessions rather than waiting 24 hours or letting 30-day rolling averages drown out new runs, and marked dropped prior recommendations **`No longer flagged`** and unchanged `<24h` items **`No change yet`**.
  - Tracked each recommendation against its real underlying metric — PR review catch rate per reviewed PR (`<category> catches/PR`, with a 5-PR sample floor), unanswered PR thread percentage, and disk presence (`on disk -> removed`) for `REMOVE` actions — and wired default global skill directories so deleting a global skill verifies immediately.

### Fixed
- Excluded harness-managed `.system` and `builtin` skills (such as `~/.codex/skills/.system/create-statusline`) from `[REMOVE]` recommendations.
- Humanized truncated raw error dicts (missing closing quotes) and stripped `<system-reminder>` tags from outlier prompt snippets, sanitized pre-cached dict errors on rollup, and styled rounded-zero KPI diff pills neutrally instead of red.

## [0.2.2] - 2026-12-02

### Fixed
- **Smarter, Noise-Free Model & Skill Recommendations**:
  - Stopped flagging high-volume models for escalation over rare check failures — escalations now require a statistically meaningful failure rate, not just a raw failure count.
  - Prevented a single noisy session or normal self-recovered file-edit retries from falsely recommending edits to an otherwise healthy skill, and matched each recommendation's advice to the actual failure type.
  - Scoped unverified side-effect evidence strictly to the specific flagged sessions and cleaned up raw structured error objects into plain text while keeping secrets and home paths redacted.
- **More Honest Hook Health & Post-Edit Impact**:
  - Stopped surfacing historical, already-resolved hook failures as active blockers in the Summary, Coaching Playbook, and Agent Optimization Brief, and classified clean hooks that never blocked anything as healthy rather than guarding.
  - Removed duplicate recommendations when a guard hook or PR review check already appeared elsewhere in the priority list.
  - Matched pre- and post-edit hook impact strictly across shared harnesses so switching harnesses after a hook edit never creates a false "improved" verdict.
- **Accurate Attribution, Labels & Report Hygiene**:
  - Counted user follow-ups, goal-redirects, and debugging step-ins only on user-facing main sessions so automated subagent prompts never inflate human-intervention counts or repository breakdowns.
  - Aligned report labels and units with what is actually measured: distinguished the Trajectory Radar's weighted outcome score from the Summary's goal-achievement rate, labeled occurrence charts as `Occurrences`, labeled skill token totals as `Skill-Attributed Tokens`, labeled the response-time summary as `overall median`, removed leftover `"facets"` wording, and stopped guessing `"fast-tier"` labels unless explicitly configured.
  - Surfaced `P0` post-push PR review catches explicitly (with top priority in the Agent Optimization Brief) and hid empty narrative headings and dead section links when running without an LLM synthesis file.
- **Fair Rapid-Rerun Diffs & Clean Test Isolation**:
  - Added a 24-hour grace window when comparing back-to-back reports so unchanged prior recommendations are marked "too recent" instead of prematurely flagged as "not done" with inflated carry-over counts (with clean clock-skew handling).
  - Isolated test runs from your real home and XDG data directories so running the test suite never writes synthetic snapshots or telemetry into `~/.local/share/debrief`.

## [0.2.1] - 2026-12-02

### Added
- **Failure Evidence Capture & SKILL.md Frontmatter/Hook Inventory (`scripts/lib/debrief_evidence.py`, `META_SCHEMA_VERSION` 12 → 13)**:
  - Captures redacted per-session failure signatures (`tool`, `category`, normalized `command`, sanitized `reason`, `count`, `recovered`, `models`) across all 7 extractors (excluding `Hook Blocked` and `User Rejected` noise and redacting secrets, tokens, URL credentials, headers, and home paths) and rolls them up into `aggregate.failure_evidence` (`top`, `by_shape_model`, `by_skill`).
  - Parses `SKILL.md` YAML frontmatter across discovered skill directories to score `frontmatter_quality` (`strong` / `weak` / `missing`, word count, trigger cues) and cross-references `hook_health` guard demands (`has_guard_hook`, `guard_hooks`, `hook_demand_blocks`) into `aggregate.skill_inventory`.
- **Honest Diagnosis Routing & Frontmatter-Aware Recommendations (`scripts/lib/debrief_routing_recs.py`, `debrief_routing.py`, `debrief_routing_scorecard.py`, `debrief_insights.py`, `debrief_render_routing.py`)**:
  - Added `classify_model_tier_with_source()` (`override` | `heuristic` | `unknown`) and recorded `tier_source` + top non-`File Not Found` `top_failures` on `by_shape_model` rows.
  - Replaced regex-guessed `ADD_CHECK` blame with a neutral cost-of-mistake gate: heuristic-fast sessions with passing verification checks (`check_runs > 0, check_failures == 0, escaped_prs == 0`) count as verified-by-checks, while 0-check/failing/escaped or explicitly overridden `fast` sessions emit `ADD_CHECK` with an `evidence_packet` (suggesting a stronger-tier model only when `tier_source == "override"` and an observed higher-tier model exists in that harness).
  - Hard-split causal `ESCALATE` (requires an observed higher-tier model in the same harness AND causal proof: mid-session escalations, shadow-rerun silent misses, Wilson-gated low reviewed outcomes, or concrete check failures/retry loops; removed raw `np_per_sess >= 2.0`) from observational `INVESTIGATE` proof packets (PR review escapes, `>= 15%` non-path error rate, or struggles when no higher-tier model exists in that harness).
  - Made skill recommendations frontmatter-aware: skills with `strong` frontmatter and no guard hook emit `CREATE HOOK` (`create_hook`) instead of suggesting frontmatter rewrites; skills with an existing guard hook suggest tuning the hook or subagent briefs; `MODIFY` recommendations attach top non-`File Not Found` `evidence_failures`.
  - Rendered `INVESTIGATE` / `CREATE HOOK` badges and compact HTML-escaped `.rec-proof` strips across HTML, light/dark CSS, Agent Optimization Brief, terminal summary, and plain-English `01 Summary` fallbacks, and updated `skills/debrief/SKILL.md` with the Stage 3/4 Evidence-Backed Diagnosis Protocol.
- **Model Routing Audit (`scripts/lib/debrief_routing_audit.py`)**:
  - **Multi-signal Git/PR reference extraction**: Scans executed shell commands across all 7 extractors (`git checkout -b`, `git switch -c`, `git worktree add -b`, `git push`, `gh pr create --head`, `gh pr merge|edit|checks|view|review|comment|ready <N>`, and GitHub PR URLs) to populate `branches`, `pr_refs`, and `commits`, upgrading `debrief_reviews.py` PR-to-session joins without double-counting or cross-repo leakage.
  - **Concrete verification check-failure & retry-loop tracking**: Classifies `test`, `lint`, `typecheck`, `build`, and `schema` commands across all 7 extractors, tracks per-tool-use pass/fail outcomes (`check_runs`, `check_failures`, `check_failures_total`, `check_retry_loops`, `check_escalations`), and separates `non_path_errors` from `File Not Found` path probes so `ESCALATE`/`DOWNGRADE` recommendations fire on real failures rather than path-probe noise.
  - **Shadow-rerun sampling & silent-miss auditing (`debrief sample-routing` + `debrief aggregate --routing-evals`)**: Deterministically samples clean cheap-tier sessions stratified across `(task_shape, harness, model)` and ingests JSON/JSONL strong-model comparison results to compute `shadow_audit` silent miss rates, gate `ESCALATE`/`DOWNGRADE`, and render in HTML, terminal summary, and Agent Optimization Brief.
- **SQLite Meta Index (`scripts/lib/debrief_meta_index.py`)**: Stdlib `sqlite3` `meta_index.db` providing O(window) indexed session metadata lookups, mtime/size-aware cache sync, and single canonical meta file storage.
- **Deterministic `01 Summary` Fallbacks & Optional `--synthesis` on `render` (`scripts/lib/debrief_briefing.py`, `debrief_summary.py`, `debrief_render.py`, `debrief_agent_brief.py`)**: Automatically derives plain-English `key_insight` and `at_a_glance` cards (`working`, `hindering`, `quick_wins`, `ambitious`) from `aggregate.json` whenever `synthesis.json` is omitted or leaves individual cards empty while preserving any non-empty synthesis fields verbatim, makes `--synthesis` optional in `debrief render` (failing closed on missing/malformed/non-object explicit files), and fixes list-valued `at_a_glance.working` formatting in terminal summaries.
- **Externalized HTML Report Assets & Shared Formatters (`scripts/assets/report.{css,js}`, `scripts/lib/debrief_format.py`)**: Extracted standalone CSS and vanilla JS assets out of `scripts/lib/debrief_html_assets.py` (with CI `node --check scripts/assets/report.js` validation) and centralized HTML escaping (`html_escape`), compact token/percentage formatting (`fmt_tokens`, `fmt_pct`), and cache hit rate extraction (`extract_cache_pct`) across all report modules. Standardized billion-scale token display to 1 decimal place (e.g., `72.2B`) across coaching, insights, and HTML views, and made `extract_cache_pct` fallback v11/disjoint-aware (`tokens_in_total`, clamped to `[0, 1]` / `[0, 100]`).

### Changed
- **Canonical Disjoint Token & Turn Accounting (`META_SCHEMA_VERSION` 9 → 12)**:
  - Unified disjoint `tokens_input_fresh`, `tokens_cache_read`, `tokens_cache_write`, `tokens_in_total`, and `tokens_out` fields across all 7 extractors with uniform turn-based `session_models` and total harness token columns in `Per-Harness Activity`.
  - Hardened per-harness token accounting: Claude streaming-chunk deduplication, Pi inclusive cache math, Cursor OpenAI/Anthropic usage schema detection, Codex mirror deduplication across interleaved `response_item` records, and Muse session-consistent usage.
- **Honest Pareto & Skill-Action Gating**:
  - Split controlled-eval Pareto frontier analysis (with noise bands) from observational live usage scatter so confounded live metrics never manufacture false dominance claims.
  - Eliminated Top-25 `REMOVE` truncation false positives and gated `REMOVE` suggestions to `>= 14`-day, unfiltered windows.
- **Classifiers, Routing Rigor & Statistical Floors**:
  - Expanded deterministic routing classification to 8 task shapes (adding `single_file_impl`), separated orthogonal `has_side_effects` from task shape, switched tier matching to frontier-first precedence, hardened negation-aware `_REDIRECT_RE` and full-prompt classification, split post-load redirects, added Wilson 95% CI + `facets_count >= 5` statistical floors on routing recommendations, and made causal ancestor/team tree verification fail closed on missing timestamps.
- **PR Escape Deduplication & Causal Blame**:
  - Deduplicated multi-session PR escapes, excluded post-review fixer sessions from defect attribution, reported explicit `n/a` PR join coverage for unjoinable harnesses, and hardened negation-aware `WORD_SEV_RE` plus configurable `DEBRIEF_TIMING_NOISE_PHRASES`.
- **Metrics Rigor (Radar, Changepoints, Diff Accountability & Skill Costs)**:
  - Separated live operational Radar axes from eval benchmarks, replaced area-order-dependent averages with order-invariant shared-axis means, and omitted `None` SVG vertices instead of plotting fake zeros.
  - Upgraded Git Changepoints to whole-directory commit scans with Fisher's exact test + Welch's t-test and `>= 5` pre/post sample floors (`insufficient_baseline`).
  - Upgraded Diff Accountability to rate-based comparisons with per-metric minimum margins and sample-size floors.
  - Separated `pre_load` from `unattributed` skill token costs and weighted context tax by cache reuse and compaction events.
- **Hook Telemetry Reliability & Rate/Recency Verdicts**:
  - Added lock-safe 5 MiB rotation for `skills-usage.jsonl` with `.jsonl.1` lookback reads, 64-char `(harness, sid)` keying, chronological `forced` causality, capped `telemetry-errors.log`, bash fast-path telemetry emission, and Pi `tool_result` + synchronous flush handling.
  - Upgraded Hook Health verdicts to rate-gated `broken` (`failed >= 3` and `>= 5%` failure rate, with count fallback when runs are unobservable), `flaky` (`1–2` failures/timeouts, or `3+` failures below `5%`), `resolved_historical` (historical pre-fix failures followed by `5+` clean runs), and `re_demanded` guard root-cause classification, with matching HTML legend copy.
- **Cache Freshness & Extractor Format Hardening**:
  - Added Cursor and Muse format parsing fixes, config-hash cache invalidation, `claude-native-facets` mtime expiry, and canonical single-file meta storage.

### Fixed
- **Atomic Installer & Clean Uninstall (`lib/installer.mjs`)**: Made `stageRuntime` atomic via staging-directory swap with rollback, narrowed hook ownership matching to anchored boundaries, POSIX single-quoted generated shell hooks, guarded existing `~/.local/bin/debrief` entries during `linkLocalBin`, and ensured `--uninstall` performs complete runtime and hook cleanup.

---

## [0.2.0] - 2026-12-01

### Added
- **Shared Session Topology (`scripts/lib/debrief_topology.py`)**: Single-source symmetric parent↔child and team linkage (`build_session_tree`, `rollup_skills_for_root`, `skill_load_split`) that never double-counts child tokens or skills onto parents, partitioning `skill_table` rows into `main_loads` and `subagent_loads` (`main_loads + subagent_loads == mined_loads`), rolling up `subagent_skills` into Stage 2 digests, and auto-including descendants for `--current` / `--session` scopes.
- **Model Routing Scorecard (`task_shape x model`)**: Deterministic Stage 1 classification across 7 task shapes (`irreversible_side_effect`, `debugging`, `multi_file_impl`, `small_edit_or_format`, `planning_or_review`, `lookup_read_only`, `conversation_only`), per-model token/turn/transition tracking (`ModelTurnTracker`), executing-turn/tier-bound irreversible side-effect verification, `DEBRIEF_MODEL_TIERS_FILE` tier override support, within-harness `ADD_CHECK` (P1) / `ESCALATE` (P2) / `DOWNGRADE` (P2) recommendations, interactive HTML scorecard inside `02 Health`, Agent Optimization Brief / CLI summary integration, and snapshot KPIs.
- **Cursor Transcript Mining & Telemetry Hooks**: New `debrief_extract_cursor.py` mining `~/.cursor/projects/**/agent-transcripts/*.jsonl` (`CURSOR_PROJECTS_DIR`, guarded by `_looks_like_cursor()`), plus `~/.cursor/hooks.json` v1 `postToolUse` telemetry hook (`hooks/cursor/skill-loaded.sh`).
- **Claude Agent Teams & Antigravity Workflows/Swarms**: Detects Claude `TeamCreate`, `teamName`/`team_name`, and safe path-traversal-guarded `~/.claude/teams/<team>/config.json` lead resolution for Pass 2 team linkage; counts Antigravity `swarm` (`action == "add"`, single or multi-task lists) and `run_workflow` invocations into subagent stats.
- **Automatic Skill-Directory Discovery**: `load_skill_sizes()` auto-discovers existing global harness skill directories plus repo-local `.claude/skills`, `.agents/skills`, `.cursor/skills`, and `skills/` for `--repo` paths, while explicit `--skills-dir` or `DEBRIEF_SKILLS_DIRS` strictly overrides auto-discovery.
- **Official Harness Support Matrix & Release Docs**: Added [`docs/harness-support-matrix.md`](docs/harness-support-matrix.md) documenting Single-Session, Subagent, and Workflow/Team/Swarm tiers across all 7 harnesses, known upstream limitations, and binding arbiter `DEFER:` rulings; added this `CHANGELOG.md`.

### Changed
- **Upgraded `debrief doctor`**: Reports per-harness hook state (`hooks=installed|missing|external`), prints a `/hooks` trust reminder when Codex is detected or installed, and warns when Codex `.jsonl.zst` archives exist without `zstd` in `PATH`.
- **Phase 1 Harness Parity**:
  - Claude Code `PostToolUse` hook matcher expanded to `Skill|Read`; transcript extraction recognizes read-only `Read` of `SKILL.md`, `Base directory for this skill:` injections, and non-builtin `<command-name>` invocations.
  - Codex `PostToolUse` hook (`hooks/codex/skill-loaded.sh`) and extractor support read-only `SKILL.md` file reads and read-only shell commands (`cat`, `head`, `tail`, `sed` without `-i`, etc.).
  - Pi telemetry extension (`hooks/pi/debrief-telemetry.ts`) switched model-failure reporting from `tool_execution_end` to `turn_end` model errors only (excluding normal tool errors), and `debrief_extract_pi.py` detects extension-defined subagent tools (`subagent`, `task`, `spawn_agent`).
- **Demo Fixture & Offline Report Polish**: Updated `scripts/lib/debrief_demo_fixture.py` and regenerated `scripts/fixtures/` and `examples/demo-sample-report.html` to showcase `main_loads`/`subagent_loads` splits and the Model Routing Scorecard inside `02 Health`.
- **Skill & Reference Docs**: Updated `skills/debrief/SKILL.md` (Steps 3–4) to summarize Model Routing Scorecard findings and main/subagent skill splits; updated `README.md` for all 7 mining harnesses and new environment variables (`DEBRIEF_MODEL_TIERS_FILE`, `CURSOR_PROJECTS_DIR`); fixed stale `tool_execution_end` telemetry reference in `docs/pi-session-root-reference.md`.

### Fixed
- Refined Model Routing Scorecard precision (`scripts/lib/debrief_side_effects.py`, `debrief_routing.py`, `debrief_routing_scorecard.py`, `META_SCHEMA_VERSION` 8 → 9): mapped Muse model tiers (`muse-ember` → `fast`, `muse-spark` → `standard`, `muse-wonder` → `frontier`), filtered `<synthetic>` placeholders, excluded local `/tmp`/`$TMPDIR` `rm -rf` cleanups, localhost/local-Docker DB DDL, and local K8s/Docker registry targets from remote side-effect alerts, and added exact per-action counts + auditable 16-char `sample_sessions` to `ADD_CHECK` recommendations.
- Fixed Claude nested workflow subagent parent detection (`<parent>/subagents/workflows/<wf>/agent-*.jsonl` plus `isSidechain`/`sessionId` fallback) and project attribution in `debrief_extract_claude.py`.
- Fixed `hooks/agy/skill-loaded.sh` to parse Antigravity's nested `toolCall.args` envelope (with JSON-quoted string paths) and reject failed reads (`error`) or non-read tools.
- Added `read_file` parity to `hooks/muse/hooks.json` and opt-in `--merge-muse-hooks` to `debrief install` so debrief-tagged Muse telemetry entries can be merged into and cleanly stripped from an existing foreign `managed_hooks_path` file without modifying unrelated hooks.
- Bound irreversible side-effect verification in `debrief_routing.py` and `debrief_routing_scorecard.py` to the executing turn and model tier so later unrelated turns cannot mask an unchecked fast-tier side effect.
- Prevented `debrief_topology.py` from mutating child `skill_loads` onto parent metas, keeping post-load token attribution exact across nested subagent trees.

### Harness Support & Known Limitations
- **Full 7-harness mining & optional hooks**: `Claude Code`, `Codex`, `OpenCode`, `Antigravity (agy)`, `Muse`, `Cursor`, and `Pi` now all support transcript mining, `/debrief` skill installation, and optional `--with-hooks` telemetry. See [`docs/harness-support-matrix.md`](docs/harness-support-matrix.md) for the full 3-tier matrix.
- **Known upstream limitations**:
  - Claude Code `.claude/agents/*.md` frontmatter `skills:` preloads leave no transcript evidence and are not statically inferred from disk.
  - Antigravity (`agy`), Codex, and Cursor do not expose a `StopFailure` hook (`model-failure` telemetry is not emitted).
  - Antigravity (`agy`) protobuf transcripts do not report `cache_write` tokens (`tokens_cache_write` is `0`).
  - Cursor legacy `state.vscdb` SQLite KV blobs and `.cursor/rules/*.mdc` workspace rules are explicitly excluded.
  - Codex requires running `/hooks` interactively inside Codex CLI to trust `~/.codex/hooks.json`, and requires `zstd` on `PATH` to read `.jsonl.zst` archives.
  - Muse supports a single `managed_hooks_path` pointer; pre-existing foreign `managed_hooks_path` settings are left untouched by default (`hooks=external`), or pass `--merge-muse-hooks` to safely merge debrief-tagged entries without modifying unrelated hooks.
  - Pi requires `/reload` after installing or updating `~/.pi/agent/extensions/debrief-telemetry.ts`, and subagent detection depends on extension tools (`subagent`/`task`/`spawn_agent`).

---

## [0.1.12] - 2026-12-01

### Fixed
- Prune stale `NPM_CONFIG_CACHE/_npx` cache slots automatically during `debrief install` and report older cached slots in `debrief doctor`.

## [0.1.11] - 2026-12-01

### Fixed
- Pin `@latest` in `npx` install/invocation guidance and detect stale `_npx` cache executions against the staged runtime.
- Fail closed on unparseable semver comparisons during `npx` upgrades while allowing `--dry-run` previews.

## [0.1.10] - 2026-12-01

### Changed
- Rewrote Pareto Front and `HEAD` regression explanations in plain English across the HTML report and README, aligning friction axis and recorded-metrics wording.
- Overhauled `README.md` with benefit-first framing, origin story, and feature screenshots.

## [0.1.9] - 2026-11-29

### Added
- 14-theme terminal/IDE theme picker (Light & Dark themes) in the offline HTML report.
- Copyable Markdown Agent Optimization Brief (`Copy brief`) and embedded machine-readable `#debrief-agent-brief` JSON payload.

### Fixed
- Humanized report layout, spacing, and styling across desktop and mobile views.
- Normalized subagent and git-worktree repository names in repository tables.

## [0.1.8] - 2026-11-29

### Added
- Editorial briefing HTML report redesign with 7 collapsible disclosure groups (`01 Summary` through `07 Next`).
- Automatic GitHub PR review escape and `papercut`-issue sync (`debrief sync-github`) joining escaped PR defect classes back to local sessions and loaded skills.
- Hook Health verdicts (`broken`, `slow`, `friction`, `guarding`) separating failing/looping hooks from healthy guards, failure recency tracking (`failing`/`last_failed`), and guard root-cause analysis (`why`).
- Confirmed skill load tracking, shell command-family triggers, and compaction detection across Antigravity (`agy`), Codex, OpenCode, and Pi.

### Fixed
- Anchored Antigravity compaction detection, stopped crediting typed slash commands as confirmed loads, confirmed Claude skill loads against matching tool results, and diffed `hook_timed_out` KPIs cleanly.

## [0.1.6] - 2026-11-27

### Changed
- Added `scripts/check-release-changes.mjs` release guard (with `test-release-guard.sh`) so docs/image/version-only commits skip unnecessary npm releases, and switched CI release publishing to npm stage publish with `NPM_TOKEN`.

## [0.1.5] - 2026-11-27

### Added
- Pi coding agent support: session root resolution, transcript mining (`debrief_extract_pi.py`), global telemetry extension (`hooks/pi/debrief-telemetry.ts`), installer/uninstaller wiring, hermetic test suite (`test-debrief-pi.sh`), and Pi reference docs.

### Fixed
- Stopped shipping compiled Python bytecode (`__pycache__` / `*.pyc`) in published npm tarballs.

## [0.1.4] - 2026-11-27

### Added
- 10-section report screenshot gallery under `examples/`.

### Fixed
- Decoupled the staged runtime path (`DEBRIEF_RUNTIME_DIR`) from `DEBRIEF_DATA_DIR`.
- Improved npm OIDC release diagnostics and dry-run checks.

## [0.1.3] - 2026-11-27

### Added
- Human-legible CLI summary formatter (`debrief summary`) and sanitized example report.

### Fixed
- Made the Pareto portfolio scatter plot full-width with collision-free labels and compact table formatting.
- Read Trajectory Radar deltas from `radar_diff.axes` in `debrief summary`.
- Prefixed tarball path with `./` in release workflow so `npm publish` treats it as a local file.

## [0.1.2] - 2026-11-27

### Changed
- Version bump validating npm Trusted Publishing in the release workflow.

## [0.1.1] - 2026-11-27

### Fixed
- Normalized `package.json` `bin` path via `npm pkg fix` and derived release tags from `package.json` in `README.md`.

## [0.1.0] - 2026-11-27

### Added
- Initial release of `@linuxdynasty/debrief`: multi-harness Stage 1/2/3/4 debrief pipeline, universal installer (`npx`, `install.sh`, Claude Code plugin), CI tarball smoke tests, and automated GitHub Release / npm publish workflow.

---

## Release Entry Template

Copy this block under a new `## [X.Y.Z] - YYYY-MM-DD` heading when cutting a release so every version consistently records capability changes and per-harness caveats:

```markdown
## [X.Y.Z] - YYYY-MM-DD

### Added
- ...

### Changed
- ...

### Fixed
- ...

### Harness Support & Known Limitations
- **Matrix updates (`docs/harness-support-matrix.md`):** <list any status changes across Claude Code, Codex, OpenCode, Antigravity (agy), Muse, Cursor, Pi, or "No status changes.">
- **New or resolved upstream limitations:** <document any newly added, changed, or resolved upstream limitations and operational caveats.>
```

[Unreleased]: https://github.com/linuxdynasty/debrief/compare/v0.2.2...HEAD
[0.2.2]: https://github.com/linuxdynasty/debrief/compare/v0.2.1...v0.2.2
[0.2.1]: https://github.com/linuxdynasty/debrief/compare/v0.2.0...v0.2.1
[0.2.0]: https://github.com/linuxdynasty/debrief/compare/v0.1.12...v0.2.0
[0.1.12]: https://github.com/linuxdynasty/debrief/compare/v0.1.11...v0.1.12
[0.1.11]: https://github.com/linuxdynasty/debrief/compare/v0.1.10...v0.1.11
[0.1.10]: https://github.com/linuxdynasty/debrief/compare/v0.1.9...v0.1.10
[0.1.9]: https://github.com/linuxdynasty/debrief/compare/v0.1.8...v0.1.9
[0.1.8]: https://github.com/linuxdynasty/debrief/compare/v0.1.6...v0.1.8
[0.1.6]: https://github.com/linuxdynasty/debrief/compare/v0.1.5...v0.1.6
[0.1.5]: https://github.com/linuxdynasty/debrief/compare/v0.1.4...v0.1.5
[0.1.4]: https://github.com/linuxdynasty/debrief/compare/v0.1.3...v0.1.4
[0.1.3]: https://github.com/linuxdynasty/debrief/compare/v0.1.2...v0.1.3
[0.1.2]: https://github.com/linuxdynasty/debrief/compare/v0.1.1...v0.1.2
[0.1.1]: https://github.com/linuxdynasty/debrief/compare/v0.1.0...v0.1.1
[0.1.0]: https://github.com/linuxdynasty/debrief/releases/tag/v0.1.0
