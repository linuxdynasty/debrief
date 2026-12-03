# debrief

**Stop guessing whether your AI coding agent skills, hooks, and rules actually work.**

`debrief` turns your local coding-agent sessions across **Claude Code**, **Codex**, **OpenCode**, **Antigravity (`agy`)**, **Muse**, **Pi**, and **Cursor** into a single, 100% offline interactive report. See which hooks are protecting you vs. trapping agents in loops, which skills actually load vs. sit unused, whether your latest edits really fixed the problem, and copy a ready-made brief straight back into your agent to apply the fixes.

> **7 Mining Harnesses** · **100% Local & Offline** · **Zero External Dependencies** · **14 IDE Themes** · **MIT Licensed** · [Harness Support Matrix](docs/harness-support-matrix.md) · [Changelog](CHANGELOG.md)

![Debrief executive summary showing Key Insight, 2x2 briefing cards, Agent Optimization Brief, and 14-theme IDE picker](examples/screenshots/01-summary.jpeg)

*Open the interactive offline demo right now: [`examples/demo-sample-report.html`](examples/demo-sample-report.html) (synthetic data, zero external requests).*

---

## Quick Start (30 Seconds)

**Universal installer** (auto-detects Claude Code, Codex, OpenCode, Antigravity, Muse, Cursor, and Pi):

```bash
npx @linuxdynasty/debrief@latest install --with-hooks
```

**Or in Claude Code's plugin marketplace:**

```text
/plugin marketplace add linuxdynasty/debrief
/plugin install debrief@debrief
```

Then run `/debrief` inside any of your coding agents:

```text
/debrief                                  # Last 30 days across all your harnesses
/debrief compare against previous report  # Diff against your last debrief + verify past fixes
/debrief for the current session          # Single-session deep dive
/debrief for codex and opencode all time  # Filter by harness or time window
```

---

## Why I Built `debrief`

I run a lot of `/goal` prompts — often **4 to 8 sessions simultaneously** across multiple machines and harnesses (**Muse**, **Claude Code**, **Antigravity (`agy`)**, **OpenCode**, **Codex**, **Pi**, and **Cursor**). Trying to make sure every session was working efficiently, actually following the right skills, hitting working hooks, and sticking to my processes left me feeling **constantly stuck to my monitor or my phone**.

Every two to three weeks I'd get frustrated having to manually review my skills and double-check whether my hooks were still doing what I expected. As my code changes and my projects evolve, my skills, hooks, subagents, and prompting patterns have to evolve right alongside them.

I was also inspired by **Claude Code's `/insights`**, which I love using in Claude — but I had no access to anything like it in Antigravity (`agy`), Codex, OpenCode, Pi, Muse, or Cursor. My initial goal was to build something like `/insights` across every harness I use, tailored to what I actually needed to improve my workflows and my processes. **`debrief` is my answer to that:**

**Run `/debrief` → See what helps vs. hurts → Copy the brief into your agent to fix it → Run `/debrief` again and watch the diff prove it worked.**

---

### 1. See Which Hooks Actually Help vs. Hinder — and *Why* They Fire

Raw block counts are misleading. A guard hook that blocks a bad edit once and the agent complies is **doing its job**, not causing friction.

`debrief` separates every hook into plain-English verdicts:
- **Guarding** — blocked actions and agents complied. Counted under *what's working*, never lumped into errors.
- **Broken** — failed to run `>= 3` times with a `>= 5%` failure rate (or `>= 3` failures when total runs are unobservable: missing script, crash, rejected output), with exact dates showing whether it's still failing.
- **Slow** — timed out `>= 3` times and stalled matching tool calls.
- **Friction** — trapped agents in **retry loops** (the same guard blocking 3+ times in a row).
- **Flaky / Resolved (`resolved_historical`)** — rare or `< 5%`-rate failures (`flaky`), and historical pre-fix failures or timeouts followed by `>= 5` clean runs (`resolved_historical`, shown with a `RESOLVED` badge + note and suppressed from active coaching cards).

Better yet, for every busy guard `debrief` diagnoses **why it fired** — whether subagents started without the required skill, context got wiped after compaction, a skill was re-demanded without compaction, the main agent failed to trigger the skill, or a specific command tripped a broad matcher — and gives you the exact **upstream fix** so guards fire less because the root cause is solved, not because you weakened the guard.

![Hook Health verdicts separating broken, friction, slow, flaky, resolved, and guarding hooks plus root-cause analysis explaining why guards fired](examples/screenshots/06-hook-health.jpeg)

---

### 2. Know Which Skills Actually Load, Which Need Nudging, and Which Are Dead Weight

Installing 25 skills feels productive until half of them never trigger and three of them burn your context budget every turn.

`debrief` automatically discovers your global harness skill directories plus repo-local `.claude/skills`, `.agents/skills`, `.cursor/skills`, and `skills/` (passing `--skills-dir` or `DEBRIEF_SKILLS_DIRS` strictly overrides auto-discovery) and joins them against real transcripts and hook telemetry to show:
- **Natural vs. nudged loads (`Nudged %`) & main/subagent splits** — spot skills that only load when a hook forces them, and see exact `main_loads` / `subagent_loads` splits via symmetric parent/child/team topology (including Claude Agent Teams and Antigravity workflows/swarms) with zero double-counting.
- **Never-loaded skills** — flags installed skills with **zero loads** sitting idle on disk so you can retire or fix them.
- **Skill-less sessions & context bloat** — catches active repos running with zero skills (high errors/redirects → `CREATE` a skill) and bloated threads stacking 6+ skills at once.
- **Post-load error & token attribution** — credits tokens and errors only to skills already loaded on that turn (never pre-load work), paired with blind A/B eval win rates and trigger precision/recall when available.

![Top Skills Flywheel Scorecard showing main vs. subagent load splits, hook loads, nudged percentage, tokens, context overhead, errors, and win rate](examples/screenshots/03-skills.jpeg)

Every run also plots your skills on a **Pareto Front** alongside an explicit **Create / Modify / Remove** action list:

- **What the Pareto Front shows:** Every skill is plotted across three things you care about at once — **quality** (higher is better), **context tokens burned per load** (lower is better), and **friction** (errors, redirects, nudges, or latency; lower is better). The green line (the *Pareto frontier*) marks your best trade-off skills; red dots below it are outperformed by a peer that does at least as well on every metric and strictly better on at least one — so you know exactly which skills to trim or rework.
- **What `HEAD` Regression Alerts catch:** `HEAD` is your latest git commit of a skill. When you edit a `SKILL.md` and the newest commit performs no better on the metrics recorded for both commits (quality, token cost, and friction where recorded) — and worse on at least one — than an earlier commit you already had, `debrief` flags it and tells you which commit to roll back to (or beat) before keeping the change.

![Multi-Objective Pareto Front scatter plot explaining quality vs. token overhead, HEAD regression alerts, and Create/Modify/Remove skill recommendations](examples/screenshots/07-skill-actions-pareto.jpeg)

---

### 3. Stop Overpaying Frontier Models — or Letting Fast Models Push Unchecked

Routing every task to one model wastes frontier budget on simple lookups while leaving fast models to struggle through complex debugging or run risky commands unverified.

`debrief`'s **Model Routing Scorecard (`task_shape × model`)** automatically scores every session across all 7 harnesses:
- **8 deterministic task shapes** — `irreversible_side_effect`, `debugging`, `multi_file_impl`, `single_file_impl`, `small_edit_or_format`, `planning_or_review`, `lookup_read_only`, and `conversation_only`.
- **Auditable fast-tier safety checks (`ADD_CHECK`, P1 — or P2 in the Agent Brief for a single heuristic-fast session with zero failures or escapes in `>=50`-session windows)** — tracks irreversible remote/non-temp actions (`git push`, `gh pr merge`, `gh release`, package/container publishes, remote DB DDL, non-local `kubectl`/`helm`/`terraform`, non-temp `rm -rf`) bound to the executing turn and model tier while excluding local `/tmp` scratch cleanups, localhost/Docker test DBs, and local K8s clusters — citing exact per-action counts and sample session IDs.
- **Within-harness `ESCALATE` & `DOWNGRADE` moves (P2)** — separates concrete verification failures (`test`, `lint`, `typecheck`, `build`, `schema`) and same-tier retry loops from `File Not Found` path-probe noise, joins downstream PR review escapes via multi-signal branch/commit/PR-number extraction, and supports optional strong-model shadow-rerun audits (`debrief sample-routing` + `--routing-evals`) to measure silent miss rates — strictly within each harness (sample-size guarded at `n >= 3`).
- **Mid-session transitions & role routing** — tracks upward/downward tier escalations (plus preceding error counts) and compares main sessions vs. subagent roles, with optional custom tier overrides via `DEBRIEF_MODEL_TIERS_FILE`.

![Model Routing Scorecard in Dracula theme showing KPI tiles, fast-tier safety check banner, within-harness ADD_CHECK/ESCALATE/DOWNGRADE recommendations, task-shape matrix, role routing, and mid-session transitions](examples/screenshots/10-model-routing.jpeg)

---

### 4. Every Run Diffs Against the Last — With Real Accountability

Most usage reports are one-off snapshots you read once and forget. `debrief` saves compact, content-free snapshots automatically so every `--compare-prev` run tracks whether your setup is actually improving:

- **6-Axis Trajectory Radar** — overlays your previous run (dashed) against the current run (filled) across *Outcome Quality*, *Trigger Precision*, *Reliability*, *Goal Alignment*, *Token Efficiency*, and *Cache Efficiency*.
- **Routing KPI Tracking** — diffs mid-session escalation rate, over-routed frontier share, and unchecked fast-tier side effects across snapshots.
- **Recommendation Accountability** — automatically checks whether each recommendation from your previous debrief was **`DONE + VERIFIED`** (shipped and improved the metric), **`DONE + NO EFFECT`** (shipped, didn't help or regressed), pending data, or **`NOT DONE (X2)`** (carried over so ignored fixes don't silently vanish).
- **Git Change-Point Attribution** — inspects git history for your `SKILL.md` and `hooks/` commits and splits sessions into **before vs. after your edit**. You get proof when an edit worked (e.g., `1.25 → 0.5 errors/sess`) — and `debrief` stops nagging you with stale pre-fix history once you've shipped a fix.

![Health view showing overlaid 6-axis Trajectory Radar, diff vs previous report with recommendation accountability, and post-edit git impact](examples/screenshots/05-diff-health.jpeg)

---

### 5. Trace Escaped PR Bugs Back to the Exact Skills & Sessions

With `debrief sync-github` (best-effort when `gh` is logged in), `debrief` pulls PR review comments from **human reviewers, Codex, Claude, Cursor Bugbot, Copilot, CodeRabbit, and `reviewd`**:

- Separates **real escaped bugs (P0/P1/P2)** from CI-timing / offline-sandbox false alarms.
- Tracks **repeat-blocker rates** and **unanswered review threads** left open at merge.
- Joins escaped PRs back to the exact **local agent sessions and loaded skills** that wrote the code, turning recurring review catches into concrete skill or pre-push hook fixes.

![Post-Push PR Review Catches and Escape Rate card mapping missed bug categories and PRs back to loaded skills](examples/screenshots/08-pr-escapes.jpeg)

---

### 6. Close the Loop: One-Click Agent Self-Repair & Two-Sided Coaching

You shouldn't have to manually transcribe report findings into prompts. Every report includes:

- **One-click `Copy brief`** (plus `debrief summary --format markdown|json` and embedded JSON) — a prioritized, agent-ready Markdown checklist (including P1/P2 routing moves, skill fixes, hook repairs, and `AGENTS.md` rules) you can paste directly into Claude Code, Codex, OpenCode, Antigravity, Muse, Cursor, or Pi so your agent tunes its own skills, hooks, and rules.
- **Two-sided Coaching Playbook** — separate, evidence-backed coaching **For You** (prompting habits, mega-threads, steering loops) and **For Your Agents** (rules, hooks, and workflow fixes).

![Expanded Agent Optimization Brief with one-click Copy Markdown Brief button and prioritized P0/P1 action checklist](examples/screenshots/09-agent-brief.jpeg)

---

### 7. Private by Design, Calm to Read

- **100% local & offline** — raw prompts stay on disk and are never uploaded. Reports are single self-contained HTML files (inline CSS, JS, fonts, and SVGs) with zero external network requests.
- **Zero external dependencies** — pure Python 3 + Node >= 18.
- **14 Terminal & IDE themes + mobile support** — Classic (Vibrant Slate), Editorial Paper/Dark, Tokyo Night, Catppuccin Latte/Mocha, Dracula, Nord, GitHub Light/Dark, One Dark Pro, Solarized Light, and Gruvbox Light/Dark.
- **Human-legible terminal summary** — get coverage, radar scores, post-edit verdicts, model routing, hook health, and top actions right in your terminal via `debrief summary`.

<details>
<summary><strong>Example terminal summary output (<code>debrief render</code> / <code>debrief summary</code>)</strong></summary>

```text
========================================================================
DEBRIEF SUMMARY  (since 2026-11-02)
========================================================================
  Report   : ~/.local/share/debrief/debrief-reports/report-2026-12-01-193304.html
  Latest   : ~/.local/share/debrief/debrief-reports/report-latest.html
  Snapshot : ~/.local/share/debrief/debrief-reports/snapshots/snap-20261202-003304.json

COVERAGE
  Sessions : 4,056 total (398 main) | 375 reviewed | 31 active day(s)
  Harnesses: muse=1810, claude=1743, agy=404, opencode=95, codex=4
  Activity : 6,590 prompts | 263.1k tool calls | 9,535 errors | cache hit 97.6%

TRAJECTORY RADAR (0-100%, higher = better)
  Outcome Quality   :  87%          | Trigger Precision :  77%
  Reliability       :  46%          | Goal Alignment    :  76%
  Token Efficiency  :  91%          | Cache Efficiency  :  98%

POST-EDIT IMPACT (Git Change-Points)
  Skills   : 22 edited in window (1 improved, 21 awaiting data, 0 unchanged, 0 regressed)
    - diagnostic-rigor (0c21179) [improved]: 6.66 -> 0.67 errors/session
  Hooks    : 052d923 — improved

PARETO FRONT & DIFF ACCOUNTABILITY
  Pareto    : 2 strata | 22 dominated | HEAD regressions: 0 | HV=0.5240

MODEL ROUTING
  Routing  : 4,056 sessions | escalations 0.1% (7 up / 5 down) | over-routed frontier 6.0% | unchecked fast side effects: 1
    - [ADD_CHECK] opencode:qwen3.8-flash-next (irreversible_side_effect) — Add a stronger-tier check (e.g. deepseek-v4-pro) before git push.
    - [DOWNGRADE] muse:muse-wonder-full-1.0 (lookup_read_only) — Downgrade 47 clean lookup sessions to fast tier (e.g. muse-ember-1.0).
========================================================================
```

</details>

---

## Supported Harnesses

`debrief` mines transcripts, installs the `/debrief` skill, and wires optional content-free telemetry hooks across all **7 harnesses** — see the official [Harness Support Matrix](docs/harness-support-matrix.md) for per-capability coverage across Single-Session, Subagent, and Workflow/Team/Swarm tiers plus documented upstream limitations:

| Harness | Transcript Mining | Skill Install Path | Optional Telemetry Hooks (`--with-hooks`) |
|---|---|---|---|
| **Claude Code** | `~/.claude/projects/**/*.jsonl` + Agent Teams (`~/.claude/teams/*/config.json`) + native facets | `~/.claude/skills/debrief` (or native plugin) | `PostToolUse` (`Skill\|Read`) + `StopFailure` merged into `~/.claude/settings.json` |
| **Codex** | `~/.codex/sessions/**/*.jsonl` + `archived_sessions/*.jsonl.zst` (when `zstd` is on `PATH`) | `~/.codex/skills/debrief` | `PostToolUse` merged into `~/.codex/hooks.json` (run `/hooks` in Codex CLI to trust) |
| **OpenCode** | SQLite v2 + legacy v1 stores | `~/.config/opencode/skill/debrief` | Zero-dep V2 plugin `~/.config/opencode/plugins/debrief-telemetry.js` |
| **Antigravity (`agy`)** | `~/.gemini/antigravity*/brain/**/transcript.jsonl` + workflows & swarms | `~/.gemini/config/skills/debrief` | Dedicated `"debrief"` block in `~/.gemini/config/hooks.json` |
| **Muse** | `~/.local/share/muse/sessions/**/*.jsonl` | `~/.agents/skills/debrief` | Managed hooks file (never clobbers existing `managed_hooks_path`; pass `--merge-muse-hooks` to safely merge into an existing file) |
| **Cursor** | `~/.cursor/projects/**/agent-transcripts/*.jsonl` (`CURSOR_PROJECTS_DIR`, guarded against `state.vscdb`) | `~/.cursor/skills/debrief` | `postToolUse` (v1) merged into `~/.cursor/hooks.json` |
| **Pi** | `~/.pi/agent/sessions/**/<timestamp>_<session-id>.jsonl` (`sessionDir` / `PI_CODING_AGENT_SESSION_DIR`) | `~/.pi/agent/skills/debrief` | Global extension `~/.pi/agent/extensions/debrief-telemetry.ts` (`/reload` after install) |

Hook telemetry is strictly content-free (never records prompts or file contents) and can be disabled anytime with `DEBRIEF_TELEMETRY_OFF=1`.

Harness-specific guides and references live in [`docs/`](docs/): see the [Official Harness Support Matrix](docs/harness-support-matrix.md), [How to debrief your Pi sessions](docs/how-to-debrief-your-pi-sessions.md), and the [Changelog](CHANGELOG.md).

---

## Installation

### Recommended: Universal `npx` Installer (All Harnesses)

```bash
# Auto-detect installed harnesses and install (or upgrade) /debrief skill + lightweight telemetry hooks
npx @linuxdynasty/debrief@latest install --with-hooks

# Target specific harnesses, all 7, or safely merge into an existing Muse hooks file:
npx @linuxdynasty/debrief@latest install --harness claude,codex,opencode --with-hooks
npx @linuxdynasty/debrief@latest install --all --with-hooks
npx @linuxdynasty/debrief@latest install --all --with-hooks --merge-muse-hooks
```

Always include `@latest` when installing or upgrading via `npx` — npm caches bare `npx @linuxdynasty/debrief` specs indefinitely in `~/.npm/_npx/` and will silently reuse an older cached version instead of checking the registry. When invoked via `npx`, the installer stages a stable runtime into `~/.local/share/debrief/runtime/` and links `~/.local/bin/debrief`, so run `debrief` directly (`debrief version`, `debrief doctor`, etc.) after installing rather than bare `npx`.

### Claude Code Plugin Marketplace

```text
/plugin marketplace add linuxdynasty/debrief
/plugin install debrief@debrief
```

Installs the `/debrief` skill and optional content-free `PostToolUse` (`Skill|Read`) and `StopFailure` telemetry hooks automatically.

<details>
<summary><strong>Other install methods (<code>skills</code> CLI, <code>curl</code>, global npm, from source) &amp; uninstall</strong></summary>

#### `skills` CLI (skill-only)
```bash
npx skills add linuxdynasty/debrief
```

#### Universal `curl` One-Liner / Global CLI / From Source
```bash
# Directly from GitHub via npx:
npx github:linuxdynasty/debrief install --with-hooks

# Universal curl-pipe-bash installer (auto-detects installed harnesses):
curl -fsSL https://raw.githubusercontent.com/linuxdynasty/debrief/main/install.sh | bash
curl -fsSL https://raw.githubusercontent.com/linuxdynasty/debrief/main/install.sh | bash -s -- --with-hooks

# Global npm CLI:
npm install -g @linuxdynasty/debrief

# From a local clone:
git clone https://github.com/linuxdynasty/debrief.git
cd debrief && ./install.sh --all --with-hooks
```

#### Diagnostics & Uninstall
```bash
debrief doctor               # Check python3, detected harnesses, skill & hook status (hooks=installed|missing|external), Codex /hooks trust guidance, missing zstd archive warning, and cache
debrief uninstall --all      # Remove debrief skills & hooks (preserves all other user hooks)
```

</details>

---

## Advanced CLI & Reference

Most users just type `/debrief` inside their agent — the skill runs the pipeline automatically. If you want to script it, automate nightly reports, or diff snapshots from the terminal, every stage is available as a standalone CLI command.

<details>
<summary><strong>Direct CLI pipeline (<code>sessions</code>, <code>sync-github</code>, <code>prepare</code>, <code>aggregate</code>, <code>sample-routing</code>, <code>diff</code>, <code>render</code>, <code>summary</code>)</strong></summary>

```bash
# Discover recent sessions and IDs
debrief sessions --days 14 --limit 20

# Optional: sync PR review catches & papercut issues offline via gh (fails open)
debrief sync-github --repo "$PWD" --days 30 --best-effort

# Stage 1: extract/cache metadata and emit review batches
debrief prepare --days 30 --harness all
debrief prepare --current
debrief prepare --session abc12345 --session def67890
debrief prepare --harness codex,opencode --all-time

# Stage 2: store validated session summaries
debrief cache-write facets-batch-01.json

# Stage 3: aggregate across harnesses, hooks, routing scorecard, git change-points, Pareto fronts & diff
# (Skill directories are auto-discovered; pass --skills-dir to strictly override.)
debrief aggregate --days 30 --harness all --repo "$PWD" \
  --compare-prev --out /tmp/agg.json

# Optional: sample clean fast/standard sessions for strong-model shadow-rerun audits,
# then pass comparison results back into aggregate via --routing-evals
debrief sample-routing --days 30 --tier fast,standard --limit 10 --out /tmp/routing-sample.json
debrief aggregate --days 30 --harness all --repo "$PWD" \
  --routing-evals /tmp/routing-evals.jsonl --out /tmp/agg.json

# Note: `--transcript-root` is on `sessions` and `prepare`, not `aggregate`.
# If you scoped extraction with --transcript-root, pass the prepare manifest's
# session IDs to aggregate with --sessions-file (one ID per line).

# Standalone diff between any two snapshots or snapshot vs. aggregate
debrief diff --prev snap-a.json --curr /tmp/agg.json

# Stage 4: render offline interactive HTML report + terminal summary
# (--synthesis is optional; omitting it or leaving cards empty falls back to deterministic aggregate summaries)
debrief render --aggregate /tmp/agg.json --synthesis /tmp/synthesis.json
debrief render --aggregate /tmp/agg.json

# Emit terminal text, Markdown agent brief, or JSON anytime (--synthesis is optional):
debrief summary --aggregate /tmp/agg.json --synthesis /tmp/synthesis.json
debrief summary --aggregate /tmp/agg.json --synthesis /tmp/synthesis.json --format markdown
debrief summary --aggregate /tmp/agg.json --synthesis /tmp/synthesis.json --format json
```

Reports and snapshots are written under `$DEBRIEF_DATA_DIR/debrief-reports/` (default `~/.local/share/debrief/debrief-reports/`).

</details>

<details>
<summary><strong>Environment variables</strong></summary>

| Variable | Default | Purpose |
|---|---|---|
| `DEBRIEF_DATA_DIR` | `$XDG_DATA_HOME/debrief` | Root directory for cache, reports, snapshots, and `skills-usage.jsonl` |
| `DEBRIEF_RUNTIME_DIR` | `$XDG_DATA_HOME/debrief/runtime` | Staged CLI/skill/hook runtime directory used by `install --copy` / `npx` (decoupled from `DEBRIEF_DATA_DIR`) |
| `DEBRIEF_ALIASES_FILE` | *(none)* | Optional TSV (`alias<TAB>canonical`) for normalizing renamed skills |
| `DEBRIEF_SKILLS_DIRS` | *(auto-discovered)* | Colon-separated skill directories; when set (or when `--skills-dir` is passed), strictly overrides automatic discovery across global harness dirs and repo-local skill trees |
| `DEBRIEF_MODEL_TIERS_FILE` | *(built-in heuristic)* | Optional JSON map of exact model name, glob pattern, or substring → `"fast"`, `"standard"`, or `"frontier"` for the Model Routing Scorecard |
| `DEBRIEF_TIMING_NOISE_PHRASES` | *(base `TIMING_NOISE_PHRASES`)* | Optional comma-separated list or JSON array appended to PR review timing-noise exclusion phrases |
| `CURSOR_PROJECTS_DIR` | `~/.cursor/projects` | Override Cursor projects root directory for mining `agent-transcripts/*.jsonl` |
| `DEBRIEF_TELEMETRY_OFF` | `0` | Set to `1` to disable hook telemetry emission |

</details>

<details>
<summary><strong>Offline demo fixture, development, testing &amp; releasing</strong></summary>

#### Demo Report & Screenshots
[`examples/demo-sample-report.html`](examples/demo-sample-report.html) is generated from a deterministic synthetic fixture so screenshots never expose real sessions. See [`examples/README.md`](examples/README.md) for the complete screenshot tour (including workflow charts and mobile layout) and fixture details.

```bash
python3 scripts/lib/debrief_demo_fixture.py \
  --out-dir scripts/fixtures \
  --html examples/demo-sample-report.html
```

#### Development & Testing
```bash
npm test            # Runs all test suites (Python, shell, installer, OpenCode V2 plugin)
npm pack --dry-run  # Inspect published package tarball contents
```

#### Releasing
See [`CHANGELOG.md`](CHANGELOG.md) for release history and the release notes template. Tagging `vX.Y.Z` triggers [`.github/workflows/release.yml`](.github/workflows/release.yml), which verifies version parity across the git tag, `package.json`, and `.claude-plugin/plugin.json`, runs ShellCheck + `npm test`, packs and smoke-tests the tarball, publishes to npm with provenance (when `secrets.NPM_TOKEN` or repository variable `NPM_PUBLISH=true` for npm Trusted Publishing is set), and creates the GitHub Release with the `.tgz` asset and `SHA256SUMS`:

```bash
VER="$(node -p 'require("./package.json").version')"
git tag -a "v${VER}" -m "Release v${VER}"
git push origin "v${VER}"
```

</details>

---

License: [MIT](LICENSE)
