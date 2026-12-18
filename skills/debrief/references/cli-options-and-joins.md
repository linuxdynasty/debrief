# Debrief CLI Options, Environment Overrides & Optional Joins

Reference companion to `skills/debrief/SKILL.md`.

## Scoping Flags (`sessions`, `prepare`, `sync-github`, `aggregate`)

- **Current active session:** `--current` (resolves via harness session env var or fail-closed CWD recency; pass `--harness` if two harnesses are active simultaneously).
- **Explicit sessions:** `--session ID` (repeatable, comma-separated, exact ID, unique `>=8`-char prefix, or `<harness>:<id>`) or `--sessions-file PATH`. Linked child subagents are auto-included unless `--no-children` is passed. Use `debrief sessions [--days N|--all-time] [--harness ...] [--limit N]` to list discoverable IDs.
- **Provider / time / project filters:** `--harness <name[,name...]|all>` (strict validation; unknown names exit `2`), `--since YYYY-MM-DD`, `--days N`, `--all-time`, `--project SUB`.
- **`--transcript-root` bridge:** `--transcript-root` is accepted by `sessions` and `prepare`, **not** by `aggregate`. When used in Step 1, write the `prepare` manifest's session IDs to a file (one ID per line) and pass `--sessions-file PATH` to `aggregate` (or use `--project` / `--harness` / `--all-time`).

## Environment Variables & Auto-Discovery

- `DEBRIEF_ALIASES_FILE` (or `--aliases FILE`): optional TSV mapping legacy skill names to canonical names.
- `DEBRIEF_SKILLS_DIRS` (or repeatable `--skills-dir DIR`): strictly overrides skill directory auto-discovery (default auto-discovers global harness skill dirs plus repo-local `.claude/skills`, `.agents/skills`, `.cursor/skills`, and `skills/` for any `--repo` paths).
- `CURSOR_PROJECTS_DIR`: overrides Cursor projects directory (default `~/.cursor/projects`).
- `DEBRIEF_MODEL_TIERS_FILE`: optional JSON map of exact model name, glob pattern, or substring to `"fast"` | `"standard"` | `"frontier"` (missing/malformed files safely fall back to built-in heuristic).
- Repository auto-discovery: active git repos are auto-discovered from in-window sessions (default `--min-repo-sessions 2`, capped at `--max-repos 10`, `--no-auto-repos` to disable). Pass repeatable `--repo PATH` or `--gh-repo owner/name` to restrict/override.

## GitHub Sync & Offline Joins

- **`sync-github`:** accepts all scoping flags plus `--min-repo-sessions`, `--max-repos`, `--no-auto-repos`, `--repo`, `--gh-repo`, and `--force` (bypasses the 15-minute cache TTL). Caches content-free PR review metadata (universal across human reviewers, `reviewd`, ChatGPT/Codex, Claude, Cursor Bugbot, Copilot, and CodeRabbit) plus `papercut`-labeled issues under `$DEBRIEF_DATA_DIR/debrief-cache/github/`. `aggregate` auto-loads those caches offline (pass `--no-github-cache` to ignore).
- **Optional `aggregate` joins:**
  - `--papercuts FILE`: offline JSON export of labeled issues.
  - `--evals PATH`: controlled A/B replay-eval summaries.
  - `--trigger-evals PATH`: trigger precision/recall JSON (`kind=="trigger-eval"`).
  - `--eval-history [PATH]`: skill version trend JSONL.
  - `--routing-evals PATH`: repeatable JSON/JSONL of strong-model shadow-rerun comparisons to compute silent miss rates. Use `$DEBRIEF sample-routing --days 30 --tier fast,standard --limit 10` to sample clean cheap-tier sessions stratified across task shapes.
- **Change-points & diffs:** `--compare-prev` auto-matches the latest scope-keyed snapshot (or `--compare SNAPSHOT.json`); pass `--ignore-changepoints` for raw unsplit history or `--since-last-edit` to filter to post-change runs. Compare any two snapshots directly via `$DEBRIEF diff --prev A.json --curr B.json`.
- **Render, Summary & Audit:**
  - `render` writes `$XDG_DATA_HOME/debrief/debrief-reports/report-YYYY-MM-DD-HHMMSS.html`, updates `report-latest.html`, persists a scope-keyed snapshot, and embeds `<script type="application/json" id="debrief-agent-brief">`. Override with `--out PATH`, `--snapshot-out PATH`, `--no-snapshot`, or `--json`.
  - `$DEBRIEF summary --aggregate "$WORK/aggregate.json" --synthesis "$WORK/synthesis.json" [--format text|markdown|json]` emits a terminal summary or agent-ready optimization brief.
  - `$DEBRIEF audit --aggregate "$WORK/aggregate.json" --html "$REPORT_HTML"` verifies deterministic report-truth invariants (conservation, cross-section parity, flow determinism, and plain-English hygiene).
