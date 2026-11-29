#!/usr/bin/env bash
# scripts/tests/test-debrief-report-polish.sh — Guard report readability, styling fixes,
# chart ordering, token formatting, and the agent-consumable optimization brief.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
LIB="${ROOT}/scripts/lib"
DEBRIEF="${ROOT}/scripts/debrief.sh"

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); echo "ok - $1"; }
no() { FAIL=$((FAIL + 1)); echo "not ok - $1"; }

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

# 1. Theme toggle, Summary 2x2 briefing, bullet/string support, XSS safety, CSS rules.
if python3 -B - "${LIB}" "${work}" <<'PYEOF'
import json
import os
import re
import sys

sys.path.insert(0, sys.argv[1])
from debrief_render import _label, _order_chart_data, render_html
from debrief_render_skills import _fmt_tokens
from debrief_pareto import render_pareto_card
from debrief_hook_report import render_hook_health_card
from debrief_insights import normalize_repo_name, repo_stats

agg = {
    "meta": {
        "from": "2026-10-30",
        "to": "2026-11-29",
        "harnesses": ["claude", "agy"],
        "prompts": 1500,
        "tool_calls": 42000,
        "top_level_sessions": 1223,
        "total_sessions": 3873,
        "facets_analyzed": 200,
        "days_active": 30,
        "git_commits_in_transcripts": 1024,
        "repos": [],
    },
    "by_harness": {
        "claude": {"sessions": 3000, "top_sessions": 1137, "facets": 167, "prompts": 1400, "tool_calls": 40000, "errors": 500},
    },
    "charts": {
        "response_time_buckets": {"1-2m": 30, "10-30s": 20, "2-10s": 10, "2-5m": 40, "30s-1m": 25, "5-15m": 50, ">15m": 60},
        "prompt_distribution": {"1": 70, "10+": 8, "2-3": 33, "4-9": 9},
        "outcomes": {"unclear": 4, "not_achieved": 1, "partially_achieved": 7, "mostly_achieved": 77, "fully_achieved": 111},
        "satisfaction": {"unsure": 5, "dissatisfied": 1, "satisfied": 40, "likely_satisfied": 30},
        "what_you_wanted": {"ci_workflow_maintenance": 15, "pr_review_and_merge": 54, "bug_fix": 21},
        "top_tools": {"Read": 100, "Bash": 500, "Edit": 250},
    },
    "diff_from_prev": {
        "prev_snapshot_id": "snap-prev",
        "scope_warnings": ["Scope mode differs: prev=session vs curr=all"],
        "kpi_deltas": {"errors_per_session": {"prev": 0.5, "curr": 1.8, "delta": 1.3, "improved": False}},
        "accountability_counts": {"not_done": 1},
        "accountability": [],
    },
    "hook_health": {
        "summary": ["1 hook failed to run 3+ times."],
        "hooks_total": 5,
        "compaction": {"compactions": 10, "failing_hooks": ["pre_compact:bad"]},
        "hooks": [
            {"hook": "h1.sh", "verdict": "broken", "failed": 5, "timed_out": 0, "blocked": 0, "retry_loops": 0, "sessions": 2, "last_seen": "2026-11-29", "failing": True, "last_failed": "2026-11-29", "top_reason": "crashed"},
        ],
        "explanations": [
            {"hook": f"guard-{i}.sh", "blocks": 50 - i * 5, "because": f"guard-{i}.sh blocked {50 - i * 5} actions.", "suggestions": [f"Fix {i}"]}
            for i in range(5)
        ],
    },
    "review_escapes": {
        "prs_reviewed": 12,
        "prs_with_real_escapes": 10,
        "escape_rate_pct": 83.3,
        "real_p0": 0,
        "real_p1": 1,
        "real_p2": 27,
        "timing_noise_p1": 0,
        "prs_multi_round": 2,
        "prs_with_repeat_p1": 0,
        "repeat_p1_rate_pct": 0.0,
        "threads_total": 28,
        "threads_unanswered": 8,
        "unanswered_pct": 28.6,
        "threads_unresolved_on_merged": 3,
        "joined_prs": 0,
        "by_reviewer_source": {"reviewd": 14},
        "by_category": [{"category": "false-green-proof", "p0": 0, "p1": 1, "p2": 4, "repeat": 0, "prs": [7, 13], "hint": "add negative checks"}],
        "per_skill": {},
    },
    "not_tracked": ["Correlation is never causation."],
}
syn = {
    "key_insight": "Focus on upstream brief hygiene </script><script>alert(1)</script>.",
    "at_a_glance": {
        "working": ["94% goal completion across 200 reviewed sessions", "97.7% cache hit rate"],
        "hindering": "Hook timeouts and blind path probes.",
        "quick_wins": "Pre-load skills in subagent briefs.",
        "ambitious": "Add classifier regression fixtures.",
    },
    "agents_md_additions": [
        {"target": "AGENTS.md", "snippet": "Run rg --files before reading.", "why": "Avoids missing-path probes."}
    ],
    "friction_categories": [
        {"title": "Blind path probes", "description": "Guessed paths.", "examples": ["[abc] missed"], "remediation": "Search first."}
    ],
    "narrative_paragraphs": ["Short summary paragraph."],
}

doc = render_html(agg, syn)

# Theme picker exposes curated Light & Dark IDE/terminal themes and protects light themes under dark OS.
assert 'id="theme-select"' in doc
assert ':root:not([data-theme])' in doc
assert "onclick=\"cycleTheme()\"" not in doc
for theme_id in ("classic", "light", "github-light", "catppuccin-latte", "solarized-light", "gruvbox-light", "dark", "tokyo-night", "catppuccin-mocha", "dracula", "nord", "one-dark", "gruvbox-dark", "github-dark"):
    assert f'value="{theme_id}"' in doc, f"missing theme option: {theme_id}"
    if theme_id != "light":
        assert f':root[data-theme="{theme_id}"]' in doc, f"missing CSS block for theme: {theme_id}"

# Summary renders Key Insight banner + 2x2 briefing-grid + bullet list + XSS escaping.
assert 'class="briefing-insight"' in doc
assert 'class="briefing-grid"' in doc
assert '<ul class="briefing-bullets"><li>94% goal completion across 200 reviewed sessions</li><li>97.7% cache hit rate</li></ul>' in doc
assert "</script><script>alert(1)</script>" not in doc

# Humanized plain-English copy (no internal 'facets' / 'prompt-bearing' / 'prob/s' jargon leaked).
assert "1,223 main sessions &middot; 200 sessions reviewed &middot; 30 active days" in doc
assert "facets analyzed" not in doc
assert "prompt-bearing" not in doc
assert "PRs With Missed Bugs" in doc
assert "Sessions Reviewed" in doc

# Negative leg: empty key_insight omits briefing-insight and empty flow key-insight.
syn_no_ins = dict(syn, key_insight="")
doc_no_ins = render_html(agg, syn_no_ins)
assert '<div class="briefing-insight">' not in doc_no_ins
assert '<div class="key-insight">' not in doc_no_ins

# Masthead comma formatting.
assert "<dd>1,223<span class=\"meta-sub\"> of 3,873</span></dd>" in doc
assert "<dd>1,024</dd>" in doc

# Critical CSS definitions present (PR review stats-row, radar wrap, dominated legend color, sane briefing-statement).
assert ".stats-row {" in doc and ".stat-value {" in doc
assert ".radar-table td.raw-signal" in doc
assert ".legend-key.is-dominated { color: var(--adverse-ink); }" in doc
assert "clamp(34px, 4.4vw, 58px)" not in doc

# Chronological / logical / descending chart ordering + acronym preservation.
assert _label("pr_review_and_merge") == "PR review and merge"
assert _label("ci_workflow_maintenance") == "CI workflow maintenance"
for a, b in [("2-10s", "10-30s"), ("10-30s", "30s-1m"), ("30s-1m", "1-2m"), ("1-2m", "&gt;15m")]:
    assert doc.index(f">{a}<") < doc.index(f">{b}<"), f"response bucket order broken: {a} vs {b}"
for a, b in [("1 prompt (one-shot)", "2-3 prompts"), ("2-3 prompts", "4-9 prompts"), ("4-9 prompts", "10+ prompts")]:
    assert doc.index(f">{a}<") < doc.index(f">{b}<"), f"prompt dist order broken: {a} vs {b}"
for a, b in [("Fully achieved", "Mostly achieved"), ("Mostly achieved", "Partially achieved"), ("Partially achieved", "Not achieved"), ("Not achieved", "Unclear")]:
    assert doc.index(f">{a}<") < doc.index(f">{b}<"), f"outcome order broken: {a} vs {b}"
assert doc.index(">PR review and merge<") < doc.index(">Bug fix<") < doc.index(">CI workflow maintenance<")
assert doc.index(">Bash<") < doc.index(">Edit<") < doc.index(">Read<")

# Token formatting handles billions cleanly while keeping millions/thousands intact.
assert _fmt_tokens(72_187_900_000) == "72.2B"
assert _fmt_tokens(1_000_000_000) == "1.0B"
assert _fmt_tokens(950_000_000) == "950.0M"
assert _fmt_tokens(12_500) == "12.5k"
assert _fmt_tokens(42) == "42"

# Hook health collapses guards past top 3 into <details class="more-guards">, and omits disclosure for <= 3.
hh_html = render_hook_health_card(agg)
assert 'class="table-scroll"' in hh_html
assert 'class="more-guards"' in hh_html and "Show 2 more guards" in hh_html
agg_few = {"hook_health": dict(agg["hook_health"], explanations=agg["hook_health"]["explanations"][:3])}
hh_few = render_hook_health_card(agg_few)
assert '<details class="more-guards">' not in hh_few

# Pareto SVG inner x-inset prevents x=0 clipping; zero-overhead note only appears when all overheads are 0.
p_zero = render_pareto_card({
    "pareto": {
        "portfolio_fronts": [{
            "stratum": "execution", "quality_source": "operational", "skills_count": 2,
            "knee_skill": "sk-a", "hypervolume": 0.5,
            "frontier": [{"skill": "sk-a", "effectiveness": 0.6, "overhead_per_load": 0.0, "friction_per_load": 0.5, "loads": 10, "pareto_status": "frontier", "is_knee": True}],
            "dominated": [{"skill": "sk-b", "effectiveness": 0.4, "overhead_per_load": 0.0, "friction_per_load": 1.2, "loads": 5, "pareto_status": "dominated", "is_knee": False, "dominated_by": ["sk-a"]}],
        }],
    }
})
assert "no matching <code>SKILL.md</code> sizes were available" in p_zero
cxs = [float(x) for x in re.findall(r'<circle cx="([0-9.]+)"', p_zero)]
assert cxs and all(cx >= 75.0 for cx in cxs), f"zero-overhead circle clipped near y-axis: {cxs}"

p_nonzero = render_pareto_card({
    "pareto": {
        "portfolio_fronts": [{
            "stratum": "execution", "quality_source": "operational", "skills_count": 1,
            "knee_skill": "sk-a", "hypervolume": 0.5,
            "frontier": [{"skill": "sk-a", "effectiveness": 0.6, "overhead_per_load": 50000.0, "friction_per_load": 0.5, "loads": 10, "pareto_status": "frontier", "is_knee": True}],
            "dominated": [],
        }],
    }
})
assert "no matching <code>SKILL.md</code> sizes were available" not in p_nonzero

# Embedded agent-brief JSON parses cleanly and contains structured priority actions + scope warnings.
m = re.search(r'<script type="application/json" id="debrief-agent-brief">(.*?)</script>', doc, re.S)
assert m, "missing embedded debrief-agent-brief JSON script"
brief = json.loads(m.group(1))
assert brief["schema_version"] == 1
assert brief["scope_warnings"] == ["Scope mode differs: prev=session vs curr=all"]
assert any(a["priority"] == "P0" and a["kind"] == "hook_repair" for a in brief["priority_actions"])
assert any(a["kind"] == "rule_addition" and a["target"] == "AGENTS.md" for a in brief["priority_actions"])
assert brief["review_escapes"]["real_p1"] == 1

# Repository normalization strips .muse/worktrees subagent UUIDs, sibling -wt/ dirs, encoded -worktrees-, temp, and home dirs.
assert normalize_repo_name("/Users/allen/personal-repos/eshu/.muse/worktrees/subagent-v2-01a1bca5-a0d6-7c41-9515-66cc11384770-01a1bce5-3f8a-7441-82b8-685cbaf17a1d") == "eshu"
assert normalize_repo_name("/Users/allen/personal-repos/eshu-wt/10656-downstream") == "eshu"
assert normalize_repo_name("/Users/allen/personal-repos/eshu-mcp-wt/86-closed-world") == "eshu-mcp"
assert normalize_repo_name("-Users-allen-repos-iac-terragrunt-core-infra--worktrees-feat-agentcore-spike-bg-qa") == "iac-terragrunt-core-infra"
assert normalize_repo_name("-Users-allen-repos-boats-chatgpt-app-worktrees-bg-qa-match-prod-values") == "boats-chatgpt-app"
assert normalize_repo_name("/private/tmp") == "(scratch workspace)"
assert normalize_repo_name("/var/folders/22/abc/T/tmp.MqmCnKeE7n") == "(scratch workspace)"
assert normalize_repo_name("/private/var/folders/22/abc/T/replay-iso-yv3yni9v/work") == "(scratch workspace)"
assert normalize_repo_name("-Users-allen") == "(home directory)"
assert normalize_repo_name("/Users/allen") == "(home directory)"
assert normalize_repo_name("subagent-v2-01a1bca5-a0d6-7c41-9515-66cc11384770") == "(subagent sandbox)"
# Negative legs: real repo names with hyphens or numbers stay intact.
assert normalize_repo_name("/Users/allen/personal-repos/eshu-collector-vulnerability-intelligence") == "eshu-collector-vulnerability-intelligence"
assert normalize_repo_name("/Users/allen/repos/boats-chatgpt-app") == "boats-chatgpt-app"
assert normalize_repo_name("/Users/allen/repos/agent-kit") == "agent-kit"
# Child subagent with production parent_session key inherits same-harness parent's real repository (and never collides across harnesses).
rs = repo_stats(
    {
        "muse__p1": {"id": "p1", "harness": "muse", "project": "/Users/allen/personal-repos/eshu", "prompts": 2, "tool_calls": 5, "errors": {}},
        "claude__p1": {"id": "p1", "harness": "claude", "project": "/Users/allen/personal-repos/other-repo", "prompts": 1, "tool_calls": 2, "errors": {}},
        "muse__c1": {"id": "c1", "harness": "muse", "parent_session": "p1", "project": "subagent-v2-01a1bca5-a0d6-7c41-9515-66cc11384770", "prompts": 0, "tool_calls": 10, "errors": {}},
    },
    {"muse__c1"},
)
by_r = {r["repo"]: r for r in rs}
assert by_r["eshu"]["total_sessions"] == 2 and by_r["eshu"]["main_sessions"] == 1, rs
assert by_r["other-repo"]["total_sessions"] == 1 and "(subagent sandbox)" not in by_r, rs

# Write fixtures for CLI summary tests below.
json.dump(agg, open(os.path.join(sys.argv[2], "agg.json"), "w"))
json.dump(syn, open(os.path.join(sys.argv[2], "syn.json"), "w"))
PYEOF
then
	ok "report polish, layout CSS, chart ordering, token billions, Pareto/Hook cards, and embedded JSON brief hold"
else
	no "report polish, layout CSS, chart ordering, token billions, Pareto/Hook cards, and embedded JSON brief hold"
fi

# 2. CLI `debrief summary --format text|markdown|json` outputs valid, enriched summaries.
txt_out="$(bash "${DEBRIEF}" summary --aggregate "${work}/agg.json" --synthesis "${work}/syn.json")"
md_out="$(bash "${DEBRIEF}" summary --aggregate "${work}/agg.json" --synthesis "${work}/syn.json" --format markdown)"
json_out="$(bash "${DEBRIEF}" summary --aggregate "${work}/agg.json" --synthesis "${work}/syn.json" --format json)"

if python3 -B - "${txt_out}" "${md_out}" "${json_out}" <<'PYEOF'
import json
import sys

txt, md, js = sys.argv[1], sys.argv[2], sys.argv[3]
assert "Scope Warn: Scope mode differs: prev=session vs curr=all" in txt, txt
assert "200 reviewed" in txt and "200 facets" not in txt, txt
assert "HOOK HEALTH" in txt and "1 hook failed to run 3+ times." in txt, txt
assert "RULES & WORKFLOW ADDITIONS" in txt and "Run rg --files before reading." in txt, txt

assert md.startswith("# Debrief Workflow-Optimization Brief (2026-10-30 to 2026-11-29)"), md[:120]
assert "200 reviewed" in md and "200 facets" not in md, md
assert "## Prioritized Workflow Changes" in md and "- [ ] **[P0" in md, md
assert "## Hook Health" in md and "Failing compaction hooks: pre_compact:bad" in md, md
assert "## Post-Push PR Review Escapes" in md and "`false-green-proof`" in md, md
assert "## Evidence Caveats" in md and "Correlation is never causation." in md, md

parsed = json.loads(js)
assert parsed["schema_version"] == 1
assert parsed["coverage"]["total_sessions"] == 3873
assert parsed["hook_health"]["failing_now"] == ["h1.sh"]
PYEOF
then
	ok "CLI debrief summary supports text (with Scope Warn/Hook Health/Rules), markdown, and json agent briefs"
else
	no "CLI debrief summary supports text (with Scope Warn/Hook Health/Rules), markdown, and json agent briefs"
fi

echo "PASS test-debrief-report-polish: ${PASS} checks green, ${FAIL} failed"
[ "${FAIL}" -eq 0 ]
