# debrief

Multi-harness operational debrief for AI coding agents — **Claude Code**, **Codex**, **OpenCode**, **Antigravity (`agy`)**, **Muse**, **Cursor**, and **Pi**.

Mines local session transcripts, caches semantic facets, merges optional content-free hook telemetry and git history, and renders an offline interactive HTML report featuring:

- **Flexible scoping** — current session (`--current`), explicit sessions (`--session`, `--sessions-file`), single provider (`--harness`), or full history (`--all-time`) + `debrief sessions` discovery.
- **Report-to-report diff & accountability** — persists compact content-free snapshots and verifies whether prior recommendations were implemented and actually worked (`implemented_verified`, `implemented_ineffective`, `implemented_pending_data`, `not_done`, `resolved_externally`).
- **6-axis Trajectory Radar** — inline-SVG radar across Outcome Quality, Trigger Precision, Reliability, Goal Alignment, Token Efficiency, and Cache Efficiency (overlaid dashed previous vs. filled current in diff mode).
- **Multi-Objective Pareto Fronts** — noise-aware per-`(skill, harness)` version fronts with knee point, `HEAD` regression alerts, and exact 2D hypervolume (`HV` / `ΔHV`), plus stratified skill portfolio fronts and inline-SVG scatter plots.
- **Git change-point / post-edit attribution** — detects per-skill `SKILL.md` and `hooks/` last-edit commits so pre-fix history does not trigger stale `MODIFY` recommendations after you have already improved a skill or hook.
- **Hook health** — tells a broken hook (missing script, crash, timeout) apart from a guard doing its job. Guard blocks are not counted as errors; a hook is flagged as friction only when agents hit the same guard 3+ times in a row, and every flagged hook is named. For each busy guard the report explains why it fired (subagent never loaded the skill, skill lost mid-session, skill did not trigger, or which command tripped it) and suggests the upstream fix.
- **Human-readable & agent-ready** — plain-English labels (no internal pipeline jargon), a built-in **Terminal / IDE Theme Picker** (14 Light & Dark themes including Classic Vibrant Slate, Editorial Paper/Dark, Tokyo Night, Catppuccin Latte/Mocha, Dracula, Nord, GitHub Light/Dark, One Dark Pro, Solarized Light, and Gruvbox Light/Dark), a one-click **Copy brief** button, an embedded `<script type="application/json" id="debrief-agent-brief">` payload, and `debrief summary --format markdown|json` for downstream workflow-optimization agents.
- **Zero external dependencies & local-first privacy** — pure Python 3 + Node >= 18 + inline CSS/SVG HTML reports. Raw prompts stay on disk and are never uploaded.

---

## Installation

### 1. Claude Code Plugin Marketplace
In Claude Code:
```text
/plugin marketplace add linuxdynasty/debrief
/plugin install debrief@debrief
```
This installs the `/debrief` skill and optional lightweight content-free `PostToolUse` (`Skill`) and `StopFailure` telemetry hooks automatically.

### 2. Universal Installer via `npx` (all harnesses)
Works with **Claude Code**, **Codex**, **OpenCode**, **Antigravity (`agy`)**, **Muse**, **Cursor**, and **Pi**:

```bash
# Auto-detect installed harnesses and install /debrief skill + lightweight telemetry hooks
npx @linuxdynasty/debrief install --with-hooks

# Or directly from GitHub before npm publish:
npx github:linuxdynasty/debrief install --with-hooks

# Target specific harnesses or all 7:
npx @linuxdynasty/debrief install --harness claude,codex,opencode --with-hooks
npx @linuxdynasty/debrief install --all --with-hooks
```

When invoked via `npx`, the installer stages a stable copy of the runtime into `~/.local/share/debrief/runtime/` and links `~/.local/bin/debrief` so `/debrief` and hooks keep working after npm cleans its `_npx` cache.

### 3. `skills` CLI (skill-only install)
```bash
npx skills add linuxdynasty/debrief
```

### 4. Universal `curl` One-Liner / Global CLI / From Source
```bash
# Universal curl-pipe-bash installer (auto-detects all installed harnesses):
curl -fsSL https://raw.githubusercontent.com/linuxdynasty/debrief/main/install.sh | bash
curl -fsSL https://raw.githubusercontent.com/linuxdynasty/debrief/main/install.sh | bash -s -- --with-hooks

# Global npm CLI:
npm install -g @linuxdynasty/debrief

# Or from a local clone:
git clone https://github.com/linuxdynasty/debrief.git
cd debrief && ./install.sh --all --with-hooks
```

### Uninstall & Diagnostics
```bash
debrief doctor               # Check python3, detected harnesses, skills, hooks, cache
debrief uninstall --all      # Remove debrief skills & hooks (preserves all other user hooks)
```

---

## Per-Harness Support Matrix

| Harness | Transcript Mining | Skill Install Path | Optional Telemetry Hooks (`--with-hooks`) |
|---|---|---|---|
| **Claude Code** | `~/.claude/projects/**/*.jsonl` + native facets | `~/.claude/skills/debrief` (or native plugin) | `PostToolUse` (`Skill`) + `StopFailure` merged into `~/.claude/settings.json` |
| **Codex** | `~/.codex/sessions/**/*.jsonl` + `archived_sessions/*.jsonl.zst` | `~/.codex/skills/debrief` | `PostToolUse` merged into `~/.codex/hooks.json` |
| **OpenCode** | SQLite v2 + legacy v1 stores | `~/.config/opencode/skill/debrief` | Zero-dep V2 plugin `~/.config/opencode/plugins/debrief-telemetry.js` |
| **Antigravity (`agy`)** | `~/.gemini/antigravity*/brain/**/transcript.jsonl` | `~/.gemini/config/skills/debrief` | Dedicated `"debrief"` block in `~/.gemini/config/hooks.json` |
| **Muse** | `~/.local/share/muse/sessions/**/*.jsonl` | `~/.agents/skills/debrief` | Managed hooks file (never clobbers existing `managed_hooks_path`) |
| **Cursor** | Skill install | `~/.cursor/skills/debrief` | Skill-only |
| **Pi** | `~/.pi/agent/sessions/**/<timestamp>_<session-id>.jsonl` (root follows `sessionDir`, `PI_CODING_AGENT_SESSION_DIR`, then `~/.pi/agent/sessions`) | `~/.pi/agent/skills/debrief` | Global extension `~/.pi/agent/extensions/debrief-telemetry.ts` |

Opt out of hook telemetry at any time with `DEBRIEF_TELEMETRY_OFF=1`.

---

## Usage

Harness-specific guides live in [`docs/`](docs/): see
[How to debrief your Pi sessions](docs/how-to-debrief-your-pi-sessions.md).

### Inside any harness
Invoke `/debrief`:
- `/debrief` — default 30-day debrief across all 6 mining harnesses
- `/debrief for the current session` — single-session Deep-Dive (`--current`)
- `/debrief for codex and opencode all time` — `--harness codex,opencode --all-time`
- `/debrief compare against previous report` — `--compare-prev` with overlaid Trajectory Radar + accountability

### Directly from the CLI
```bash
# Discover recent sessions and IDs
debrief sessions --days 14 --limit 20

# Stage 1: extract/cache metadata and emit Stage 2 facet batches
debrief prepare --days 30 --harness all
debrief prepare --current
debrief prepare --session abc12345 --session def67890
debrief prepare --harness codex,opencode --all-time

# Stage 2: store validated semantic facets
debrief cache-write facets-batch-01.json

# Stage 3: aggregate across harnesses, hooks, git change-points, Pareto fronts & diff
debrief aggregate --days 30 --harness all --repo "$PWD" \
  --skills-dir ~/.claude/skills --compare-prev --out /tmp/agg.json

# `--transcript-root` is on `sessions` and `prepare`, not `aggregate`. If you
# scoped extraction with --transcript-root, pass the prepare manifest's session
# IDs to aggregate with --sessions-file (one ID per line).

# Standalone diff between any two snapshots or snapshot vs aggregate
debrief diff --prev snap-a.json --curr /tmp/agg.json

# Stage 4: render offline interactive HTML report + human-legible CLI summary
debrief render --aggregate /tmp/agg.json --synthesis /tmp/synthesis.json
# (pass --json for compact path JSON, or emit text / Markdown / JSON agent briefs anytime:)
debrief summary --aggregate /tmp/agg.json --synthesis /tmp/synthesis.json
debrief summary --aggregate /tmp/agg.json --synthesis /tmp/synthesis.json --format markdown
debrief summary --aggregate /tmp/agg.json --synthesis /tmp/synthesis.json --format json
```

Reports and snapshots are written under `$DEBRIEF_DATA_DIR/debrief-reports/` (default `~/.local/share/debrief/debrief-reports/`).

---

## Example Report & CLI Output

Open **[`examples/demo-sample-report.html`](examples/demo-sample-report.html)** in any browser. It is a complete report rendered from synthetic data: 100% offline, zero external requests, inline CSS, fonts, and SVG. Regenerate it with `python3 scripts/lib/debrief_demo_fixture.py --out-dir scripts/fixtures --html examples/demo-sample-report.html`.

### Terminal Summary (`debrief render` / `debrief summary`)
```text
========================================================================
DEBRIEF SUMMARY  (since 2026-10-28)
========================================================================
  Report   : ~/.local/share/debrief/debrief-reports/report-2026-11-29-150923.html
  Latest   : ~/.local/share/debrief/debrief-reports/report-latest.html
  Snapshot : ~/.local/share/debrief/debrief-reports/snapshots/snap-20261129-150923.json

COVERAGE
  Sessions : 3,206 total (923 main) | 228 reviewed | 31 active day(s)
  Harnesses: muse=1795, claude=1240, agy=86, opencode=83, codex=2
  Activity : 4,420 prompts | 184.1k tool calls | 5,474 errors | cache hit 97.8%

TRAJECTORY RADAR (0-100%, higher = better)
  Outcome Quality   :  79%          | Trigger Precision :  77%
  Reliability       :  54%          | Goal Alignment    :  83%
  Token Efficiency  :  87%          | Cache Efficiency  :  98%

POST-EDIT IMPACT (Git Change-Points)
  Skills   : 22 edited in window (1 improved, 21 awaiting data, 0 unchanged, 0 regressed)
    - diagnostic-rigor (0c21179) [improved]: 6.66 -> 0.67 errors/session
  Hooks    : 052d923 — improved

PARETO FRONT & DIFF ACCOUNTABILITY
  Pareto    : 2 strata | 23 dominated | HEAD regressions: 0 | HV=0.4933
========================================================================
```

### Interactive Offline HTML Report

The report opens on a crisp one-screen summary with a **Key Insight**, **2×2 color-accented briefing cards**, a collapsible **Agent Optimization Brief** (with one-click **Copy brief** in the sticky nav), and a **Terminal / IDE Theme Picker** in the masthead (14 Light & Dark themes + Auto). Six further groups open on demand: health, work, flow, skills, coaching, and next steps.

![Classic Vibrant Slate report summary with Key Insight, 2x2 briefing cards, Agent Optimization Brief, and IDE theme picker](examples/screenshots/01-summary.jpeg)

**A briefing before the charts (shown in Classic — Vibrant Slate).** The summary leads with the Key Insight, what's working, what's hindering progress, quick wins, and ambitious workflows, plus a copyable brief for downstream optimization agents. Everything else stays collapsed until you open it.

| Workflow evidence (Tokyo Night) | Skill scorecard (Catppuccin Mocha) |
|---|---|
| ![Tokyo Night dark workflow view with narrative card, chronological response-time buckets, and prompt-distribution bars](examples/screenshots/02-flow.jpeg) | ![Catppuccin Mocha dark skill scorecard with highlighted row and tabular metrics](examples/screenshots/03-skills.jpeg) |

**Calm editorial cards in your favorite IDE theme.** Clean surface framing, semantic accents (evidence, direction, adverse), chronological/ranked bar charts, and `How to read` info tooltips carry the hierarchy across every Light and Dark preset.

<p align="center">
  <img src="examples/screenshots/04-mobile.jpeg" alt="Editorial Paper mobile report summary at 390px with compact sticky navigation" width="390">
</p>

**The same reading order on mobile (shown in Editorial Paper).** Navigation stays compact, wide tables scroll inside their containers, and cards stack cleanly at 390px.

The example is generated from a deterministic fixture, so screenshots and design
experiments never expose a real user's sessions. See
[`examples/README.md`](examples/README.md) for the screenshot tour, fixture
tables, and regeneration command.

---

## Environment Variables

| Variable | Default | Purpose |
|---|---|---|
| `DEBRIEF_DATA_DIR` | `$XDG_DATA_HOME/debrief` | Root directory for cache, reports, snapshots, and `skills-usage.jsonl` |
| `DEBRIEF_RUNTIME_DIR` | `$XDG_DATA_HOME/debrief/runtime` | Staged CLI/skill/hook runtime directory used by `install --copy` / `npx` (decoupled from `DEBRIEF_DATA_DIR`) |
| `DEBRIEF_ALIASES_FILE` | *(none)* | Optional TSV (`alias<TAB>canonical`) for normalizing renamed skills |
| `DEBRIEF_SKILLS_DIRS` | *(none)* | Colon-separated skill directories for overhead & change-point tracking |
| `DEBRIEF_TELEMETRY_OFF` | `0` | Set to `1` to disable hook telemetry emission |

---

## Development & Testing

```bash
npm test            # Runs all 17 test suites (Python, shell, installer, OpenCode V2 plugin)
npm pack --dry-run  # Inspect published package tarball contents
```

## Releasing

Tagging `vX.Y.Z` triggers [`.github/workflows/release.yml`](.github/workflows/release.yml), which verifies version parity across the git tag, `package.json`, and `.claude-plugin/plugin.json`, runs ShellCheck + `npm test`, packs and smoke-tests the tarball, publishes to npm with provenance (when `secrets.NPM_TOKEN` or repository variable `NPM_PUBLISH=true` for npm Trusted Publishing is set), and creates the GitHub Release with the `.tgz` asset and `SHA256SUMS`:

```bash
# Tag matching package.json & .claude-plugin/plugin.json (e.g. vX.Y.Z):
VER="$(node -p 'require("./package.json").version')"
git tag -a "v${VER}" -m "Release v${VER}"
git push origin "v${VER}"
```

License: [MIT](LICENSE)
