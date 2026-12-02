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

# Negative leg: empty key_insight with empty agg omits briefing-insight and flow key-insight;
# with populated agg, deterministic fallback fills briefing-insight cleanly.
syn_no_ins = dict(syn, key_insight="")
doc_empty_no_ins = render_html({}, syn_no_ins)
assert '<div class="briefing-insight">' not in doc_empty_no_ins
assert '<div class="key-insight">' not in doc_empty_no_ins
doc_fb_ins = render_html(agg, syn_no_ins)
assert '<div class="briefing-insight">' in doc_fb_ins
assert "94%" in doc_fb_ins and "1,223" in doc_fb_ins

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

# 3. Deterministic 01 Summary fallbacks, verbatim syn precedence, guarding/resolved safety, XSS, and empty agg.
if python3 -B - "${LIB}" "${work}" <<'PYEOF'
import json
import os
import re
import sys

sys.path.insert(0, sys.argv[1])
from debrief_agent_brief import _clean_text, build_agent_brief, format_agent_brief_markdown
from debrief_briefing import briefing_text
from debrief_render import _render_briefing_copy, render_html
from debrief_summary import (
    build_fallback_at_a_glance,
    build_fallback_key_insight,
    format_terminal_summary,
    resolve_briefing,
)

rich_agg = {
    "meta": {
        "from": "2026-11-01",
        "to": "2026-11-30",
        "harnesses": ["claude", "muse"],
        "prompts": 400,
        "tool_calls": 5000,
        "top_level_sessions": 80,
        "total_sessions": 120,
        "facets_analyzed": 50,
        "days_active": 20,
    },
    "by_harness": {
        "claude": {"sessions": 70, "top_sessions": 50, "facets": 30, "prompts": 250, "tool_calls": 3000, "errors": 40},
        "muse": {"sessions": 50, "top_sessions": 30, "facets": 20, "prompts": 150, "tool_calls": 2000, "errors": 25},
    },
    "session_health": {
        "cache_by_harness": {"claude": {"tokens_in": 100000, "cache_hit_pct": 88.5}},
    },
    "charts": {
        "outcomes": {"fully_achieved": 32, "mostly_achieved": 10, "partially_achieved": 5, "not_achieved": 3},
        "primary_friction_types": {"missing_path_probe": 11, "tool_failure": 4},
        "tool_error_categories": {"Command Failed": 20, "Hook Blocked": 99},
    },
    "diff_from_prev": {
        "radar_diff": {
            "area_prev": 0.70,
            "area_curr": 0.745,
            "area_delta_pct": 6.4,
            "axes": {
                "reliability": {"prev": 0.50, "curr": 0.58, "delta": 0.08, "label": "Reliability"},
                "quality": {"prev": 0.81, "curr": 0.84, "delta": 0.03, "label": "Outcome Quality"},
            },
        },
        "accountability_counts": {"not_done": 3},
    },
    "changepoints": {
        "hooks": {"verdict": "improved", "edited_sha": "abc1234", "pre": {"sessions": 20, "hook_problems_per_session": 0.6}, "post": {"sessions": 25, "hook_problems_per_session": 0.1}},
        "summary": {"skills_edited_in_window": 1, "improved": 1},
    },
    "hook_health": {
        "compaction": {"compactions": 4, "failing_hooks": ["pre_compact_sync.sh"]},
        "hooks": [
            {"hook": "guard-ok.sh", "verdict": "guarding", "blocked": 14, "failed": 0, "timed_out": 0, "retry_loops": 0},
            {"hook": "old-fixed.sh", "verdict": "resolved_historical", "resolved_historical": True, "failed": 9, "failing": True, "ongoing": True, "timed_out": 0, "retry_loops": 0},
            {"hook": "bad<script>alert(1)</script>.sh", "verdict": "broken", "failed": 7, "failing": True, "ongoing": True, "timed_out": 0, "retry_loops": 0},
        ],
    },
    "model_routing": {
        "sessions_analyzed": 80,
        "unchecked_side_effects_count": 3,
        "shadow_audit": None,
        "recommendations": [
            {"action": "ADD_CHECK", "target": "muse:fast-m (irreversible_side_effect)", "suggestion": "Add stronger-tier check before fast-m runs git push."},
            {"action": "ESCALATE", "target": "claude:fast-c (multi_file_impl)", "suggestion": "Route multi_file_impl tasks up to frontier tier."},
            {"action": "DOWNGRADE", "target": "claude:pro-c (lookup_read_only)", "suggestion": "Downgrade lookup_read_only tasks to fast tier."},
        ],
    },
    "review_escapes": {
        "prs_reviewed": 10,
        "prs_with_real_escapes": 4,
        "real_p0": 0,
        "real_p1": 2,
        "real_p2": 5,
        "timing_noise_p1": 6,
    },
    "pareto": {
        "summary": {"observational_skills_count": 7, "portfolio_strata": 0},
    },
    "skill_recommendations": [
        {"action": "modify", "target": "sk<img src=x onerror=alert(1)>", "suggestion": "Add verification step before pushing.", "reason": "High errors."},
        {"action": "create", "target": "repo-setup", "suggestion": "Create a setup skill for recurring env errors.", "reason": "Env issues."},
    ],
}

# 3a. Full syn wins verbatim over fallback.
full_syn = {
    "key_insight": "Exact custom insight.",
    "at_a_glance": {
        "working": ["Custom working 1", "Custom working 2"],
        "hindering": "Custom hindering.",
        "quick_wins": "Custom quick win.",
        "ambitious": ["Custom ambitious 1"],
    },
}
res_full = resolve_briefing(rich_agg, full_syn)
assert res_full["key_insight"] == "Exact custom insight."
assert res_full["at_a_glance"] == full_syn["at_a_glance"]
brief_full = build_agent_brief(rich_agg, full_syn)
assert brief_full["key_insight"] == "Exact custom insight."
assert brief_full["at_a_glance"]["hindering"] == "Custom hindering."

# 3b. Partial syn preserves provided card(s) and fills missing/empty ones.
partial_syn = {
    "key_insight": "",
    "at_a_glance": {
        "working": "Keep this working text verbatim.",
        "hindering": ["  ", ""],
        "quick_wins": "",
    },
}
res_partial = resolve_briefing(rich_agg, partial_syn)
assert res_partial["at_a_glance"]["working"] == "Keep this working text verbatim."
assert isinstance(res_partial["at_a_glance"]["hindering"], list) and len(res_partial["at_a_glance"]["hindering"]) >= 1
assert isinstance(res_partial["at_a_glance"]["quick_wins"], list) and len(res_partial["at_a_glance"]["quick_wins"]) >= 1
assert isinstance(res_partial["at_a_glance"]["ambitious"], list) and len(res_partial["at_a_glance"]["ambitious"]) >= 1
assert res_partial["key_insight"], "expected fallback key_insight for populated agg"

# 3c. Fallback bullets stay concise (<= 220 chars), capped at <= 3 per card, plain English (zero schema jargon).
fb = build_fallback_at_a_glance(rich_agg)
fb_ki = build_fallback_key_insight(rich_agg, fallback_glance=fb)
assert fb_ki and len(fb_ki) <= 300
forbidden_jargon = ("facets", "missing_path_probe", "diff_from_prev", "unchecked_side_effects", "hook_health.failed", "by_shape_model")
for card_k in ("working", "hindering", "quick_wins", "ambitious"):
    bullets = fb[card_k]
    assert 1 <= len(bullets) <= 3, (card_k, bullets)
    for b in bullets:
        assert len(b) <= 220, f"bullet too long ({len(b)}): {b}"
        low = b.lower()
        for tok in forbidden_jargon:
            assert tok not in low, f"jargon {tok!r} leaked in {card_k}: {b!r}"
for tok in forbidden_jargon:
    assert tok not in fb_ki.lower(), f"jargon {tok!r} leaked in key_insight: {fb_ki!r}"

# Verify key signals landed in the right cards.
w_join = " ".join(fb["working"])
h_join = " ".join(fb["hindering"])
q_join = " ".join(fb["quick_wins"])
a_join = " ".join(fb["ambitious"])
assert "84% of 50 reviewed sessions (42) fully or mostly achieved their goal." in w_join and "88.5%" in w_join and "+6.4%" in w_join and "guard hook" in w_join, w_join
assert "3 sessions ran irreversible side effects" in h_join and "fast-tier" not in h_join and "bad<script>alert(1)</script>.sh" in h_join and "Post-push PR review caught real issues on 4 of 10 PRs (2 P1, 5 P2 catches)." in h_join, h_join
assert fb["hindering"][0].startswith("1 active hook issue:"), fb["hindering"]
assert "guard-ok.sh" not in h_join and "old-fixed.sh" not in h_join, h_join
assert "multi-file implementation" in q_join and "multi_file_impl" not in q_join, q_join
assert "debrief sample-routing" in a_join and "--routing-evals" in a_join and "--evals" in a_join and "carried-over" in a_join, a_join

# 3d. Guarding + resolved_historical hooks + CI-timing noise NEVER appear in hindering;
# historical non-guarding hooks appear ONLY when no active hooks exist.
safe_hooks_agg = {
    "meta": {"total_sessions": 10, "top_level_sessions": 10, "facets_analyzed": 0, "days_active": 3},
    "hook_health": {
        "compaction": {"compactions": 1, "failing_hooks": ["compact-err.sh"]},
        "hooks": [
            {"hook": "only-guard.sh", "verdict": "guarding", "blocked": 12, "failed": 0, "timed_out": 0, "retry_loops": 0},
            {"hook": "was-broken.sh", "verdict": "resolved_historical", "resolved_historical": True, "failed": 8, "failing": False, "ongoing": False, "timed_out": 0, "retry_loops": 0},
            {"hook": "flag-resolved.sh", "verdict": "broken", "resolved_historical": True, "failed": 6, "failing": False, "ongoing": False, "timed_out": 0, "retry_loops": 0},
        ],
    },
    "review_escapes": {"prs_reviewed": 5, "prs_with_real_escapes": 0, "real_p0": 0, "real_p1": 0, "real_p2": 0, "timing_noise_p1": 4},
}
fb_safe = build_fallback_at_a_glance(safe_hooks_agg)
h_safe = " ".join(fb_safe["hindering"])
assert "only-guard.sh" not in h_safe and "was-broken.sh" not in h_safe and "flag-resolved.sh" not in h_safe, h_safe
assert "Post-push PR review" not in h_safe, h_safe
assert "only-guard" not in h_safe and "guard hook" in " ".join(fb_safe["working"]), fb_safe["working"]
assert "compact-err.sh" in " ".join(fb_safe["ambitious"]), fb_safe["ambitious"]

hist_hook_agg = {
    "meta": {"total_sessions": 10, "top_level_sessions": 10},
    "hook_health": {
        "hooks": [
            {"hook": "hist-slow.sh", "verdict": "slow", "failed": 0, "timed_out": 4, "failing": False, "ongoing": False, "retry_loops": 0},
        ]
    },
}
fb_hist = build_fallback_at_a_glance(hist_hook_agg)
assert "hist-slow.sh" in " ".join(fb_hist["hindering"]), fb_hist["hindering"]

# 3e. render_html(rich_agg, None) escapes hostile XSS and has zero briefing-empty placeholders.
doc_none = render_html(rich_agg, None)
assert 'class="briefing-empty"' not in doc_none, "unexpected briefing-empty for populated agg"
assert 'class="briefing-insight"' in doc_none
assert "<script>alert(1)</script>" not in doc_none
assert "<img src=x onerror=alert(1)>" not in doc_none
assert "&lt;script&gt;alert(1)&lt;/script&gt;" in doc_none
# Check visible Summary section specifically (embedded JSON has schema keys like unchecked_side_effects_count).
m_sum = re.search(r'<section class="briefing" aria-label="Briefing">.*?</section>', doc_none, re.S)
assert m_sum, "missing briefing section"
sum_html = re.sub(r'<details class="agent-brief-card".*?</details>', '', m_sum.group(0), flags=re.S)
for tok in ("missing_path_probe", "unchecked_side_effects", "diff_from_prev", "facets"):
    assert tok not in sum_html.lower(), f"jargon {tok!r} leaked in 01 Summary HTML"

# 3f. Empty agg={} renders cleanly without crashing or fabricating counts.
assert build_fallback_key_insight({}) == ""
assert build_fallback_at_a_glance({}) == {"working": [], "hindering": [], "quick_wins": [], "ambitious": []}
doc_empty = render_html({}, None)
assert '<div class="briefing-insight">' not in doc_empty
assert 'class="briefing-empty"' in doc_empty
assert format_terminal_summary({}, syn={}).startswith("====")

# 3g. format_terminal_summary handles list-valued at_a_glance.working cleanly without raw Python list syntax.
ts_list = format_terminal_summary({}, syn={"key_insight": "", "at_a_glance": {"working": ["First win", "Second win"]}})
assert "KEY INSIGHT" in ts_list
assert "First win; Second win" in ts_list, ts_list
assert "['First win'" not in ts_list, ts_list

# 3h. build_agent_brief(rich_agg, None), format_agent_brief_markdown(rich_agg, None),
# and embedded #debrief-agent-brief JSON in doc_none match HTML 01 Summary fallbacks.
brief_none = build_agent_brief(rich_agg, None)
md_none = format_agent_brief_markdown(rich_agg, None)
assert brief_none["key_insight"] == fb_ki, (brief_none["key_insight"], fb_ki)
for card_k in ("working", "hindering", "quick_wins", "ambitious"):
    assert brief_none["at_a_glance"][card_k] == " ".join(fb[card_k]), (card_k, brief_none["at_a_glance"], fb)
assert f"## Key Insight\n{fb_ki}" in md_none, md_none
m_emb = re.search(r'<script type="application/json" id="debrief-agent-brief">(.*?)</script>', doc_none, re.S)
assert m_emb, "missing embedded debrief-agent-brief in doc_none"
emb_none = json.loads(m_emb.group(1))
assert emb_none == brief_none, "embedded JSON brief should match build_agent_brief(rich_agg, None)"
assert emb_none["key_insight"] == fb_ki
for card_k in ("working", "hindering", "quick_wins", "ambitious"):
    assert emb_none["at_a_glance"][card_k] == " ".join(fb[card_k])
    assert _render_briefing_copy(fb[card_k]) in sum_html, f"missing rendered fallback for {card_k} in 01 Summary"

# 3i. Malformed syn: non-dict at_a_glance, bool/None/dict items rejected in scalar helpers,
# while resolve_briefing preserves valid non-empty syn verbatim.
for bad_glance in ("not-a-dict", ["a", "b"], None):
    r_bad = resolve_briefing(rich_agg, {"key_insight": None, "at_a_glance": bad_glance})
    assert r_bad["key_insight"] == fb_ki
    assert r_bad["at_a_glance"] == fb

assert briefing_text(None) == ""
assert briefing_text(False) == ""
assert briefing_text(True) == ""
assert briefing_text({}) == ""
assert briefing_text([None, False, True, {}, "   "]) == ""
assert briefing_text(["Valid", None, False, True, {}, 42]) == "Valid; 42"
assert _render_briefing_copy(None) == '<p class="briefing-empty">—</p>'
assert _render_briefing_copy(False) == '<p class="briefing-empty">—</p>'
assert _render_briefing_copy(True) == '<p class="briefing-empty">—</p>'
assert _render_briefing_copy({}) == '<p class="briefing-empty">—</p>'
assert _render_briefing_copy([None, False, True, {}]) == '<p class="briefing-empty">—</p>'
assert _render_briefing_copy(["Keep me", None, False, True, {}, 7]) == '<ul class="briefing-bullets"><li>Keep me</li><li>7</li></ul>'
assert _clean_text(None) == ""
assert _clean_text(False) == ""
assert _clean_text(True) == ""
assert _clean_text({}) == ""
assert _clean_text(["Keep me", None, False, True, {}, 7]) == "Keep me 7"

mixed_syn = {
    "key_insight": [None, False, {}],
    "at_a_glance": {
        "working": [None, False, {}],
        "hindering": ["Real blocker", None, False, True, {}],
        "quick_wins": False,
        "ambitious": {},
    },
}
res_mixed = resolve_briefing(rich_agg, mixed_syn)
assert res_mixed["key_insight"] == fb_ki
assert res_mixed["at_a_glance"]["working"] == fb["working"]
assert res_mixed["at_a_glance"]["hindering"] == ["Real blocker", None, False, True, {}]
assert res_mixed["at_a_glance"]["quick_wins"] == fb["quick_wins"]
assert res_mixed["at_a_glance"]["ambitious"] == fb["ambitious"]
brief_mixed = build_agent_brief(rich_agg, mixed_syn)
assert brief_mixed["at_a_glance"]["hindering"] == "Real blocker"
doc_mixed = render_html(rich_agg, mixed_syn)
assert '<ul class="briefing-bullets"><li>Real blocker</li></ul>' in doc_mixed
assert "<li>None</li>" not in doc_mixed and "<li>False</li>" not in doc_mixed and "<li>{}</li>" not in doc_mixed

# 3j. Malformed agg: non-list containers and negative counts do not crash or leak bogus text.
malformed_agg = {
    "meta": {
        "total_sessions": 12,
        "top_level_sessions": -1,
        "facets_analyzed": -4,
        "days_active": -2,
        "harnesses": "claude",
    },
    "by_harness": {"claude": {"sessions": 12, "errors": 0}},
    "hook_health": {"hooks": "not-a-list", "compaction": {"failing_hooks": [None, False, {}, "bad-comp.sh"]}},
    "model_routing": {"sessions_analyzed": 5, "recommendations": "not-a-list"},
    "skill_recommendations": {"not": "a-list"},
    "coaching_playbook": {"for_agents": {"not": "a-list"}},
    "pareto": {"observational_scatter": "not-a-list", "portfolio_fronts": "not-a-list"},
    "diff_from_prev": {"scope_warnings": "not-a-list", "accountability": "not-a-list"},
}
fb_mal = build_fallback_at_a_glance(malformed_agg)
ki_mal = build_fallback_key_insight(malformed_agg, fallback_glance=fb_mal)
assert "Tracked 12 sessions across 1 harness." in fb_mal["working"], fb_mal["working"]
assert "-1" not in " ".join(fb_mal["working"]) and "-1" not in ki_mal, (fb_mal, ki_mal)
assert "6 harnesses" not in " ".join(fb_mal["working"]), fb_mal["working"]
assert "bad-comp.sh" in " ".join(fb_mal["ambitious"]) and "False" not in " ".join(fb_mal["ambitious"]), fb_mal["ambitious"]
mal_brief = build_agent_brief(malformed_agg, None)
assert mal_brief["coverage"]["top_level_sessions"] == 0
assert mal_brief["window"]["harnesses"] == ["claude"], mal_brief["window"]
# Also test empty dict for_agents={} and all-negative counts yielding empty fallback.
malformed_neg = {
    "meta": {"total_sessions": -5, "top_level_sessions": -1, "facets_analyzed": -2, "days_active": -1, "harnesses": [None, False, {}]},
    "coaching_playbook": {"for_agents": {}},
    "hook_health": {"hooks": None, "compaction": {"failing_hooks": "bad-str"}},
}
assert build_fallback_at_a_glance(malformed_neg) == {"working": [], "hindering": [], "quick_wins": [], "ambitious": []}
assert build_fallback_key_insight(malformed_neg) == ""

# 3k. Verbatim non-truncation of >220-char syn strings (and >300-char key_insight).
long_ki = "K" * 350
long_w = "W" * 280
long_h = ["H" * 260]
long_syn = {"key_insight": long_ki, "at_a_glance": {"working": long_w, "hindering": long_h}}
res_long = resolve_briefing(rich_agg, long_syn)
assert res_long["key_insight"] == long_ki and len(res_long["key_insight"]) == 350
assert res_long["at_a_glance"]["working"] == long_w and len(res_long["at_a_glance"]["working"]) == 280
assert res_long["at_a_glance"]["hindering"] == long_h and len(res_long["at_a_glance"]["hindering"][0]) == 260
doc_long = render_html(rich_agg, long_syn)
assert long_ki in doc_long and long_w in doc_long and long_h[0] in doc_long

# 3l. scope_warnings suppresses radar improvement; score_delta_pct preferred over area_delta_pct;
# P3 copy polish: <50% goal completion neutral fallback, invalid changepoint rate sentinel,
# singular PR catch pluralization, and facets -> reviewed sessions rewrite in routing reason.
radar_pref_agg = {
    "meta": {"total_sessions": 10, "top_level_sessions": 10, "days_active": 5},
    "session_health": {"cache_by_harness": {"claude": {"tokens_in": 1000, "cache_hit_pct": 80.0}}},
    "diff_from_prev": {
        "radar_diff": {
            "score_delta_pct": 9.2,
            "area_delta_pct": 6.4,
            "axes": {"reliability": {"delta": 0.05, "label": "Reliability"}},
        },
    },
}
w_pref = " ".join(build_fallback_at_a_glance(radar_pref_agg)["working"])
assert "+9.2%" in w_pref and "+6.4%" not in w_pref, w_pref

radar_zero_agg = {
    "meta": {"total_sessions": 10, "top_level_sessions": 10},
    "diff_from_prev": {"radar_diff": {"score_delta_pct": 0.0, "area_delta_pct": 6.4, "axes": {}}},
}
w_zero = " ".join(build_fallback_at_a_glance(radar_zero_agg)["working"])
assert "+6.4%" not in w_zero and "trajectory rose" not in w_zero, w_zero

radar_warn_agg = dict(
    radar_pref_agg,
    diff_from_prev=dict(radar_pref_agg["diff_from_prev"], scope_warnings=["Scope mode differs: prev=session vs curr=all"]),
)
w_warn = " ".join(build_fallback_at_a_glance(radar_warn_agg)["working"])
assert "trajectory rose" not in w_warn and "improved +" not in w_warn and "80.0%" in w_warn, w_warn

p3_agg = {
    "meta": {"total_sessions": 10, "top_level_sessions": 10, "days_active": 4, "harnesses": ["claude"]},
    "charts": {"outcomes": {"fully_achieved": 2, "not_achieved": 8}},
    "changepoints": {
        "hooks": {"verdict": "improved", "pre": {"hook_problems_per_session": "bad"}, "post": {"hook_problems_per_session": -0.2}},
    },
    "review_escapes": {"prs_reviewed": 3, "prs_with_real_escapes": 1, "real_p0": 0, "real_p1": 1, "real_p2": 0},
    "model_routing": {
        "sessions_analyzed": 10,
        "recommendations": [
            {"action": "ESCALATE", "target": "claude:fast (multi_file_impl)", "reason": "High failure rate across 8 facets (1 facet had regressions)."},
        ],
    },
}
fb_p3 = build_fallback_at_a_glance(p3_agg)
w_p3 = " ".join(fb_p3["working"])
h_p3 = " ".join(fb_p3["hindering"])
q_p3 = " ".join(fb_p3["quick_wins"])
assert "fully or mostly achieved" not in w_p3 and "goal completion" not in w_p3 and "Tracked 10 sessions across 1 harness over 4 active days." in w_p3, w_p3
assert "improved post-edit hook reliability." in w_p3 and "0.00" not in w_p3, w_p3
assert "(1 P1 catch)" in h_p3 and "catches" not in h_p3, h_p3
assert "8 reviewed sessions (1 reviewed session had regressions)." in q_p3 and "facet" not in q_p3.lower(), q_p3

# Valid 0.0 post hook problem rate still renders numeric reduction.
cp_zero_ok = {
    "meta": {"total_sessions": 5, "top_level_sessions": 5},
    "changepoints": {"hooks": {"verdict": "improved", "pre": {"hook_problems_per_session": 0.5}, "post": {"hook_problems_per_session": 0.0}}},
}
assert "from 0.50 to 0.00 per session." in " ".join(build_fallback_at_a_glance(cp_zero_ok)["working"])

# Write fixtures for CLI render and summary tests below.
json.dump(rich_agg, open(os.path.join(sys.argv[2], "rich-agg.json"), "w"))
json.dump({}, open(os.path.join(sys.argv[2], "empty-agg.json"), "w"))
json.dump({}, open(os.path.join(sys.argv[2], "empty-syn.json"), "w"))
open(os.path.join(sys.argv[2], "bad-syn.json"), "w").write("{not-valid-json")
open(os.path.join(sys.argv[2], "array-syn.json"), "w").write("[]")
PYEOF
then
	ok "deterministic 01 Summary fallbacks, syn precedence, scalar/malformed guards, scope warnings, and P3 copy polish hold"
else
	no "deterministic 01 Summary fallbacks, syn precedence, scalar/malformed guards, scope warnings, and P3 copy polish hold"
fi

# 4. CLI `debrief render` works without --synthesis, accepts {} synthesis, and fails closed on invalid inputs.
if bash "${DEBRIEF}" render --aggregate "${work}/rich-agg.json" --out "${work}/no-syn.html" --no-snapshot >/dev/null &&
	bash "${DEBRIEF}" render --aggregate "${work}/rich-agg.json" --synthesis "${work}/empty-syn.json" --out "${work}/empty-syn.html" --no-snapshot >/dev/null &&
	bash "${DEBRIEF}" render --aggregate "${work}/empty-agg.json" --out "${work}/empty-agg.html" --no-snapshot >/dev/null &&
	python3 -B - "${work}/no-syn.html" "${work}/empty-syn.html" "${work}/empty-agg.html" <<'PYEOF'
import re
import sys

no_syn_html = open(sys.argv[1], encoding="utf-8").read()
empty_syn_html = open(sys.argv[2], encoding="utf-8").read()
empty_agg_html = open(sys.argv[3], encoding="utf-8").read()

assert no_syn_html == empty_syn_html, "omitting --synthesis should match empty {} synthesis"
assert 'class="briefing-empty"' not in no_syn_html, "populated agg without --synthesis should fill all 4 cards"
assert 'class="briefing-insight"' in no_syn_html, "populated agg without --synthesis should render key insight"
assert "<script>alert(1)</script>" not in no_syn_html
assert "<img src=x onerror=alert(1)>" not in no_syn_html
m_sum = re.search(r'<section class="briefing" aria-label="Briefing">.*?</section>', no_syn_html, re.S)
assert m_sum, "missing briefing section"
brief_html = re.sub(r'<details class="agent-brief-card".*?</details>', '', m_sum.group(0), flags=re.S)
for tok in ("missing_path_probe", "unchecked_side_effects", "diff_from_prev", "facets"):
    assert tok not in brief_html.lower(), f"jargon {tok!r} leaked in CLI rendered summary"

assert '<div class="briefing-insight">' not in empty_agg_html
assert 'class="briefing-empty"' in empty_agg_html
PYEOF
then
	ok "CLI debrief render works without --synthesis, accepts {}, and renders empty agg cleanly"
else
	no "CLI debrief render works without --synthesis, accepts {}, and renders empty agg cleanly"
fi

if ! bash "${DEBRIEF}" render --aggregate "${work}/rich-agg.json" --synthesis "${work}/does-not-exist.json" --out "${work}/x1.html" --no-snapshot >/dev/null 2>&1 &&
	! bash "${DEBRIEF}" render --aggregate "${work}/rich-agg.json" --synthesis "${work}/bad-syn.json" --out "${work}/x2.html" --no-snapshot >/dev/null 2>&1 &&
	! bash "${DEBRIEF}" render --aggregate "${work}/rich-agg.json" --synthesis "${work}/array-syn.json" --out "${work}/x3.html" --no-snapshot >/dev/null 2>&1 &&
	! bash "${DEBRIEF}" render --aggregate "${work}/does-not-exist.json" --out "${work}/x4.html" --no-snapshot >/dev/null 2>&1 &&
	! bash "${DEBRIEF}" render --aggregate "${work}/bad-syn.json" --out "${work}/x5.html" --no-snapshot >/dev/null 2>&1 &&
	! bash "${DEBRIEF}" render --aggregate "${work}/array-syn.json" --out "${work}/x6.html" --no-snapshot >/dev/null 2>&1
then
	ok "CLI debrief render fails closed on missing, malformed, or non-object --synthesis and --aggregate"
else
	no "CLI debrief render fails closed on missing, malformed, or non-object --synthesis and --aggregate"
fi

# 5. CLI `debrief summary` supports omitted --synthesis and empty {} across text|markdown|json,
# and fails closed on invalid --synthesis or --aggregate.
if s_txt_no="$(bash "${DEBRIEF}" summary --aggregate "${work}/rich-agg.json" --format text)" &&
	s_txt_em="$(bash "${DEBRIEF}" summary --aggregate "${work}/rich-agg.json" --synthesis "${work}/empty-syn.json" --format text)" &&
	s_md_no="$(bash "${DEBRIEF}" summary --aggregate "${work}/rich-agg.json" --format markdown)" &&
	s_md_em="$(bash "${DEBRIEF}" summary --aggregate "${work}/rich-agg.json" --synthesis "${work}/empty-syn.json" --format markdown)" &&
	s_js_no="$(bash "${DEBRIEF}" summary --aggregate "${work}/rich-agg.json" --format json)" &&
	s_js_em="$(bash "${DEBRIEF}" summary --aggregate "${work}/rich-agg.json" --synthesis "${work}/empty-syn.json" --format json)" &&
	e_txt="$(bash "${DEBRIEF}" summary --aggregate "${work}/empty-agg.json" --format text)" &&
	e_md="$(bash "${DEBRIEF}" summary --aggregate "${work}/empty-agg.json" --synthesis "${work}/empty-syn.json" --format markdown)" &&
	e_js="$(bash "${DEBRIEF}" summary --aggregate "${work}/empty-agg.json" --synthesis "${work}/empty-syn.json" --format json)" &&
	python3 -B - "${s_txt_no}" "${s_txt_em}" "${s_md_no}" "${s_md_em}" "${s_js_no}" "${s_js_em}" "${e_txt}" "${e_md}" "${e_js}" <<'PYEOF'
import json
import sys

s_txt_no, s_txt_em, s_md_no, s_md_em, s_js_no, s_js_em, e_txt, e_md, e_js = sys.argv[1:10]
assert s_txt_no == s_txt_em and "KEY INSIGHT" in s_txt_no and "84%" in s_txt_no, s_txt_no
assert s_md_no == s_md_em and "## Key Insight" in s_md_no and "84%" in s_md_no, s_md_no
assert s_js_no == s_js_em
parsed_rich = json.loads(s_js_no)
assert parsed_rich["key_insight"] and "84%" in parsed_rich["key_insight"]
assert set(parsed_rich["at_a_glance"].keys()) == {"working", "hindering", "quick_wins", "ambitious"}

assert e_txt.startswith("====") and "KEY INSIGHT" not in e_txt, e_txt
assert e_md.startswith("# Debrief Workflow-Optimization Brief") and "## Key Insight" not in e_md, e_md
parsed_empty = json.loads(e_js)
assert parsed_empty["key_insight"] == "" and parsed_empty["at_a_glance"] == {}
PYEOF
then
	ok "CLI debrief summary handles omitted --synthesis and empty {} across text, markdown, and json"
else
	no "CLI debrief summary handles omitted --synthesis and empty {} across text, markdown, and json"
fi

if ! bash "${DEBRIEF}" summary --aggregate "${work}/rich-agg.json" --synthesis "${work}/does-not-exist.json" >/dev/null 2>&1 &&
	! bash "${DEBRIEF}" summary --aggregate "${work}/rich-agg.json" --synthesis "${work}/bad-syn.json" >/dev/null 2>&1 &&
	! bash "${DEBRIEF}" summary --aggregate "${work}/rich-agg.json" --synthesis "${work}/array-syn.json" >/dev/null 2>&1 &&
	! bash "${DEBRIEF}" summary --aggregate "${work}/does-not-exist.json" >/dev/null 2>&1 &&
	! bash "${DEBRIEF}" summary --aggregate "${work}/bad-syn.json" >/dev/null 2>&1 &&
	! bash "${DEBRIEF}" summary --aggregate "${work}/array-syn.json" >/dev/null 2>&1
then
	ok "CLI debrief summary fails closed on missing, malformed, or non-object --synthesis and --aggregate"
else
	no "CLI debrief summary fails closed on missing, malformed, or non-object --synthesis and --aggregate"
fi

echo "PASS test-debrief-report-polish: ${PASS} checks green, ${FAIL} failed"
[ "${FAIL}" -eq 0 ]
