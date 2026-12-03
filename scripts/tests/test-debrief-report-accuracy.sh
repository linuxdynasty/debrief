#!/usr/bin/env bash
# scripts/tests/test-debrief-report-accuracy.sh — Wave E2 regression suite:
#   1. Active-only hook coaching cards (historical stopped hooks stay in table/summary, never active tasks)
#   2. Deduplicated Agent Brief priority actions for explained guard hooks
#   3. Distinct goal-completion labels (Radar weighted outcome score vs Summary unweighted fully/mostly)
#   4. Explicit P0 severity reporting across briefing, summary, agent brief, and HTML review card
#   5. Impact-ranked hindering bullets & honest Key Insight (no guessed "fast-tier" on heuristic tier)
#   6. <24h rapid-rerun snapshot accountability guard (too_recent, unincremented carry_over_count)
#   7. Complete test-suite HOME / XDG_DATA_HOME isolation proof
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
LIB="${ROOT}/scripts/lib"
DEBRIEF="${ROOT}/scripts/debrief.sh"

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT
export DEBRIEF_DATA_DIR="${work}/data"
export XDG_DATA_HOME="${work}/xdg-data"
export XDG_CONFIG_HOME="${work}/xdg-config"
mkdir -p "${DEBRIEF_DATA_DIR}" "${XDG_DATA_HOME}" "${XDG_CONFIG_HOME}"

PASS=0
FAIL=0
ok() {
	PASS=$((PASS + 1))
	echo "ok - $1"
}
no() {
	FAIL=$((FAIL + 1))
	echo "FAIL - $1"
}

# 1. Active-only hook coaching cards & deduplicated Agent Brief guard actions.
if python3 -B - "${LIB}" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
from debrief_agent_brief import build_agent_brief
from debrief_coaching import build_coaching_playbook
from debrief_hook_report import build_hook_coaching_cards, build_hook_summary, render_hook_health_card

hist_hooks = [
    {"hook": "hist-broken.sh", "verdict": "broken", "failed": 25, "timed_out": 0, "blocked": 0,
     "retry_loops": 0, "sessions": 4, "first_seen": "2026-11-01", "last_seen": "2026-11-02",
     "last_failed": "2026-11-02", "failing": False, "ongoing": False, "top_reason": "missing_script"},
    {"hook": "hist-slow.sh", "verdict": "slow", "failed": 0, "timed_out": 8, "blocked": 0,
     "retry_loops": 0, "sessions": 3, "first_seen": "2026-11-01", "last_seen": "2026-11-02",
     "failing": None, "ongoing": False},
    {"hook": "hist-loop.sh", "verdict": "friction", "failed": 0, "timed_out": 0, "blocked": 12,
     "retry_loops": 3, "sessions": 2, "first_seen": "2026-11-01", "last_seen": "2026-11-02",
     "failing": None, "ongoing": False},
]
assert build_hook_coaching_cards(hist_hooks) == [], build_hook_coaching_cards(hist_hooks)
summ = " ".join(build_hook_summary(hist_hooks))
assert "None are still failing; the last failure was on 2026-11-02." in summ, summ
tbl = render_hook_health_card({"hook_health": {"hooks": hist_hooks, "summary": build_hook_summary(hist_hooks)}})
assert "hist-broken.sh" in tbl and "hist-slow.sh" in tbl and "hist-loop.sh" in tbl, tbl

active_hooks = [
    {"hook": "live-broken.sh", "verdict": "broken", "failed": 5, "timed_out": 0, "blocked": 0,
     "retry_loops": 0, "sessions": 2, "last_failed": "2026-11-29", "failing": True, "ongoing": True, "top_reason": "crashed"},
    {"hook": "legacy-broken.sh", "verdict": "broken", "failed": 4, "timed_out": 0, "blocked": 0,
     "retry_loops": 0, "sessions": 2, "failing": None, "ongoing": None, "top_reason": "crashed"},
    {"hook": "live-slow.sh", "verdict": "slow", "failed": 0, "timed_out": 4, "blocked": 0,
     "retry_loops": 0, "sessions": 2, "failing": None, "ongoing": True},
    {"hook": "live-loop.sh", "verdict": "friction", "failed": 0, "timed_out": 0, "blocked": 15,
     "retry_loops": 4, "sessions": 3, "failing": None, "ongoing": True},
]
active_cards = build_hook_coaching_cards(active_hooks)
titles = {c["title"] for c in active_cards}
assert titles == {
    "Repair hooks that are failing to run",
    "Break retry loops into guard hooks",
    "Speed up hooks that time out",
}, titles
repair_card = next(c for c in active_cards if c["title"] == "Repair hooks that are failing to run")
assert "live-broken.sh" in repair_card["evidence"] and "legacy-broken.sh" in repair_card["evidence"], repair_card

# Agent brief: historical stopped hooks yield zero hook_repair or agent_coaching repair tasks,
# and busy guard PreToolUse:Bash hook appears ONCE (no duplicate "Make PreToolUse:Bash hook fire less").
agg_guard = {
    "meta": {"total_sessions": 20, "top_level_sessions": 20, "facets_analyzed": 10, "days_active": 5},
    "by_harness": {"claude": {"sessions": 20, "errors": 5, "prompts": 40, "tool_calls": 200}},
    "charts": {"tool_error_categories": {}, "primary_friction_types": {}},
    "hook_health": {
        "hooks": hist_hooks,
        "summary": build_hook_summary(hist_hooks),
        "coaching_cards": build_hook_coaching_cards(hist_hooks),
        "explanations": [
            {
                "hook": "PreToolUse:Bash hook",
                "blocks": 42,
                "because": "PreToolUse:Bash hook blocked 42 actions.",
                "suggestions": ["Put skill in subagent briefs.", "Narrow matcher if unintended."],
            }
        ],
    },
}
agg_guard["coaching_playbook"] = build_coaching_playbook(agg_guard, {})
# Ensure coaching_playbook itself has the "Make PreToolUse:Bash hook fire less" card plus a distinct card.
assert any(c["title"] == "Make PreToolUse:Bash hook fire less" for c in agg_guard["coaching_playbook"]["for_agents"])
agg_guard["coaching_playbook"]["for_agents"].append(
    {"title": "Keep distinct coaching card", "evidence": "e", "action": "do something distinct"}
)
brief = build_agent_brief(agg_guard)
actions = brief["priority_actions"]
assert not any(a["kind"] == "hook_repair" for a in actions), actions
assert not any("Repair hooks" in a["target"] for a in actions), actions
bash_actions = [a for a in actions if "PreToolUse:Bash hook" in a["target"]]
assert len(bash_actions) == 1 and bash_actions[0]["kind"] == "guard_upstream_fix", bash_actions
assert not any(a["kind"] == "agent_coaching" and a["target"] == "Make PreToolUse:Bash hook fire less" for a in actions), actions
assert any(a["kind"] == "agent_coaching" and a["target"] == "Keep distinct coaching card" for a in actions), actions
PY
then
	ok "active-only hook coaching cards gate stopped hooks and Agent Brief deduplicates explained guard actions"
else
	no "active-only hook coaching cards and Agent Brief dedup"
fi

# 2. Distinct goal-completion labels (Radar weighted outcome score vs Summary unweighted fully/mostly).
if python3 -B - "${LIB}" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
from debrief_briefing import build_fallback_at_a_glance, build_fallback_key_insight
from debrief_radar import compute_radar_profile, render_radar_card

agg = {
    "meta": {"total_sessions": 300, "top_level_sessions": 300, "facets_analyzed": 293, "days_active": 14},
    "by_harness": {"claude": {"sessions": 300, "errors": 60, "prompts": 600, "tool_calls": 3000}},
    "charts": {
        "outcomes": {
            "fully_achieved": 177,
            "mostly_achieved": 100,
            "partially_achieved": 10,
            "not_achieved": 1,
            "unclear": 5,
        }
    },
}
prof = compute_radar_profile(agg)
q_raw = prof["axes"]["quality"]["raw"]
assert q_raw == "85.3% weighted outcome score (293 reviewed)", q_raw
assert "goal completion" not in q_raw.lower()
radar_html = render_radar_card(agg)
assert "85.3% weighted outcome score (293 reviewed)" in radar_html
assert "goal completion" not in radar_html.lower()

fb = build_fallback_at_a_glance(agg)
w_txt = " ".join(fb["working"])
assert "95% of 293 reviewed sessions (277) fully or mostly achieved their goal." in w_txt, w_txt
assert "goal completion" not in w_txt.lower()
ki = build_fallback_key_insight(agg, fallback_glance=fb)
assert "95% fully or mostly achieved their goal." in ki, ki
assert "goal completion" not in ki.lower()
PY
then
	ok "Radar weighted outcome score (85.3%) and Summary unweighted fully/mostly (95%) use distinct non-colliding labels"
else
	no "distinct goal-completion labels"
fi

# 3. Explicit P0 severity reporting across briefing, summary, agent brief, and HTML review card.
if python3 -B - "${LIB}" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
from debrief_agent_brief import build_agent_brief, format_agent_brief_markdown
from debrief_briefing import build_fallback_at_a_glance
from debrief_render_reviews import render_review_escapes_card
from debrief_summary import format_terminal_summary

agg_p0 = {
    "meta": {"from": "2026-11-01", "to": "2026-11-30", "total_sessions": 50, "top_level_sessions": 50, "days_active": 10},
    "by_harness": {"claude": {"sessions": 50, "errors": 10, "prompts": 100, "tool_calls": 500}},
    "charts": {},
    "review_escapes": {
        "prs_reviewed": 43,
        "prs_with_real_escapes": 28,
        "escape_rate_pct": 65.1,
        "real_p0": 1,
        "real_p1": 4,
        "real_p2": 59,
        "timing_noise_p1": 2,
        "prs_multi_round": 10,
        "prs_with_repeat_p1": 1,
        "repeat_p1_rate_pct": 10.0,
        "threads_total": 80,
        "threads_unanswered": 12,
        "unanswered_pct": 15.0,
        "threads_unresolved_on_merged": 2,
        "joined_prs": 12,
        "by_reviewer_source": {"reviewd": 64},
        "by_category": [
            {"category": "security-auth", "p0": 1, "p1": 0, "p2": 1, "repeat": 0, "prs": [101, 102], "hint": "enforce authz tests"},
            {"category": "edge-cases", "p0": 0, "p1": 4, "p2": 58, "repeat": 1, "prs": [103], "hint": "cover nil inputs"},
        ],
        "per_skill": {
            "auth-guard": {"prs": 1, "real_p0": 1, "real_p1": 0, "real_p2": 0, "top_categories": {"security-auth": 1}},
        },
    },
}

# Positive P0 leg across all 4 consumers
h_p0 = " ".join(build_fallback_at_a_glance(agg_p0)["hindering"])
assert "1 P0, 4 P1, 59 P2 catches" in h_p0, h_p0

term_p0 = format_terminal_summary(agg_p0)
assert "1 real P0, 4 real P1, 59 real P2" in term_p0, term_p0
assert "security-auth(1P0/0P1/1P2)" in term_p0, term_p0
assert "edge-cases(4P1/58P2)" in term_p0, term_p0

brief_p0 = build_agent_brief(agg_p0)
rb = brief_p0["review_escapes"]
assert rb["real_p0"] == 1 and rb["real_p1"] == 4 and rb["real_p2"] == 59, rb
assert rb["top_classes"][0]["p0"] == 1 and rb["top_classes"][0]["p1"] == 0, rb["top_classes"]
assert any("1 P0 / 0 P1 / 1 P2" in a["evidence"] for a in brief_p0["priority_actions"]), brief_p0["priority_actions"]
md_p0 = format_agent_brief_markdown(agg_p0)
assert "1 real P0, 4 real P1, 59 real P2" in md_p0, md_p0
assert "`security-auth` (1 P0 / 0 P1 / 1 P2)" in md_p0, md_p0
assert "`edge-cases` (4 P1 / 58 P2)" in md_p0, md_p0

card_p0 = render_review_escapes_card(agg_p0)
assert "1 P0 / 4 P1 / 59 P2" in card_p0, card_p0
assert "Critical (P0)" in card_p0 and "Blocker (P1)" in card_p0, card_p0
assert "Escaped P0" in card_p0 and "auth-guard" in card_p0, card_p0

# Negative zero-P0 leg: stays concise with zero P0 clutter
agg_no_p0 = {
    **agg_p0,
    "review_escapes": {
        **agg_p0["review_escapes"],
        "real_p0": 0,
        "by_category": [{"category": "edge-cases", "p0": 0, "p1": 4, "p2": 59, "repeat": 1, "prs": [103], "hint": "cover nil inputs"}],
        "per_skill": {"core-skill": {"prs": 2, "real_p0": 0, "real_p1": 4, "real_p2": 10, "top_categories": {"edge-cases": 4}}},
    },
}
h_no = " ".join(build_fallback_at_a_glance(agg_no_p0)["hindering"])
assert "4 P1, 59 P2 catches" in h_no and "P0" not in h_no, h_no
term_no = format_terminal_summary(agg_no_p0)
assert "4 real P1, 59 real P2" in term_no and "P0" not in term_no, term_no
brief_no = build_agent_brief(agg_no_p0)
assert brief_no["review_escapes"]["real_p0"] == 0 and brief_no["review_escapes"]["real_p1"] == 4
md_no = format_agent_brief_markdown(agg_no_p0)
assert "4 real P1, 59 real P2" in md_no and "P0" not in md_no, md_no
card_no = render_review_escapes_card(agg_no_p0)
assert "4 P1 / 59 P2" in card_no and "Critical (P0)" not in card_no and "Escaped P0" not in card_no, card_no
PY
then
	ok "explicit P0 reporting works across briefing, summary, agent brief, and HTML review card (and stays clean when P0=0)"
else
	no "explicit P0 severity reporting"
fi

# 4. Impact-ranked hindering bullets & honest Key Insight (heuristic vs override tier).
if python3 -B - "${LIB}" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
from debrief_briefing import build_fallback_at_a_glance, build_fallback_key_insight

base_agg = {
    "meta": {"total_sessions": 700, "top_level_sessions": 700, "facets_analyzed": 293, "days_active": 30},
    "by_harness": {"claude": {"sessions": 700, "errors": 400}},
    "charts": {
        "outcomes": {"fully_achieved": 177, "mostly_achieved": 100, "partially_achieved": 10, "not_achieved": 1, "unclear": 5},
        "primary_friction_types": {"tool_failure": 620},
    },
    "model_routing": {
        "sessions_analyzed": 100,
        "unchecked_side_effects_count": 1,
        "recommendations": [
            {"action": "ADD_CHECK", "target": "claude:haiku (irreversible_side_effect)", "tier_source": "heuristic", "suggestion": "Add check."},
        ],
    },
    "review_escapes": {
        "prs_reviewed": 43, "prs_with_real_escapes": 28, "real_p0": 1, "real_p1": 4, "real_p2": 59,
    },
}

fb = build_fallback_at_a_glance(base_agg)
hind = fb["hindering"]
assert len(hind) == 3, hind
assert hind[0].startswith("Post-push PR review caught real issues on 28 of 43 PRs (1 P0, 4 P1, 59 P2 catches)."), hind
assert "620 occurrences" in hind[1], hind
assert hind[2] == "1 session ran irreversible side effects without passing verification checks or a stronger-tier gate.", hind
assert "fast-tier" not in " ".join(hind), hind

ki = build_fallback_key_insight(base_agg, fallback_glance=fb)
assert "28 of 43 PRs (1 P0, 4 P1, 59 P2 catches)" in ki and "fast-tier" not in ki, ki

# Without PR escapes, 620-occurrence friction still beats 1 heuristic unchecked session.
no_rev = {**base_agg, "review_escapes": {}}
fb_nr = build_fallback_at_a_glance(no_rev)
assert "620 occurrences" in fb_nr["hindering"][0], fb_nr["hindering"]
assert "1 session ran irreversible side effects" in fb_nr["hindering"][1], fb_nr["hindering"]

# Explicit tier_source="override" keeps "fast-tier" label and promotes to priority 2 (above PR escapes, below active hooks).
ov_agg = {
    **base_agg,
    "model_routing": {
        "sessions_analyzed": 100,
        "unchecked_side_effects_count": 1,
        "recommendations": [
            {"action": "ADD_CHECK", "target": "claude:haiku (irreversible_side_effect)", "tier_source": "override", "suggestion": "Add check."},
        ],
    },
}
fb_ov = build_fallback_at_a_glance(ov_agg)
assert fb_ov["hindering"][0].startswith("1 fast-tier session ran irreversible side effects"), fb_ov["hindering"]

# Fallback to unchecked_side_effects when ADD_CHECK recommendations list is empty.
ov_fb_agg = {
    **base_agg,
    "model_routing": {
        "sessions_analyzed": 100,
        "unchecked_side_effects_count": 1,
        "unchecked_side_effects": [{"session_id": "s1", "tier_source": "override"}],
        "recommendations": [],
    },
}
fb_ov_fb = build_fallback_at_a_glance(ov_fb_agg)
assert fb_ov_fb["hindering"][0].startswith("1 fast-tier session ran irreversible side effects"), fb_ov_fb["hindering"]

# Active failing hook outranks even explicit override (priority 1).
hk_agg = {
    **ov_agg,
    "hook_health": {
        "hooks": [{"hook": "broken-now.sh", "verdict": "broken", "failed": 9, "failing": True, "ongoing": True}]
    },
}
fb_hk = build_fallback_at_a_glance(hk_agg)
assert fb_hk["hindering"][0].startswith("1 active hook issue: broken-now.sh"), fb_hk["hindering"]
assert fb_hk["hindering"][1].startswith("1 fast-tier session ran irreversible side effects"), fb_hk["hindering"]
PY
then
	ok "hindering bullets rank by impact and omit guessed fast-tier label unless explicitly overridden"
else
	no "impact-ranked hindering bullets & honest Key Insight"
fi

# 5. <24h rapid-rerun snapshot accountability guard vs >=24h carry-over.
if python3 -B - "${LIB}" <<'PY'
import json, sys
sys.path.insert(0, sys.argv[1])
from debrief_briefing import build_fallback_at_a_glance
from debrief_diff import diff_snapshots
from debrief_radar import render_diff_accountability_card
from debrief_summary import format_terminal_summary

def make_snap(sid, recorded_at, carry=0):
    return {
        "snapshot_id": sid,
        "recorded_at": recorded_at,
        "scope": {"mode": "rolling_days", "harnesses": ["claude"], "project": None},
        "repo_heads": {},
        "kpis": {"total_sessions": 10, "top_level_sessions": 10, "errors_per_session": 2.0},
        "radar": {"axes": {}},
        "skill_metrics": {"sk-a": {"mined_loads": 10, "errors_per_session": 2.0, "skill_sha": "aaa111"}},
        "recommendations": [
            {
                "rec_id": "rec_1",
                "kind": "skill_lifecycle",
                "action": "modify",
                "target": "sk-a",
                "target_sha": "aaa111",
                "target_metric": {"name": "errors_per_session", "baseline": 2.0, "direction": "min", "skill": "sk-a"},
                "summary": "Reduce errors in sk-a.",
                "first_seen_at": "2026-11-20T00:00:00+00:00",
                "carry_over_count": carry,
            }
        ],
    }

# 2h apart -> short_interval=True, status=too_recent, carry_over_count preserved (not incremented), carry-over nag suppressed.
s_prev = make_snap("snap-1", "2026-11-28T10:00:00+00:00", carry=1)
s_2h = make_snap("snap-2h", "2026-11-28T12:00:00+00:00", carry=1)
d_2h = diff_snapshots(s_prev, s_2h)
assert d_2h["elapsed_hours"] == 2.0 and d_2h["short_interval"] is True, d_2h
assert d_2h["scope_warnings"] == [], d_2h["scope_warnings"]
assert "2.0h ago" in d_2h["freshness_note"], d_2h["freshness_note"]
assert d_2h["accountability"][0]["status"] == "too_recent", d_2h["accountability"]
assert d_2h["accountability"][0]["carry_over_count"] == 1, d_2h["accountability"]
assert d_2h["accountability_counts"] == {"too_recent": 1}, d_2h["accountability_counts"]

fb_2h = build_fallback_at_a_glance({"meta": {"total_sessions": 10}, "diff_from_prev": d_2h})
assert not any("carried-over" in b for b in fb_2h["ambitious"]), fb_2h["ambitious"]

card_2h = render_diff_accountability_card({"diff_from_prev": d_2h})
assert "No change yet" in card_2h and "2.0h ago" in card_2h, card_2h

sum_2h = format_terminal_summary({"meta": {"total_sessions": 10}, "diff_from_prev": d_2h})
assert "1 no change yet" in sum_2h, sum_2h

# 48h apart -> short_interval=False, status=not_done, carry_over_count incremented, carry-over nag shown.
s_48h = make_snap("snap-48h", "2026-11-30T10:00:00+00:00", carry=1)
d_48h = diff_snapshots(s_prev, s_48h)
assert d_48h["elapsed_hours"] == 48.0 and d_48h["short_interval"] is False, d_48h
assert d_48h["freshness_note"] == "", d_48h["freshness_note"]
assert d_48h["accountability"][0]["status"] == "not_done", d_48h["accountability"]
assert d_48h["accountability"][0]["carry_over_count"] == 2, d_48h["accountability"]
assert d_48h["accountability_counts"] == {"not_done": 1}, d_48h["accountability_counts"]

fb_48h = build_fallback_at_a_glance({"meta": {"total_sessions": 10}, "diff_from_prev": d_48h})
assert any("Close out 1 carried-over prior recommendation" in b for b in fb_48h["ambitious"]), fb_48h["ambitious"]

sum_48h = format_terminal_summary({"meta": {"total_sessions": 10}, "diff_from_prev": d_48h})
assert "too recent" not in sum_48h, sum_48h

# Negative clock skew (-2h): short_interval=False, freshness_note empty, status=not_done.
s_neg2h = make_snap("snap-neg2h", "2026-11-28T08:00:00+00:00", carry=1)
d_neg2h = diff_snapshots(s_prev, s_neg2h)
assert d_neg2h["elapsed_hours"] == -2.0 and d_neg2h["short_interval"] is False, d_neg2h
assert d_neg2h["freshness_note"] == "", d_neg2h["freshness_note"]
assert d_neg2h["accountability"][0]["status"] == "not_done", d_neg2h["accountability"]

# Sub-3-minute negative clock skew (-60s): normalized away from -0.0, short_interval=False, status=not_done.
s_neg60s = make_snap("snap-neg60s", "2026-11-28T09:59:00+00:00", carry=1)
d_neg60s = diff_snapshots(s_prev, s_neg60s)
assert d_neg60s["elapsed_hours"] == 0.0 and d_neg60s["short_interval"] is False, d_neg60s
assert d_neg60s["freshness_note"] == "", d_neg60s["freshness_note"]
assert d_neg60s["accountability"][0]["status"] == "not_done", d_neg60s
assert "-0.0" not in json.dumps(d_neg60s), json.dumps(d_neg60s)

# Sub-second clock jitter (-0.5s): clamped to 0.0 -> short_interval=True, status=too_recent, carry_over_count preserved.
s_jitter = make_snap("snap-jitter", "2026-11-28T09:59:59.500000+00:00", carry=1)
d_jitter = diff_snapshots(s_prev, s_jitter)
assert d_jitter["elapsed_hours"] == 0.0 and d_jitter["short_interval"] is True, d_jitter
assert d_jitter["accountability"][0]["status"] == "too_recent" and d_jitter["accountability"][0]["carry_over_count"] == 1, d_jitter

# 23.96h rounding-boundary safety: raw_elapsed < 24.0 stays too_recent even though round(23.96, 1) == 24.0.
s_2396 = make_snap("snap-2396", "2026-11-29T09:57:36+00:00", carry=1)
d_2396 = diff_snapshots(s_prev, s_2396)
assert d_2396["short_interval"] is True and d_2396["accountability"][0]["status"] == "too_recent", d_2396
assert d_2396["accountability"][0]["carry_over_count"] == 1, d_2396
assert "23.9h ago (<24h)" in d_2396["freshness_note"], d_2396["freshness_note"]

# Exact 24.0h boundary transitions cleanly to not_done.
s_2400 = make_snap("snap-2400", "2026-11-29T10:00:00+00:00", carry=1)
d_2400 = diff_snapshots(s_prev, s_2400)
assert d_2400["short_interval"] is False and d_2400["accountability"][0]["status"] == "not_done", d_2400
assert d_2400["accountability"][0]["carry_over_count"] == 2, d_2400

# Missing timestamps (legacy snapshots) -> elapsed_hours=None, short_interval=False, still marks not_done.
s_no_ts_1 = {**s_prev, "recorded_at": None}
s_no_ts_2 = {**s_2h, "recorded_at": None}
d_legacy = diff_snapshots(s_no_ts_1, s_no_ts_2)
assert d_legacy["elapsed_hours"] is None and d_legacy["short_interval"] is False, d_legacy
assert d_legacy["accountability"][0]["status"] == "not_done", d_legacy["accountability"]
PY
then
	ok "<24h snapshot diff marks unchanged recs too_recent without incrementing carry_over_count while >=24h marks not_done"
else
	no "<24h snapshot accountability guard"
fi

# 6. Isolation proof: running test-debrief-token-accounting.sh and debrief render writes zero files to sentinel HOME/XDG.
SENTINEL_HOME="${work}/sentinel-home"
SENTINEL_XDG="${work}/sentinel-xdg"
ISO_DATA="${work}/iso-data"
mkdir -p "${SENTINEL_HOME}" "${SENTINEL_XDG}" "${ISO_DATA}"
printf '{"meta":{"total_sessions":1},"by_harness":{"claude":{"sessions":1}}}\n' >"${work}/mini-agg.json"
if env -u DEBRIEF_DATA_DIR HOME="${SENTINEL_HOME}" XDG_DATA_HOME="${SENTINEL_XDG}" \
	bash "${ROOT}/scripts/tests/test-debrief-token-accounting.sh" >/dev/null &&
	HOME="${SENTINEL_HOME}" XDG_DATA_HOME="${SENTINEL_XDG}" DEBRIEF_DATA_DIR="${ISO_DATA}" \
		bash "${DEBRIEF}" render --aggregate "${work}/mini-agg.json" --out "${work}/mini.html" >/dev/null &&
	python3 -B - "${SENTINEL_HOME}" "${SENTINEL_XDG}" "${ISO_DATA}" <<'PY'
import os, sys
s_home, s_xdg, iso_data = sys.argv[1], sys.argv[2], sys.argv[3]
home_files = [os.path.join(r, f) for r, _, fs in os.walk(s_home) for f in fs]
xdg_files = [os.path.join(r, f) for r, _, fs in os.walk(s_xdg) for f in fs]
assert not home_files, f"leaked files into sentinel HOME: {home_files}"
assert not xdg_files, f"leaked files into sentinel XDG_DATA_HOME: {xdg_files}"
assert os.path.isfile(os.path.join(iso_data, "debrief-reports", "snapshots", "latest-snapshot.json")), "isolated DEBRIEF_DATA_DIR should receive snapshot"
PY
then
	ok "test-debrief-token-accounting.sh and isolated debrief render write zero files into sentinel HOME/XDG_DATA_HOME"
else
	no "HOME / XDG_DATA_HOME isolation proof"
fi

# 7. Fact-check fixes #1, #2, #4, #6: occurrences unit, stopped compaction hooks, healthy vs guarding, top_slow consistency.
if python3 -B - "${LIB}" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
from debrief_agent_brief import build_agent_brief
from debrief_briefing import build_fallback_at_a_glance
from debrief_hook_health import aggregate_hook_health
from debrief_hook_report import render_hook_health_card
from debrief_render_skills import render_friction_cards

# Fix #1: primary_friction_types uses "occurrences", never "sessions", in both briefing and friction cards.
agg_f1 = {
    "meta": {"total_sessions": 293, "facets_analyzed": 293},
    "charts": {"primary_friction_types": {"tool_failure": 620, "wrong_approach": 1}},
}
fb_f1 = build_fallback_at_a_glance(agg_f1)
assert "620 occurrences" in " ".join(fb_f1["hindering"]), fb_f1["hindering"]
assert "620 sessions" not in " ".join(fb_f1["hindering"]), fb_f1["hindering"]
_, cards_html = render_friction_cards(agg_f1, {})
assert "(620 occurrences)" in cards_html and "(620 sessions)" not in cards_html, cards_html

agg_f1_one = {
    "meta": {"total_sessions": 10, "facets_analyzed": 10},
    "charts": {"primary_friction_types": {"tool_failure": 1}},
}
assert "(1 occurrence)" in " ".join(build_fallback_at_a_glance(agg_f1_one)["hindering"])

# Fix #2, #4, #6: compaction failing_hooks excludes stopped/resolved, ok-only -> healthy (not guarding),
# broken/slow wording is exact, and agent brief top_slow excludes resolved & <SLOW_MIN hooks.
D01, D05, D15 = 1793491200.0, 1793836800.0, 1794700800.0
hh = aggregate_hook_health([
    {
        "first_epoch": D01, "last_epoch": D01,
        "hook_health": {
            "failed": {"old-compact.sh": 4, "res-compact.sh": 4},
            "timed_out": {"res-slow.sh": 12},
            "compactions": 2,
            "events": {"old-compact.sh": {"PreCompact": 4}, "res-compact.sh": {"PreCompact": 4}},
        },
    },
    {
        "first_epoch": D05, "last_epoch": D05,
        "hook_health": {
            "ok": {"res-compact.sh": 6, "res-slow.sh": 6, "ok-only.sh": 25},
        },
    },
    {
        "first_epoch": D15, "last_epoch": D15,
        "hook_health": {
            "failed": {"live-compact.sh": 4, "low-rate-flaky.sh": 4},
            "ok": {"low-rate-flaky.sh": 196, "ok-only.sh": 10},
            "timed_out": {"live-slow.sh": 5, "minor-slow.sh": 2},
            "blocked": {"real-guard.sh": 14},
            "compactions": 1,
            "events": {"live-compact.sh": {"PreCompact": 4}},
        },
    },
])
rows = {r["hook"]: r for r in hh["hooks"]}

# Fix #2: only live-compact.sh is in compaction.failing_hooks (old-compact.sh has failing=False, res-compact.sh is resolved).
assert rows["old-compact.sh"]["failing"] is False, rows["old-compact.sh"]
assert rows["res-compact.sh"]["verdict"] == "resolved_historical", rows["res-compact.sh"]
assert rows["live-compact.sh"]["failing"] is True, rows["live-compact.sh"]
assert hh["compaction"]["failing_hooks"] == ["live-compact.sh"], hh["compaction"]

# Untimed compaction failure (failing is None, not resolved) still surfaces.
hh_untimed = aggregate_hook_health([{"hook_health": {"failed": {"untimed-compact.sh": 2}, "compactions": 1, "events": {"untimed-compact.sh": {"PreCompact": 2}}}}])
assert hh_untimed["compaction"]["failing_hooks"] == ["untimed-compact.sh"], hh_untimed["compaction"]

# Fix #4: ok-only hook gets verdict="healthy" (NEVER "guarding") and is excluded from guarding summary/briefing.
assert rows["ok-only.sh"]["verdict"] == "healthy" and rows["ok-only.sh"]["blocked"] == 0, rows["ok-only.sh"]
assert rows["real-guard.sh"]["verdict"] == "guarding" and rows["real-guard.sh"]["blocked"] == 14, rows["real-guard.sh"]
summ_txt = " ".join(hh["summary"])
assert "1 hook only blocked actions and agents complied (14 blocks)" in summ_txt, summ_txt
card_html = render_hook_health_card({"hook_health": hh})
assert ">HEALTHY</span>" in card_html and ">GUARDING</span>" in card_html, card_html

# Fix #6: broken wording avoids undercounting flaky 3+-failure hooks; slow wording says unresolved;
# brief top_slow excludes res-slow.sh (12 resolved) and minor-slow.sh (2 < SLOW_MIN).
assert rows["low-rate-flaky.sh"]["verdict"] == "flaky" and rows["low-rate-flaky.sh"]["failed"] == 4, rows["low-rate-flaky.sh"]
assert "broken hooks exceeded the failure threshold" in summ_txt, summ_txt
assert "1 unresolved hook timed out 3+ times (5 timeouts): live-slow.sh" in summ_txt, summ_txt

agg_hk = {"meta": {"total_sessions": 3}, "by_harness": {"claude": {"sessions": 3}}, "hook_health": hh}
brief = build_agent_brief(agg_hk, {})
hb = brief["hook_health"]
assert hb["compaction_failing_hooks"] == ["live-compact.sh"], hb
assert hb["top_slow"] == [{"hook": "live-slow.sh", "timed_out": 5}], hb
assert sum(x["timed_out"] for x in hb["top_slow"]) <= 5, hb

fb_hk = build_fallback_at_a_glance(agg_hk)
assert any("live-compact.sh" in b and "old-compact.sh" not in b and "res-compact.sh" not in b for b in fb_hk["ambitious"]), fb_hk["ambitious"]
assert any("1 guard hook working as intended (14 blocks" in b for b in fb_hk["working"]), fb_hk["working"]
PY
then
	ok "fact-check fixes #1/#2/#4/#6: occurrences unit, active compaction hooks, healthy vs guarding, and top_slow consistency"
else
	no "fact-check fixes #1/#2/#4/#6"
fi

# 8. Fact-check fixes #3, #5, #8: P0 review escapes, honest unattributed wording, and low-median outlier/edit suppression.
if python3 -B - "${LIB}" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
from debrief_agent_brief import build_agent_brief
from debrief_insights import build_skill_recommendations

rev_p0 = {
    "prs_reviewed": 10,
    "prs_with_real_escapes": 3,
    "real_p0": 1, "real_p1": 0, "real_p2": 1,
    "by_category": [
        {"category": "sql-safety", "p0": 1, "p1": 0, "p2": 1, "prs": [101, 102], "hint": "check parameterized queries"},
        {"category": "types", "p0": 0, "p1": 1, "p2": 1, "prs": [103], "hint": "run typecheck"},
        {"category": "docs", "p0": 0, "p1": 0, "p2": 2, "prs": [104], "hint": "lint docs"},
    ],
}
recs = build_skill_recommendations(
    skill_table=[
        # Fix #8 suppressed cases (real-world postgres/concurrency/performance patterns: med < 1.0, affected < 35%)
        {"skill": "postgres-rigor", "mined_loads": 231, "error_rate_per_session": 3.1,
         "median_errors_per_session": 0.33, "affected_error_sessions": 59, "max_session_error_share_pct": 18.0},
        {"skill": "concurrency-deadlock-rigor", "mined_loads": 167, "error_rate_per_session": 2.8,
         "median_errors_per_session": 0.50, "affected_error_sessions": 40, "max_session_error_share_pct": 21.0},
        {"skill": "performance-rigor", "mined_loads": 126, "error_rate_per_session": 2.4,
         "median_errors_per_session": 0.23, "affected_error_sessions": 29, "max_session_error_share_pct": 15.0},
        # Fix #8 positive widespread case A: high median + widespread -> MUST fire MODIFY
        {"skill": "genuinely-buggy", "mined_loads": 10, "error_rate_per_session": 3.2,
         "median_errors_per_session": 3.0, "affected_error_sessions": 7, "max_session_error_share_pct": 20.0},
        # Fix #8 positive widespread case B: med 0.8 < 1.0, affected 4/10 = 40% >= 35%, max_share=25% -> MUST fire MODIFY,
        # and because top 2 displayed evidence_failures are 100%-recovered Edit Failed, MUST NOT suggest read-before-edit!
        {"skill": "low-med-widespread", "mined_loads": 10, "error_rate_per_session": 2.5,
         "median_errors_per_session": 0.8, "affected_error_sessions": 4, "max_session_error_share_pct": 25.0},
    ],
    repos=[],
    skill_sizes={},
    unattributed_reasons={"redirect_goal": 14},
    review_escapes=rev_p0,
    failure_evidence={
        "by_skill": {
            "genuinely-buggy": [
                {"tool": "bash", "category": "Timeout", "command": "go test ./...", "reason": "timed out", "count": 9, "recovered": 1},
            ],
            "low-med-widespread": [
                {"tool": "edit_file", "category": "Edit Failed", "command": "edit_file", "reason": "no exact match", "count": 5, "recovered": 5},
                {"tool": "edit_file", "category": "Edit Failed", "command": "edit_file", "reason": "stale snippet", "count": 3, "recovered": 3},
                {"tool": "bash", "category": "Command Failed", "command": "make check", "reason": "exit 1", "count": 3, "recovered": 3},
            ],
        },
        "by_skill_totals": {
            "low-med-widespread": {"total": 11, "recovered_edit": 8},  # 72.7% < 80% so not suppressed by is_recovered_edit_only
        },
    },
)
by_tgt = {r["target"]: r for r in recs}

# Fix #3: skill_recommendations explicitly includes P0 when p0 > 0, and agent brief assigns P0 priority!
assert "pre-push guard (sql-safety)" in by_tgt, by_tgt
assert "2 post-push review catch(es) in 'sql-safety' (1 P0, 0 P1, 1 P2; PRs #101, #102)." == by_tgt["pre-push guard (sql-safety)"]["reason"], by_tgt["pre-push guard (sql-safety)"]
assert "(1 P1, 1 P2; PRs #103)" in by_tgt["pre-push guard (types)"]["reason"], by_tgt["pre-push guard (types)"]

brief = build_agent_brief({"meta": {"total_sessions": 10}, "review_escapes": rev_p0}, {})
rev_acts = {a["target"]: a for a in brief["priority_actions"] if a["kind"] == "review_escape_guard"}
assert rev_acts["pre-push check (sql-safety)"]["priority"] == "P0", rev_acts
assert rev_acts["pre-push check (types)"]["priority"] == "P1", rev_acts
assert rev_acts["pre-push check (docs)"]["priority"] == "P2", rev_acts
assert brief["priority_actions"][0]["priority"] == "P0", brief["priority_actions"]

# Fix #5: unattributed redirects say "without an active skill (in skill-free sessions or before any skill loaded)".
redir_rec = by_tgt["guardrail rule / skill for unattributed goal-redirects"]
assert "occurred without an active skill (in skill-free sessions or before any skill loaded)" in redir_rec["reason"], redir_rec
assert "zero skills loaded" not in redir_rec["reason"], redir_rec

recs_dbg = build_skill_recommendations([], [], {}, {"debugging": 18})
dbg_rec = next(r for r in recs_dbg if r["target"] == "debugging playbook for unattributed sessions")
assert "occurred without an active skill (in skill-free sessions or before any skill loaded)" in dbg_rec["reason"], dbg_rec

# Fix #8: suppressed low-median/low-share skills vs firing widespread skills + no read-before-edit on 100%-recovered low-median.
for suppressed in ("postgres-rigor", "concurrency-deadlock-rigor", "performance-rigor"):
    assert suppressed not in by_tgt, f"{suppressed} must be suppressed: {by_tgt[suppressed]}"
assert "genuinely-buggy" in by_tgt and "asynchronously" in by_tgt["genuinely-buggy"]["suggestion"], by_tgt["genuinely-buggy"]
assert "low-med-widespread" in by_tgt, by_tgt
assert "read-before-edit" not in by_tgt["low-med-widespread"]["suggestion"].lower(), by_tgt["low-med-widespread"]
PY
then
	ok "fact-check fixes #3/#5/#8: P0 priority/counts, unattributed redirect wording, and low-median outlier/edit guards"
else
	no "fact-check fixes #3/#5/#8"
fi

# 9. Fact-check fixes #7, #9, #10: Simpson's paradox in changepoints.hooks, ADD_CHECK isolation, zero facets jargon, dict error humanization.
if python3 -B - "${LIB}" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
from debrief_changepoints import compute_changepoint_impact
from debrief_evidence import sanitize_error_reason
from debrief_radar import RADAR_AXES, compute_radar_profile, render_radar_card
from debrief_routing_scorecard import compute_routing_scorecard

# Fix #7: Simpson's paradox in changepoints.hooks.
T_ED = 1795000000.0
T_PRE = T_ED - 86400
T_POST = T_ED + 86400
cp_in = {"skills": {}, "hooks": {"edited_epoch": T_ED, "edited_at": "2026-11-19T00:00:00Z", "edited_sha": "abc1234"}}

# Case 7a: pre has muse+claude with hook failures (0 pre agy), post has 6 agy sessions (0 problems) -> insufficient_baseline!
metas_7a = [
    {"id": f"m{i}", "harness": "muse", "first_epoch": T_PRE, "hook_health": {"failed": {"h.sh": 4}}} for i in range(8)
] + [
    {"id": f"c{i}", "harness": "claude", "first_epoch": T_PRE, "hook_health": {"failed": {"h.sh": 2}}} for i in range(6)
] + [
    {"id": f"a{i}", "harness": "agy", "first_epoch": T_POST} for i in range(6)
]
res_7a = compute_changepoint_impact(metas_7a, [], {}, cp_in)
assert res_7a["hooks"]["verdict"] == "insufficient_baseline", res_7a["hooks"]
assert res_7a["hooks"]["pre"]["sessions"] == 0 and res_7a["hooks"]["post"]["sessions"] == 0 and res_7a["hooks"]["harnesses"] == [], res_7a["hooks"]

# Case 7b: pre has muse failures + 6 clean agy (0.00), post has 6 clean agy (0.00) -> unchanged (NOT improved)!
metas_7b = metas_7a + [{"id": f"ap{i}", "harness": "agy", "first_epoch": T_PRE} for i in range(6)]
res_7b = compute_changepoint_impact(metas_7b, [], {}, cp_in)
assert res_7b["hooks"]["verdict"] == "unchanged", res_7b["hooks"]
assert res_7b["hooks"]["pre"]["sessions"] == 6 and res_7b["hooks"]["pre"]["hook_problems_per_session"] == 0.0, res_7b["hooks"]
assert res_7b["hooks"]["post"]["hook_problems_per_session"] == 0.0, res_7b["hooks"]

# Case 7c: genuine same-harness improvement (claude pre failing -> claude post clean) -> improved!
metas_7c = [
    {"id": f"cp{i}", "harness": "claude", "first_epoch": T_PRE, "hook_health": {"failed": {"h.sh": 3}}} for i in range(6)
] + [
    {"id": f"co{i}", "harness": "claude", "first_epoch": T_POST} for i in range(6)
]
res_7c = compute_changepoint_impact(metas_7c, [], {}, cp_in)
assert res_7c["hooks"]["verdict"] == "improved", res_7c["hooks"]

# Case 7d: mixed post (2 still-failing claude + 20 new-harness agy with no pre baseline) MUST NOT claim improved!
metas_7d = [
    {"id": f"cp{i}", "harness": "claude", "first_epoch": T_PRE, "hook_health": {"failed": {"h.sh": 3}}} for i in range(20)
] + [
    {"id": f"co{i}", "harness": "claude", "first_epoch": T_POST, "hook_health": {"failed": {"h.sh": 3}}} for i in range(2)
] + [
    {"id": f"ao{i}", "harness": "agy", "first_epoch": T_POST} for i in range(20)
]
res_7d = compute_changepoint_impact(metas_7d, [], {}, cp_in)
assert res_7d["hooks"]["verdict"] == "awaiting_data", res_7d["hooks"]
assert res_7d["hooks"]["harnesses"] == ["claude"] and res_7d["hooks"]["post"]["sessions"] == 2, res_7d["hooks"]

# Fix #9: ADD_CHECK top_failures strictly uses flagged sessions' own failure_evidence, never leaking checked sessions.
metas_9 = {
    "agy__unck-clean": {
        "id": "unck-clean", "harness": "agy", "primary_model": "gemini-3-flash", "model_tier": "fast",
        "task_shape": "multi_file_impl", "tokens_in": 1000, "tokens_out": 200, "tool_calls": 4,
        "check_runs": {}, "check_failures": {}, "check_failures_total": 0,
        "has_side_effects": True, "side_effects": [{"kind": "git_push", "command": "git push", "tier": "fast"}],
        "checked_by_stronger_tier": False,
        "failure_evidence": [
            {"tool": "read_file", "category": "File Not Found", "command": "read_file", "reason": "ENOENT", "count": 3, "recovered": 3},
        ],
    },
    "agy__checked-noisy": {
        "id": "checked-noisy", "harness": "agy", "primary_model": "gemini-3-flash", "model_tier": "fast",
        "task_shape": "multi_file_impl", "tokens_in": 1000, "tokens_out": 200, "tool_calls": 6,
        "check_runs": {"test": 1}, "check_failures": {}, "check_failures_total": 0,
        "has_side_effects": True, "side_effects": [{"kind": "git_push", "command": "git push", "tier": "fast"}],
        "checked_by_stronger_tier": True,
        "failure_evidence": [
            {"tool": "bash", "category": "Command Failed", "command": "cargo test", "reason": "panicked at other session", "count": 7, "recovered": 0},
        ],
    },
}
fe_9 = {
    "by_shape_model": {
        "agy|multi_file_impl|gemini-3-flash": [
            {"tool": "bash", "category": "Command Failed", "command": "cargo test", "reason": "panicked at other session", "count": 7, "recovered": 0},
        ]
    }
}
sc_9 = compute_routing_scorecard(metas_9, failure_evidence=fe_9)
ac_9 = next(r for r in sc_9["recommendations"] if r["action"] == "ADD_CHECK")
assert ac_9["evidence_packet"]["top_failures"] == [], f"leaked other session failures into ADD_CHECK: {ac_9['evidence_packet']}"

# Fix #10a: ZERO "facets" jargon in debrief_radar.py axes or rendered HTML.
assert all("facet" not in desc.lower() for _, _, desc in RADAR_AXES), RADAR_AXES
agg_rad = {
    "meta": {"total_sessions": 10, "top_level_sessions": 10, "facets_analyzed": 10},
    "by_harness": {"claude": {"sessions": 10, "errors": 5}},
    "charts": {"outcomes": {"fully_achieved": 8, "mostly_achieved": 2}},
}
agg_rad["radar_profile"] = compute_radar_profile(agg_rad)
rad_html = render_radar_card(agg_rad)
assert "facet" not in rad_html.lower(), rad_html
assert "reviewed sessions" in rad_html, rad_html

# Fix #10b: sanitize_error_reason humanizes Python dict / JSON / nested / truncated error reprs while still redacting secrets.
assert sanitize_error_reason("{'type': 'permission.rejected', 'message': 'Permission denied: shell'}") == "Permission denied: shell"
assert sanitize_error_reason("{'type': 'edit', 'reason': 'no exact match found'}") == "no exact match found"
assert sanitize_error_reason('{"type": "err", "ok": false, "message": "Permission denied: /Users/alice/secret"}') == "Permission denied: ~/secret"
assert sanitize_error_reason("{'error': {'message': 'Rate limit exceeded for ghp_abcdefghijklmnop1234'}}") == "Rate limit exceeded for <redacted>"
assert sanitize_error_reason("{'type': 'permission.rejected', 'message': 'Permission denied: shell', 'extra': 'trunc") == "Permission denied: shell"
assert sanitize_error_reason("{{}}") == "{{}}"
assert sanitize_error_reason("{[]}") == "{[]}"
assert sanitize_error_reason("{{}: 1}") == "{{}: 1}"
assert sanitize_error_reason("plain error line\nsecond line") == "plain error line"
PY
then
	ok "fact-check fixes #7/#9/#10: Simpson's paradox guard, ADD_CHECK failure isolation, zero radar facets jargon, and dict error humanization"
else
	no "fact-check fixes #7/#9/#10"
fi

# 10. Verifier round-2 final polish: Primary Friction Types header, overall median label, and review_escape_guard dedup.
if python3 -B - "${LIB}" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
from debrief_agent_brief import build_agent_brief
from debrief_coaching import build_coaching_playbook
from debrief_render import render_html

agg = {
    "meta": {
        "total_sessions": 20,
        "top_level_sessions": 20,
        "facets_analyzed": 10,
        "total_messages": 100,
        "total_input_tokens": 1000,
        "total_output_tokens": 500,
        "total_cache_read_tokens": 0,
        "total_cache_creation_tokens": 0,
        "days": 30,
        "date_range": "2026-11-01 to 2026-12-01",
    },
    "charts": {
        "primary_friction_types": {"buggy_code": 25, "wrong_approach": 15},
        "response_time_buckets": {"<1m": 30, "1-5m": 20, "5-15m": 10, ">15m": 40},
        "median_response_gap_s": 186.4,
    },
    "review_escapes": {
        "prs_reviewed": 10,
        "by_category": [
            {"category": "false-green-proof", "p0": 0, "p1": 1, "p2": 4, "prs": [11, 12], "hint": "Add negative-leg checks."}
        ],
    },
    "skill_recommendations": [
        {"action": "modify", "target": "pre-push guard (false-green-proof)", "reason": "5 post-push review catches.", "suggestion": "Add check."},
        {"action": "modify", "target": "real-skill", "reason": "Real skill error rate.", "suggestion": "Fix real-skill."},
    ],
    "repos": [],
    "by_harness": {"claude": {"sessions": 20, "errors": 5}},
}

pb = build_coaching_playbook(agg, {})
fy_text = " ".join(c.get("evidence", "") for c in pb["for_you"])
assert "overall median: 186s" in fy_text and "active median" not in fy_text, fy_text

fa_titles = [c.get("title", "") for c in pb["for_agents"]]
assert any("Highest-leverage skill fix: real-skill" == t for t in fa_titles), fa_titles
assert not any("pre-push guard (false-green-proof)" in t for t in fa_titles), fa_titles

# Even if coaching_playbook already carries a stale pre-push guard card, build_agent_brief deduplicates it
# AND deduplicates skill_modify "pre-push guard (false-green-proof)" against review_escape_guard "pre-push check (false-green-proof)".
agg["coaching_playbook"] = {
    "for_you": pb["for_you"],
    "for_agents": [
        {"title": "Highest-leverage skill fix: pre-push guard (false-green-proof)", "evidence": "dup", "action": "dup"},
        *pb["for_agents"],
    ],
}
brief = build_agent_brief(agg)
fgp_actions = [a for a in brief["priority_actions"] if "(false-green-proof)" in str(a.get("target", ""))]
assert len(fgp_actions) == 1 and fgp_actions[0]["kind"] == "review_escape_guard", fgp_actions

html = render_html(agg, {})
idx = html.find("Primary Friction Types")
assert idx != -1, "Primary Friction Types card missing"
snippet = html[idx:idx + 400]
assert "Occurrences" in snippet and ">Sessions<" not in snippet, snippet
PY
then
	ok "verifier round-2 fixes: Primary Friction Types Occurrences header, overall median label, and review_escape_guard dedup"
else
	no "verifier round-2 fixes"
fi

# 11. Verifier round-3 fixes: main-only interjection attribution (conservation + repo top reason),
#     tier_source-gated fast-tier labels, What You Wanted Occurrences, Skill-Attributed Tokens, and no empty narrative headings.
if python3 -B - "${LIB}" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
from debrief_agent_brief import build_agent_brief, format_agent_brief_markdown
from debrief_insights import interjection_reason_stats, repo_stats
from debrief_render import render_html
from debrief_render_routing import render_model_routing_card
from debrief_render_skills import _render_flywheel_summary

# 11a. Child subagents MUST NOT inflate interjection_reason_stats or repo_stats interjection/redirect counts.
main_s = {
    "id": "m1", "project": "repo-a", "prompts": 4, "tool_calls": 10, "errors": {"cmd": 2},
    "skill_loads": [], "interjection_reasons": {"clarification": 5, "redirect_goal": 1},
}
child_s = {
    "id": "c1", "project": "repo-a", "prompts": 20, "tool_calls": 50, "errors": {"cmd": 8},
    "skill_loads": [], "interjection_reasons": {"new_scope": 99, "redirect_goal": 40, "debugging": 30},
}
g_r, ps_r, un_r = interjection_reason_stats([main_s], [main_s, child_s])
assert g_r.get("redirect_goal") == 1, g_r
assert un_r.get("redirect_goal") == 1.0, un_r
assert "new_scope" not in un_r and "debugging" not in un_r, un_r
# Strict conservation: per_skill + unattributed == global_reasons.
for rk, gval in g_r.items():
    tot = sum(smap.get(rk, 0.0) for smap in ps_r.values()) + un_r.get(rk, 0.0)
    assert abs(tot - gval) < 1e-6, (rk, tot, gval)

rstats = repo_stats({"h__m1": main_s, "h__c1": child_s}, {"h__c1"})
assert len(rstats) == 1, rstats
ra = rstats[0]
assert ra["top_interjection_reason"] == "clarification", ra
assert ra["unattributed_redirects"] == 1 and ra["unattributed_debugging"] == 0, ra
assert ra["unattributed_errors"] == 10 and ra["unattributed_sessions"] == 2, ra

# 11b. Heuristic unchecked side effects omit "fast-tier"/"Fast-Tier" in routing card and agent brief markdown; override keeps it.
mr_heur = {
    "sessions_analyzed": 10,
    "escalations": {"escalation_rate_pct": 0.0, "sessions_with_escalation": 0, "up_count": 0, "down_count": 0},
    "overrouted_frontier_pct": 0.0,
    "unchecked_side_effects_count": 1,
    "unchecked_side_effects": [{"session_id": "s1", "harness": "opencode", "model": "qwen3.8-flash-next", "tier_source": "heuristic", "side_effects": [{"kind": "git_push", "command": "git push"}]}],
    "recommendations": [],
}
card_h = render_model_routing_card({"model_routing": mr_heur})
assert "Unchecked Side Effects" in card_h and "Fast-Tier" not in card_h and "fast-tier" not in card_h, card_h
md_h = format_agent_brief_markdown({"meta": {"total_sessions": 10}, "model_routing": mr_heur})
assert "unchecked side effects: 1" in md_h and "fast-tier" not in md_h, md_h

mr_ov = {**mr_heur, "unchecked_side_effects": [{**mr_heur["unchecked_side_effects"][0], "tier_source": "override"}]}
card_o = render_model_routing_card({"model_routing": mr_ov})
assert "Unchecked Fast-Tier Side Effects" in card_o and "1 fast-tier session(s)" in card_o, card_o
md_o = format_agent_brief_markdown({"meta": {"total_sessions": 10}, "model_routing": mr_ov})
assert "unchecked fast-tier side effects: 1" in md_o, md_o

# 11c. Skill Quality Flywheel labels skill-attributed tokens honestly.
fw_html = _render_flywheel_summary({"skill_costs": {"per_skill": [{"skill": "a", "attributed_tokens_total": 1000}]}})
assert "Skill-Attributed Tokens" in fw_html and "Tokens Tracked" not in fw_html, fw_html

# 11d. What You Wanted header = Occurrences, and empty synthesis omits empty headings & re-targets links to live sections.
html_no_syn = render_html({
    "meta": {"total_sessions": 10, "top_level_sessions": 10, "facets_analyzed": 5, "days_active": 5},
    "charts": {"what_you_wanted": {"code_review": 12}},
    "by_harness": {"claude": {"sessions": 10, "errors": 1}},
}, {})
wyw_i = html_no_syn.find("What You Wanted")
assert wyw_i != -1 and "Occurrences" in html_no_syn[wyw_i:wyw_i + 400] and ">Sessions<" not in html_no_syn[wyw_i:wyw_i + 400], html_no_syn[wyw_i:wyw_i + 400]
assert 'id="section-coach-rules"' not in html_no_syn, "empty coach-rules heading leaked"
assert 'id="section-patterns"' not in html_no_syn, "empty patterns heading leaked"
assert 'id="section-horizon"' not in html_no_syn, "empty horizon heading leaked"
assert 'href="#section-coach-rules"' not in html_no_syn and 'href="#section-horizon"' not in html_no_syn, "dangling empty-section anchor"
PY
then
	ok "verifier round-3 fixes: main-only interjections, tier_source-gated fast-tier labels, honest token/goal labels, and no empty narrative headings"
else
	no "verifier round-3 fixes"
fi

# 12. Final line-by-line audit fixes: Hook Health true last_seen across all events, changepoint matched-harness tag,
#     and single-repo scope qualifiers under All projects (Masthead, PR review card, Papercuts, briefing).
if python3 -B - "${LIB}" <<'PY'
import json, os, sys, tempfile
sys.path.insert(0, sys.argv[1])
from debrief_briefing import build_fallback_at_a_glance
from debrief_changepoints import render_changepoint_card
from debrief_hook_health import aggregate_hook_health
from debrief_hook_report import render_hook_health_card
from debrief_hooks import papercut_stats
from debrief_render import render_html
from debrief_render_reviews import render_review_escapes_card
from debrief_render_skills import _render_flywheel_summary

# 12a. Hook Health table labels date column accurately as "Last Issue / Activity" (since problem hooks date last issue).
import datetime
ep_27 = datetime.datetime(2026, 11, 27, 10, 0, tzinfo=datetime.timezone.utc).timestamp()
ep_29 = datetime.datetime(2026, 11, 29, 18, 0, tzinfo=datetime.timezone.utc).timestamp()
hh = aggregate_hook_health([
    {
        "id": "s1", "harness": "claude",
        "first_epoch": ep_27, "last_epoch": ep_27 + 300,
        "hook_health": {"retry_loops": {"PreToolUse:Bash hook": 1}},
    },
    {
        "id": "s2", "harness": "claude",
        "first_epoch": ep_29, "last_epoch": ep_29 + 360,
        "hook_health": {"blocked": {"PreToolUse:Bash hook": 2}, "ok": {"PreToolUse:Bash hook": 5}},
    },
])
row = next(r for r in hh["hooks"] if r["hook"] == "PreToolUse:Bash hook")
assert row["last_seen"] == "2026-11-27", row
hh_html = render_hook_health_card({"hook_health": hh})
assert "Last Issue / Activity" in hh_html and ">Last Seen<" not in hh_html, hh_html

# 12b. Post-Edit Impact renders "(agy only)" when hooks/ matched harnesses are narrower than by_harness.
cp_html = render_changepoint_card({
    "by_harness": {"agy": {"sessions": 50}, "claude": {"sessions": 100}},
    "changepoints": {
        "skills": {},
        "hooks": {
            "edited_sha": "59b5382", "edited_at": "2026-12-02T03:05:02Z",
            "harnesses": ["agy"],
            "pre": {"sessions": 447, "hook_problems_per_session": 0.0},
            "post": {"sessions": 59, "hook_problems_per_session": 0.0},
            "verdict": "unchanged",
        },
    },
})
assert "hooks/</strong> <span class=\"meta-sub\">(agy only)</span>" in cp_html, cp_html

# 12c. Single-repo scope labels appear under All projects (project=None) and omit duplication when project is set.
with tempfile.TemporaryDirectory() as td:
    pc_path = os.path.join(td, "pc.json")
    with open(pc_path, "w", encoding="utf-8") as fh:
        json.dump({"repo": "linuxdynasty/debrief", "issues": []}, fh)
    pc = papercut_stats(pc_path)
    assert pc["repos"] == ["linuxdynasty/debrief"], pc

agg_all = {
    "meta": {
        "total_sessions": 20, "top_level_sessions": 10, "facets_analyzed": 5, "days_active": 5,
        "project": None,
        "repos": [{"name": "debrief", "added": 100, "deleted": 10, "merges": 3}],
    },
    "by_harness": {"claude": {"sessions": 20, "errors": 2}},
    "papercuts": {"repos": ["linuxdynasty/debrief"], "total_filed": 0, "total_open": 0, "total_fixed": 0},
    "review_escapes": {
        "repos": ["linuxdynasty/debrief"], "prs_reviewed": 10, "prs_with_real_escapes": 4,
        "escape_rate_pct": 40.0, "real_p0": 1, "real_p1": 1, "real_p2": 2,
    },
}
html_all = render_html(agg_all, {})
assert "Lines changed (debrief)" in html_all and "Merges (debrief)" in html_all, html_all[:3000]
rev_card = render_review_escapes_card(agg_all)
assert "Post-Push PR Review Catches &amp; Escape Rate (linuxdynasty/debrief)" in rev_card, rev_card
fw_card = _render_flywheel_summary(agg_all)
assert "Papercut Issues (linuxdynasty/debrief)" in fw_card, fw_card
fb_all = build_fallback_at_a_glance(agg_all)
assert any("Post-push PR review in linuxdynasty/debrief caught real issues on 4 of 10 PRs" in b for b in fb_all["hindering"]), fb_all["hindering"]

# When project filter is already active, do not clutter titles with redundant repo scope.
agg_proj = {**agg_all, "meta": {**agg_all["meta"], "project": "debrief"}}
assert "(linuxdynasty/debrief)" not in render_review_escapes_card(agg_proj)
assert "(linuxdynasty/debrief)" not in _render_flywheel_summary(agg_proj)

# 12d. Radar & diff delta formatters never emit "-0.00" or "-0.0" for tiny negative deltas.
from debrief_radar import render_diff_accountability_card, render_radar_card
rad_neg0 = render_radar_card({
    "radar_profile": {
        "axes": {
            "quality": {"score": 0.85, "raw": "85.0% weighted"},
            "reliability": {"score": 0.47, "raw": "2.23 err/s"},
            "cache": {"score": 0.97, "raw": "97.2%"},
        }
    },
    "diff_from_prev": {
        "prev_snapshot_id": "snap-1",
        "radar_diff": {
            "score_delta_pct": -0.04,
            "axes": {
                "quality": {"prev": 0.8506, "curr": 0.85, "delta": -0.0006},
                "reliability": {"prev": 0.4737, "curr": 0.47, "delta": -0.0037},
                "cache": {"prev": 0.9701, "curr": 0.97, "delta": -0.0001},
            },
        },
    },
})
assert "-0.00" not in rad_neg0 and "+0.00" not in rad_neg0 and "-0.0%" not in rad_neg0 and "+0.0%" not in rad_neg0, rad_neg0
assert "Trajectory: Unchanged 0.0%" in rad_neg0 and "Contracted" not in rad_neg0, rad_neg0
diff_neg0 = render_diff_accountability_card({
    "diff_from_prev": {
        "prev_snapshot_id": "snap-1",
        "kpi_deltas": {"errors_per_session": {"prev": 2.0, "curr": 1.999, "delta": -0.001, "improved": True}},
        "accountability": [],
    }
})
assert "-0.00" not in diff_neg0 and "+0.00" not in diff_neg0 and "(0.00)" in diff_neg0, diff_neg0

# 12e. review_escape_stats only lists repos with PRs actually counted in prs_reviewed (ignoring unreviewed repos).
from debrief_reviews import review_escape_stats
with tempfile.TemporaryDirectory() as td:
    r1 = os.path.join(td, "r1.json")
    r2 = os.path.join(td, "r2.json")
    with open(r1, "w", encoding="utf-8") as fh:
        json.dump({"repo": "org/reviewed-repo", "prs": [{"number": 1, "state": "MERGED", "reviews": [{"author": "a", "state": "COMMENTED"}], "threads": []}]}, fh)
    with open(r2, "w", encoding="utf-8") as fh:
        json.dump({"repo": "org/unreviewed-repo", "prs": [{"number": 2, "state": "MERGED", "reviews": [], "threads": []}]}, fh)
    rev_sc = review_escape_stats([r1, r2])
    assert rev_sc["prs_reviewed"] == 1 and rev_sc["repos"] == ["org/reviewed-repo"], rev_sc
PY
then
	ok "final audit fixes: true Hook Health last_seen, changepoint harness scope tag, and single-repo scope labels under All projects"
else
	no "final audit fixes"
fi

# 13. Brief signal-quality upgrades: per-item repo tags, suppress 'general' catch-all, main-only/rate-gated repo CREATE,
#     read-only git branch-guard false-positive detection, INVESTIGATE escaped PR classes, and zero hardcoded repo scripts.
if python3 -B - "${LIB}" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
from debrief_agent_brief import build_agent_brief, format_agent_brief_markdown
from debrief_coaching import build_coaching_playbook
from debrief_hook_report import hook_explanations
from debrief_insights import build_skill_recommendations
from debrief_routing_scorecard import compute_routing_scorecard

# 13a. Protected-branch guard blocking read-only git merge-base/merge-tree is diagnosed as regex false-positive.
exps = hook_explanations({
    "hooks": [{
        "hook": "PreToolUse:Bash hook",
        "blocked": 150,
        "why": {
            "explained": 150,
            "causes": [{"cause": "subagent_mid_session", "count": 100, "share": 0.67}],
            "reason": {"BLOCKED: Cannot commit/merge directly on 'main'. You are on a protected branch.": 150},
            "trigger": {"git merge-base": 90, "git commit": 40, "git merge-tree": 20},
            "demands": {},
            "phase": {},
        },
    }]
})
assert exps and "False-positive protected-branch match" in exps[0]["suggestions"][0], exps
assert "git merge-base" in exps[0]["suggestions"][0] and "git merge-tree" in exps[0]["suggestions"][0], exps
# Sub-threshold readonly noise must NOT suppress the dominant mutating-trigger suggestion.
exps_dom = hook_explanations({
    "hooks": [{
        "hook": "PreToolUse:Bash hook",
        "blocked": 101,
        "why": {
            "explained": 101,
            "causes": [],
            "reason": {"BLOCKED: Cannot commit/merge directly on 'main'. You are on a protected branch.": 101},
            "trigger": {"git commit": 100, "git status": 1},
            "demands": {},
            "phase": {},
        },
    }]
})
assert exps_dom and "`git commit` appears to have triggered" in exps_dom[0]["suggestions"][0], exps_dom

# 13b. 'general' catch-all is suppressed from actionable review_escape_guard and skill_recommendations; repo tag rendered.
agg_b = {
    "meta": {"total_sessions": 100, "top_level_sessions": 50, "project": None},
    "repositories": [{"repo": "eshu", "main_sessions": 50, "unattributed_main_sessions": 10, "unattributed_main_errors": 2, "unattributed_sessions": 500, "unattributed_errors": 400, "unattributed_redirects": 0, "unattributed_debugging": 0, "top_skills": ["s1", "s2", "s3"]}],
    "review_escapes": {
        "repos": ["linuxdynasty/debrief"],
        "prs_reviewed": 20,
        "by_category": [
            {"category": "general", "p0": 0, "p1": 0, "p2": 19, "prs": [1, 2], "hint": "generic"},
            {"category": "redaction-bypass", "p0": 1, "p1": 0, "p2": 1, "prs": [48], "hint": "sanitize all error text"},
        ],
    },
    "model_routing": {
        "sessions_analyzed": 20,
        "unchecked_side_effects_count": 1,
        "recommendations": [
            {
                "action": "ADD_CHECK", "priority": "P1", "harness": "opencode", "repo": "eshu",
                "model": "qwen3-flash", "tier_source": "heuristic", "sessions": 1,
                "target": "opencode:qwen3-flash (irreversible_side_effect)",
                "reason": "1 session ran git push.", "suggestion": "Add check.",
                "evidence_packet": {"check_failures": 0, "review_escapes": 0, "top_failures": []},
            },
            {
                "action": "INVESTIGATE", "priority": "P2", "harness": "agy",
                "model": "gemini-4", "sessions": 10, "target": "agy:gemini-4 (debugging)",
                "reason": "10 sessions: 5 PR review escape(s).", "suggestion": "Inspect escapes.",
                "evidence_packet": {"escaped_pr_categories": {"false-green-proof": 3, "evidence-overclaim": 2}, "top_failures": []},
            },
        ],
    },
    "charts": {"tool_error_categories": {"File Not Found": 50, "Command Failed": 50}, "interjection_reasons": {"redirect_goal": 5}},
}
recs = build_skill_recommendations([], agg_b["repositories"], {}, {}, 30, review_escapes=agg_b["review_escapes"])
assert not any("(general)" in r["target"] for r in recs), recs
assert not any(r["target"] == "eshu workflow skill" for r in recs), recs
assert any(r["target"] == "pre-push guard (redaction-bypass)" for r in recs), recs

pb = build_coaching_playbook(agg_b, {})
all_pb_txt = " ".join(c.get("action", "") for c in pb["for_you"] + pb["for_agents"])
for forbidden in ("check-md-links.sh", "file-papercut.sh", "replay-eval.sh"):
    assert forbidden not in all_pb_txt, all_pb_txt

brief = build_agent_brief(agg_b)
md = format_agent_brief_markdown(agg_b)
assert not any("(general)" in a["target"] for a in brief["priority_actions"]), brief["priority_actions"]
assert "[P0 · review_escape_guard] [repo: linuxdynasty/debrief]" in md, md
assert "[P2 · model_routing_add_check] [repo: eshu]" in md, md
assert "Escaped PR classes: false-green-proof (3), evidence-overclaim (2)." in md, md

# 13c. INVESTIGATE drops 100%-recovered tool noise when escaped_pr_categories explain the PR escapes.
metas_sc = {
    f"agy__s{i}": {
        "id": f"s{i}", "harness": "agy", "primary_model": "gemini-4", "model_tier": "standard",
        "task_shape": "debugging", "tokens_in": 1000, "tokens_out": 200, "tool_calls": 10,
        "errors": {"edit_file": 3}, "error_categories": {"Edit Failed": 3},
        "failure_evidence": [{"tool": "edit_file", "category": "Edit Failed", "command": "edit_file", "reason": "mismatch", "count": 3, "recovered": 3}],
    }
    for i in range(4)
}
rev_sc = {
    "per_session": {
        f"agy__s{i}": {"pr_escapes": [{"pr_key": f"org/r#{i}", "p0": 0, "p1": 1, "p2": 0, "has_escape": True, "cats": {"false-green-proof": 1}}]}
        for i in range(4)
    }
}
fe_sc = {"by_shape_model": {"agy|debugging|gemini-4": [{"tool": "edit_file", "category": "Edit Failed", "command": "edit_file", "reason": "mismatch", "count": 12, "recovered": 12}]}}
sc_out = compute_routing_scorecard(metas_sc, review_escapes=rev_sc, failure_evidence=fe_sc)
inv = next(r for r in sc_out["recommendations"] if r["action"] == "INVESTIGATE")
assert inv["evidence_packet"]["escaped_pr_categories"] == {"false-green-proof": 4}, inv["evidence_packet"]
assert inv["evidence_packet"]["top_failures"] == [], inv["evidence_packet"]

# 13d. Worktree project paths normalize to the owning repository; synthetic/temp paths produce empty repo tags.
metas_wt = {
    "opencode__wt1": {
        "id": "wt1", "harness": "opencode", "project": "/Users/dev/eshu/.claude/worktrees/drive-1",
        "primary_model": "qwen3-flash", "model_tier": "fast", "task_shape": "implementation",
        "tokens_in": 500, "tokens_out": 100, "tool_calls": 4, "check_runs": 0,
        "side_effects": [{"cmd": "git push", "tier": "fast", "model": "qwen3-flash"}],
    },
    "opencode__wt2": {
        "id": "wt2", "harness": "opencode", "project": "/Users/dev/eshu-wt/feat-branch",
        "primary_model": "qwen3-flash", "model_tier": "fast", "task_shape": "implementation",
        "tokens_in": 500, "tokens_out": 100, "tool_calls": 4, "check_runs": 0,
        "side_effects": [{"cmd": "git push", "tier": "fast", "model": "qwen3-flash"}],
    },
    "claude__tmp1": {
        "id": "tmp1", "harness": "claude", "project": "/tmp/scratch-xyz",
        "primary_model": "claude-haiku-4-5", "model_tier": "fast", "task_shape": "implementation",
        "tokens_in": 500, "tokens_out": 100, "tool_calls": 4, "check_runs": 0,
        "side_effects": [{"cmd": "git push", "tier": "fast", "model": "claude-haiku-4-5"}],
    },
}
sc_wt = compute_routing_scorecard(metas_wt)
wt_by_id = {u["session_id"]: u["repo"] for u in sc_wt["unchecked_side_effects"]}
assert wt_by_id["wt1"] == "eshu" and wt_by_id["wt2"] == "eshu", wt_by_id
assert wt_by_id["tmp1"] == "", wt_by_id
rec_by_h = {r["harness"]: r for r in sc_wt["recommendations"] if r["action"] == "ADD_CHECK"}
assert rec_by_h["opencode"]["repo"] == "eshu", rec_by_h["opencode"]
assert rec_by_h["claude"]["repo"] == "", rec_by_h["claude"]

# 13e. Exact threshold pins: CREATE rate gate (0.5 err/sess) and ADD_CHECK single-heuristic P1/P2 edges.
r_below = build_skill_recommendations(
    [], [{"repo": "quiet-repo", "main_sessions": 50, "unattributed_main_sessions": 50, "unattributed_main_errors": 24, "unattributed_redirects": 0, "unattributed_debugging": 0, "top_skills": []}],
    {}, {}, 30,
)
assert not any(r["target"] == "quiet-repo workflow skill" for r in r_below), r_below
r_above = build_skill_recommendations(
    [], [{"repo": "noisy-repo", "main_sessions": 50, "unattributed_main_sessions": 50, "unattributed_main_errors": 30, "unattributed_redirects": 0, "unattributed_debugging": 0, "top_skills": []}],
    {}, {}, 30,
)
assert any(r["target"] == "noisy-repo workflow skill" for r in r_above), r_above

def _add_check_priority(total_sessions, sessions, review_escapes):
    b = build_agent_brief({
        "meta": {"total_sessions": total_sessions, "top_level_sessions": total_sessions},
        "model_routing": {
            "sessions_analyzed": total_sessions,
            "recommendations": [{
                "action": "ADD_CHECK", "priority": "P1", "harness": "opencode", "repo": "eshu",
                "model": "qwen3-flash", "tier_source": "heuristic", "sessions": sessions,
                "target": "opencode:qwen3-flash (irreversible_side_effect)",
                "reason": "ran git push", "suggestion": "Add check.",
                "evidence_packet": {"check_failures": 0, "review_escapes": review_escapes, "top_failures": []},
            }],
        },
    })
    return next(a["priority"] for a in b["priority_actions"] if a["kind"] == "model_routing_add_check")

assert _add_check_priority(50, 1, 0) == "P2"
assert _add_check_priority(49, 1, 0) == "P1"
assert _add_check_priority(50, 2, 0) == "P1"
assert _add_check_priority(50, 1, 1) == "P1"
PY
then
	ok "brief signal-quality upgrades: repo tags, no general guard, main-only/rate-gated repo CREATE, branch-guard false positives, INVESTIGATE escape classes, and repo-agnostic coaching"
else
	no "brief signal-quality upgrades"
fi

# 14. Outlier drill-downs (clickable prompts/skills/errors + redaction), size-based Skill Context Footprint,
#     immediate post-edit changepoint verification, no_longer_flagged diff status, and flat zero-delta KPI pills.
if python3 -B - "${LIB}" <<'PY'
import html as hmod, json, os, re, sys, tempfile
sys.path.insert(0, sys.argv[1])
from debrief_coaching import build_coaching_playbook, render_session_health_section, session_health_stats
from debrief_diff import build_snapshot, diff_snapshots
from debrief_evidence import sanitize_error_reason
from debrief_radar import render_diff_accountability_card

# 14a. Size-based Skill Context Footprint: 6 tiny (1 KB) skills stay < 15 KB; 2 heavy (30 KB) skills hit 50+ KB.
with tempfile.TemporaryDirectory() as td:
    dig_dir = os.path.join(td, "digests")
    os.makedirs(dig_dir, exist_ok=True)
    with open(os.path.join(dig_dir, "claude__heavy-1.json"), "w", encoding="utf-8") as fh:
        json.dump({"user_prompts": ["<system-reminder>ignore me</system-reminder> Fix /Users/alice/secret/repo with token ghp_1234567890abcdef1234"]}, fh)
    sizes = {f"tiny-{i}": 1024 for i in range(6)}
    sizes.update({"giant-a": 30_720, "giant-b": 30_720})
    metas = [
        {
            "id": "tiny-stack", "harness": "claude", "project": "/Users/dev/app",
            "tokens_in": 50_000, "tokens_out": 2_000, "duration_minutes": 10.0, "prompts": 4,
            "errors": {}, "skill_loads": [f"tiny-{i}" for i in range(6)],
        },
        {
            "id": "heavy-1", "harness": "claude", "project": "/Users/dev/app",
            "tokens_in": 600_000_000, "tokens_out": 1_000_000, "duration_minutes": 180.0, "prompts": 25,
            "errors": {"Bash": 22}, "error_categories": {"Command Failed": 22},
            "failure_evidence": [
                {"tool": "Bash", "category": "Command Failed", "command": "curl -H 'Authorization: Bearer secret123' https://x", "reason": "{'kind': 'failed', 'reason': \"exit 1 in /Users/alice/work — …", "count": 22, "recovered": 2},
            ],
            "interjection_reasons": {"redirect_goal": 4, "debugging": 3},
            "skill_loads": ["giant-a", "giant-b"],
        },
        {
            "id": "partial-1", "harness": "claude", "project": "/Users/dev/app",
            "tokens_in": 40_000, "tokens_out": 1_000, "duration_minutes": 8.0, "prompts": 3,
            "errors": {}, "skill_loads": ["tiny-0", "missing-huge-skill"],
        },
    ]
    facets = {"claude__heavy-1": {"brief_summary": "Debugged /Users/alice/private deploy pipeline"}}
    sh = session_health_stats(metas, {"by_harness": {}}, skill_sizes=sizes, facets=facets, digests_dir=dig_dir)
    fp_by_b = {r["bucket"]: r for r in sh["skill_footprint"]}
    assert fp_by_b["< 15 KB (~<4K tok)"]["sessions"] == 1 and fp_by_b["< 15 KB (~<4K tok)"]["avg_skills"] == 6.0, fp_by_b
    assert fp_by_b["50+ KB (~12K+ tok)"]["sessions"] == 1 and fp_by_b["50+ KB (~12K+ tok)"]["avg_skills"] == 2.0, fp_by_b
    assert fp_by_b["Size partial/unknown"]["sessions"] == 1 and fp_by_b["Size partial/unknown"]["avg_kb"] is None, fp_by_b
    assert sh["heavy_footprint_sessions"] == 1, sh
    assert sh["heaviest_loaded_skills"][0]["skill"] in ("giant-a", "giant-b"), sh["heaviest_loaded_skills"]
    # Coaching uses real byte footprint (1 session >=50 KB, NOT counting 6 tiny skills as bloated).
    pb = build_coaching_playbook({"meta": {"total_sessions": 2}, "charts": {}, "skill_costs": {}, "repositories": [], "skill_recommendations": []}, sh)
    assert any("1 sessions loaded 50+ KB" in c["evidence"] for c in pb["for_you"]), pb["for_you"]
    # Direct regression pin for unterminated-quote truncated raw dict humanization.
    assert sanitize_error_reason("{'kind': 'failed', 'reason': \"exit 1 in /Users/alice/work — …") == "exit 1 in ~/work — …"
    # Outlier drill-down links resolve, render positive goal/prompt/interjection/skill/error content,
    # strip system-reminder tags, humanize truncated raw dicts, and redact paths/secrets.
    html_sh = render_session_health_section({"session_health": sh})
    vis_sh = hmod.unescape(html_sh)
    assert "Skill Context Footprint (Size &amp; Impact)" in html_sh, html_sh
    assert "Heaviest Loaded Skills" in html_sh, html_sh
    for needle in ("#outlier-1-heavy-1-prompts", "#outlier-1-heavy-1-skills", "#outlier-1-heavy-1-errors"):
        assert needle in html_sh and f'id="{needle[1:]}"' in html_sh, f"broken link {needle}"
    assert "Debugged ~/private deploy pipeline" in vis_sh, vis_sh
    assert "Fix ~/secret/repo with token <redacted>" in vis_sh, vis_sh
    assert "Redirecting / Re-following Goal" in vis_sh, vis_sh
    assert "giant-a" in vis_sh and "30.0 KB" in vis_sh, vis_sh
    assert "/Users/alice" not in vis_sh and "ghp_1234567890abcdef1234" not in vis_sh and "secret123" not in vis_sh, vis_sh
    assert "system-reminder" not in vis_sh and "{'kind'" not in vis_sh and "exit 1 in ~/work — …" in vis_sh, vis_sh

# 14b. Diff: end-to-end build_snapshot changepoint wiring + immediate post-edit verification (<24h),
#      no_longer_flagged, and flat zero-delta KPI pill.
with tempfile.TemporaryDirectory() as td_diff:
    sk_dir = os.path.join(td_diff, "skills")
    os.makedirs(os.path.join(sk_dir, "sk-fix"), exist_ok=True)
    with open(os.path.join(sk_dir, "sk-fix", "SKILL.md"), "w", encoding="utf-8") as fh:
        fh.write("---\nname: sk-fix\n---\n# v1\n")
    agg_prev = {
        "meta": {"total_sessions": 20, "top_level_sessions": 20, "scope": {"mode": "window", "harnesses": ["claude"], "project": None}},
        "by_harness": {"claude": {"sessions": 20, "errors": 40}},
        "session_health": {"cache_by_harness": {"claude": {"tokens_in": 10000, "cache_hit_pct": 97.21}}},
        "skill_table": [{"skill": "sk-fix", "mined_loads": 20, "hook_loads": 0, "forced_pct": None, "estimated_context_tax_tokens": 1000, "error_rate_per_session": 3.0, "redirect_interjections": 0}],
        "skill_recommendations": [
            {"action": "modify", "target": "sk-fix", "suggestion": "Fix sk-fix"},
            {"action": "create", "target": "old-repo workflow skill", "suggestion": "Create old skill"},
        ],
    }
    s_prev = build_snapshot(agg_prev, skills_dirs=[sk_dir], snapshot_id="snap-prev")
    s_prev["recorded_at"] = "2026-12-01T10:00:00+00:00"
    # Edit sk-fix on disk so build_snapshot detects the SHA change.
    with open(os.path.join(sk_dir, "sk-fix", "SKILL.md"), "w", encoding="utf-8") as fh:
        fh.write("---\nname: sk-fix\n---\n# v2 fixed\n")
    agg_curr = {
        "meta": {"total_sessions": 25, "top_level_sessions": 25, "scope": {"mode": "window", "harnesses": ["claude"], "project": None}},
        "by_harness": {"claude": {"sessions": 25, "errors": 50}},
        "session_health": {"cache_by_harness": {"claude": {"tokens_in": 10000, "cache_hit_pct": 97.209}}},
        "skill_table": [{"skill": "sk-fix", "mined_loads": 25, "hook_loads": 0, "forced_pct": None, "estimated_context_tax_tokens": 1200, "error_rate_per_session": 2.98, "redirect_interjections": 0}],
        "changepoints": {"skills": {"sk-fix": {"pre": {"loads": 20, "errors_per_session": 3.0}, "post": {"loads": 5, "errors_per_session": 0.6}}}},
        "skill_recommendations": [],
    }
    s_curr = build_snapshot(agg_curr, skills_dirs=[sk_dir], snapshot_id="snap-curr")
    s_curr["recorded_at"] = "2026-12-01T11:30:00+00:00"  # only 1.5h later!
    s_curr["kpis"]["cache_hit_pct"] = 97.209  # sub-0.005 float jitter rounds to 0.00
    # Pin _skill_metrics_map changepoint copy directly on the built snapshot.
    sm_fix = s_curr["skill_metrics"]["sk-fix"]
    assert sm_fix["cp_post_loads"] == 5 and sm_fix["cp_pre_errors"] == 3.0 and sm_fix["cp_post_errors"] == 0.6, sm_fix
    d_now = diff_snapshots(s_prev, s_curr, skills_dirs=[sk_dir])
    by_t = {r["target"]: r for r in d_now["accountability"]}
    assert by_t["sk-fix"]["status"] == "implemented_verified", by_t["sk-fix"]
    assert by_t["sk-fix"]["metric"]["curr"] == 0.6 and any("post-edit" in e for e in by_t["sk-fix"]["evidence"]), by_t["sk-fix"]
    assert by_t["old-repo workflow skill"]["status"] == "no_longer_flagged" and by_t["old-repo workflow skill"]["carry_over_count"] == 0, by_t["old-repo workflow skill"]
    card_html = render_diff_accountability_card({"diff_from_prev": d_now})
    assert "No longer flagged" in card_html and "DONE + VERIFIED" in card_html, card_html
    assert 'pill-value delta-flat">97.21 &rarr; 97.209 (0.00)' in card_html, card_html
PY
then
	ok "outlier drill-downs, size-based Skill Context Footprint, post-edit immediate verification, no_longer_flagged, and flat zero-delta pills"
else
	no "outlier drill-downs, Skill Context Footprint, and Diff upgrades"
fi

# 15. Skill scope/location (Global vs Project vs .system excluded from REMOVE), plain-English PR-review recs
#     with repo/files, and domain-accurate Diff metrics (review_cat:*, review_unanswered_pct, skill_on_disk_bytes).
if python3 -B - "${LIB}" <<'PY'
import json, os, sys, tempfile
sys.path.insert(0, sys.argv[1])
from debrief_diff import build_snapshot, diff_snapshots
from debrief_insights import build_skill_recommendations, render_skill_recommendations_card
from debrief_radar import render_diff_accountability_card
from debrief_reviews import review_escape_stats
from debrief_skill_costs import classify_skill_path, load_skill_sizes

with tempfile.TemporaryDirectory() as td:
    fake_home = os.path.join(td, "home")
    codex_sys = os.path.join(fake_home, ".codex", "skills", ".system", "create-statusline")
    claude_glob = os.path.join(fake_home, ".claude", "skills", "unused-global")
    proj_repo = os.path.join(td, "my-app")
    proj_sk = os.path.join(proj_repo, "skills", "unused-proj")
    for d in (codex_sys, claude_glob, proj_sk):
        os.makedirs(d, exist_ok=True)
    with open(os.path.join(codex_sys, "SKILL.md"), "w", encoding="utf-8") as fh:
        fh.write("# system skill\n" + ("x" * 1024))
    with open(os.path.join(claude_glob, "SKILL.md"), "w", encoding="utf-8") as fh:
        fh.write("# global skill\n" + ("y" * 2048))
    with open(os.path.join(proj_sk, "SKILL.md"), "w", encoding="utf-8") as fh:
        fh.write("# proj skill\n" + ("z" * 1024))

    sdirs = [os.path.join(proj_repo, "skills"), os.path.join(fake_home, ".claude", "skills"), os.path.join(fake_home, ".codex", "skills")]
    locs = {}
    sizes = load_skill_sizes(skills_dirs=sdirs, repo_paths=[proj_repo], locations_out=locs)
    assert locs["create-statusline"]["is_system"] is True and locs["create-statusline"]["scope"] == "system", locs["create-statusline"]
    assert locs["unused-global"]["scope"] == "global" and locs["unused-global"]["label"] == "Global (claude)", locs["unused-global"]
    assert locs["unused-proj"]["scope"] == "project" and locs["unused-proj"]["label"] == "Project (my-app)", locs["unused-proj"]
    # Home-path redaction, symlinked repo, and /builtin/skills/ system classification
    c_mac = classify_skill_path("/Users/alice/.claude/skills/foo/SKILL.md")
    assert c_mac["path"] == "~/.claude/skills/foo/SKILL.md" and "/Users/alice" not in c_mac["path"], c_mac
    c_builtin = classify_skill_path("/Users/alice/.gemini/antigravity-cli/builtin/skills/foo/SKILL.md")
    assert c_builtin["is_system"] is True and c_builtin["scope"] == "system", c_builtin
    link_repo = os.path.join(td, "link-app")
    os.symlink(proj_repo, link_repo)
    c_sym = classify_skill_path(os.path.join(proj_sk, "SKILL.md"), repo_paths=[link_repo])
    assert c_sym["scope"] == "project" and c_sym["label"] == "Project (link-app)", c_sym

    # Review escape stats emit files + repos + plain-English hint.
    rev_file = os.path.join(td, "rev.json")
    with open(rev_file, "w", encoding="utf-8") as fh:
        json.dump({
            "repo": "org/demo-repo",
            "prs": [
                {
                    "number": 17, "state": "MERGED",
                    "reviews": [{"author": "reviewd", "state": "COMMENTED"}],
                    "threads": [
                        {"severity": "P2", "category": "evidence-overclaim", "path": "README.md", "reply_count": 0, "is_resolved": False},
                        {"severity": "P2", "category": "evidence-overclaim", "path": "scripts/lib/foo.py", "reply_count": 0, "is_resolved": False},
                        {"severity": "P2", "category": "evidence-overclaim", "path": "README.md", "reply_count": 0, "is_resolved": False},
                        {"severity": "P2", "category": "evidence-overclaim", "path": "SKILL.md", "reply_count": 0, "is_resolved": False},
                        {"severity": "P2", "category": "missing-coverage", "path": "a.py", "reply_count": 0, "is_resolved": False},
                    ],
                },
            ],
        }, fh)
    rev = review_escape_stats([rev_file])
    ev_row = next(c for c in rev["by_category"] if c["category"] == "evidence-overclaim")
    assert ev_row["repos"] == ["org/demo-repo"] and "README.md" in ev_row["files"], ev_row
    assert "overstated" in ev_row["hint"], ev_row

    recs = build_skill_recommendations([], [], sizes, {}, days_active=30, review_escapes=rev, skill_locations=locs)
    by_tgt = {r["target"]: r for r in recs}
    # .system skill MUST NOT be recommended for REMOVE!
    assert "create-statusline" not in by_tgt, by_tgt
    assert "unused-global" in by_tgt and by_tgt["unused-global"]["location"] == "Global (claude)", by_tgt["unused-global"]
    assert "unused-proj" in by_tgt and by_tgt["unused-proj"]["location"] == "Project (my-app)", by_tgt["unused-proj"]
    eo_rec = by_tgt["pre-push guard (evidence-overclaim)"]
    assert "org/demo-repo" in eo_rec["reason"] and "README.md" in eo_rec["reason"] and "PRs #17" in eo_rec["reason"], eo_rec
    assert eo_rec["location"] == "Repo: org/demo-repo", eo_rec
    rec_card = render_skill_recommendations_card({"skill_recommendations": recs})
    assert "Global (claude)" in rec_card and "Project (my-app)" in rec_card and "Repo: org/demo-repo" in rec_card, rec_card

    # Diff snapshots track real metrics per rec type + detect global skill deletion immediately.
    agg1 = {
        "meta": {"total_sessions": 20, "top_level_sessions": 20, "scope": {"mode": "window", "harnesses": ["claude"], "project": None}},
        "by_harness": {"claude": {"sessions": 20, "errors": 40}},
        "review_escapes": rev,
        "skill_table": [],
        "skill_recommendations": recs,
    }
    prev_env = os.environ.get("DEBRIEF_SKILLS_DIRS")
    try:
        os.environ["DEBRIEF_SKILLS_DIRS"] = os.pathsep.join(sdirs)
        s1 = build_snapshot(agg1, repo_paths=[proj_repo], snapshot_id="s-prev")
        s1["recorded_at"] = "2026-12-01T10:00:00+00:00"
        r1 = {r["target"]: r for r in s1["recommendations"]}
        assert r1["pre-push guard (evidence-overclaim)"]["target_metric"]["name"] == "review_cat_rate:evidence-overclaim", r1
        assert r1["pre-push unanswered-thread guard"]["target_metric"]["name"] == "review_unanswered_pct", r1
        assert r1["unused-global"]["target_metric"]["name"] == "skill_on_disk_bytes", r1
        assert "PRs #17" in r1["pre-push guard (evidence-overclaim)"]["summary"], r1["pre-push guard (evidence-overclaim)"]

        # Delete unused-global from disk and drop evidence-overclaim rate to 0.0 across 5 reviewed PRs (even only 1h later!).
        os.remove(os.path.join(claude_glob, "SKILL.md"))
        agg2 = {
            "meta": {"total_sessions": 20, "top_level_sessions": 20, "scope": {"mode": "window", "harnesses": ["claude"], "project": None}},
            "by_harness": {"claude": {"sessions": 20, "errors": 40}},
            "review_escapes": {"prs_reviewed": 5, "unanswered_pct": 100.0, "threads_unresolved_on_merged": 5, "by_category": []},
            "skill_table": [],
            "skill_recommendations": [by_tgt["pre-push unanswered-thread guard"], by_tgt["unused-proj"]],
        }
        s2 = build_snapshot(agg2, repo_paths=[proj_repo], snapshot_id="s-curr")
        s2["recorded_at"] = "2026-12-01T11:00:00+00:00"
        d = diff_snapshots(s1, s2, repo_paths=[proj_repo])
        acc = {r["target"]: r for r in d["accountability"]}
        assert acc["unused-global"]["status"] == "implemented_verified" and acc["unused-global"]["metric"]["curr"] == 0, acc["unused-global"]
        assert acc["pre-push guard (evidence-overclaim)"]["status"] == "resolved_externally", acc["pre-push guard (evidence-overclaim)"]
        assert acc["pre-push unanswered-thread guard"]["evidence"] == ["tracked via PR review threads"], acc["pre-push unanswered-thread guard"]
        d_html = render_diff_accountability_card({"diff_from_prev": d})
        assert "evidence-overclaim catches/PR: 4.00 -&gt; 0.00" in d_html, d_html
        assert "unanswered threads: 100.0% -&gt; 100.0%" in d_html, d_html
        assert "on disk: 2.0 KB -&gt; removed" in d_html, d_html
        assert "Global (claude)" in d_html and "Project (my-app)" in d_html, d_html

        # Volume-shrink guard: fewer raw catches across fewer PRs (20 PRs/4 catches=0.20/PR -> 2 PRs/1 catch=0.50/PR
        # or 2 PRs/0 catches below the 5-PR sample floor) must NOT falsely verify resolved_externally!
        s_vol1 = build_snapshot(
            {
                **agg1,
                "review_escapes": {"prs_reviewed": 20, "unanswered_pct": 50.0, "by_category": [{"category": "evidence-overclaim", "p0": 0, "p1": 0, "p2": 4}]},
                "skill_recommendations": [eo_rec],
            },
            repo_paths=[proj_repo], snapshot_id="sv1",
        )
        s_vol1["recorded_at"] = "2026-12-01T10:00:00+00:00"
        s_vol2_worse = build_snapshot(
            {
                **agg1,
                "review_escapes": {"prs_reviewed": 2, "unanswered_pct": 50.0, "by_category": [{"category": "evidence-overclaim", "p0": 0, "p1": 0, "p2": 1}]},
                "skill_recommendations": [eo_rec],
            },
            repo_paths=[proj_repo], snapshot_id="sv2w",
        )
        s_vol2_worse["recorded_at"] = "2026-12-03T10:00:00+00:00"
        d_vw = diff_snapshots(s_vol1, s_vol2_worse, repo_paths=[proj_repo])
        assert d_vw["accountability"][0]["status"] == "not_done" and d_vw["accountability"][0]["metric"]["curr"] == 0.5, d_vw["accountability"]
        s_vol2_small = build_snapshot(
            {
                **agg1,
                "review_escapes": {"prs_reviewed": 2, "unanswered_pct": 50.0, "by_category": []},
                "skill_recommendations": [eo_rec],
            },
            repo_paths=[proj_repo], snapshot_id="sv2s",
        )
        s_vol2_small["recorded_at"] = "2026-12-03T10:00:00+00:00"
        d_vs = diff_snapshots(s_vol1, s_vol2_small, repo_paths=[proj_repo])
        assert d_vs["accountability"][0]["status"] == "not_done", d_vs["accountability"]

        # --no-github-cache (review_escapes=None) must NOT falsely mark review_cat:* resolved_externally as 4 -> 0!
        s2_norev = build_snapshot({**agg2, "review_escapes": None, "skill_recommendations": []}, repo_paths=[proj_repo], snapshot_id="s-norev")
        s2_norev["recorded_at"] = "2026-12-01T11:00:00+00:00"
        assert s2_norev["review_cat_counts"] is None, s2_norev
        d_norev = diff_snapshots(s1, s2_norev, repo_paths=[proj_repo])
        acc_nr = {r["target"]: r for r in d_norev["accountability"]}
        assert acc_nr["pre-push guard (evidence-overclaim)"]["status"] == "no_longer_flagged" and acc_nr["pre-push guard (evidence-overclaim)"]["metric"]["curr"] is None, acc_nr

        # review_unanswered_pct improvement (100% -> 10%) verifies resolved_externally (kills wrong direction/margin).
        s2_unans = build_snapshot(
            {**agg2, "review_escapes": {"prs_reviewed": 5, "unanswered_pct": 10.0, "threads_unresolved_on_merged": 1, "by_category": []}, "skill_recommendations": []},
            repo_paths=[proj_repo], snapshot_id="s-unans",
        )
        s2_unans["recorded_at"] = "2026-12-01T11:00:00+00:00"
        d_unans = diff_snapshots(s1, s2_unans, repo_paths=[proj_repo])
        acc_u = {r["target"]: r for r in d_unans["accountability"]}
        assert acc_u["pre-push unanswered-thread guard"]["status"] == "resolved_externally", acc_u

        # Deleting a REMOVE skill that still has historical skill_table loads marks implemented_verified (target skill removed),
        # while a ghost skill never on disk (prev=None) stays curr=None (never "removed").
        os.remove(os.path.join(proj_sk, "SKILL.md"))
        s2_hist = build_snapshot(
            {**agg2, "skill_table": [{"skill": "unused-proj", "mined_loads": 8, "hook_loads": 0}], "skill_recommendations": []},
            repo_paths=[proj_repo], snapshot_id="s-hist",
        )
        s2_hist["recorded_at"] = "2026-12-01T11:00:00+00:00"
        d_hist = diff_snapshots(s1, s2_hist, repo_paths=[proj_repo])
        acc_h = {r["target"]: r for r in d_hist["accountability"]}
        assert acc_h["unused-proj"]["status"] == "implemented_verified" and "target skill removed" in acc_h["unused-proj"]["evidence"], acc_h["unused-proj"]
        s_g1 = build_snapshot({**agg1, "skill_recommendations": [{"action": "remove", "target": "ghost-skill", "reason": "0"}]}, repo_paths=[proj_repo], snapshot_id="sg1")
        s_g1["recorded_at"] = "2026-12-01T10:00:00+00:00"
        s_g2 = build_snapshot({**agg1, "skill_recommendations": [{"action": "remove", "target": "ghost-skill", "reason": "0"}]}, repo_paths=[proj_repo], snapshot_id="sg2")
        s_g2["recorded_at"] = "2026-12-03T10:00:00+00:00"
        d_g = diff_snapshots(s_g1, s_g2, repo_paths=[proj_repo])
        assert d_g["accountability"][0]["status"] == "not_done" and d_g["accountability"][0]["metric"]["curr"] is None, d_g["accountability"][0]
    finally:
        if prev_env is None:
            os.environ.pop("DEBRIEF_SKILLS_DIRS", None)
        else:
            os.environ["DEBRIEF_SKILLS_DIRS"] = prev_env
PY
then
	ok "skill scope/location, .system REMOVE exclusion, plain-English PR-review recs, and domain-accurate Diff metrics"
else
	no "skill scope/location, PR-review clarity, and Diff metrics"
fi

echo ""
echo "debrief-report-accuracy: ${PASS} passed, ${FAIL} failed"
[ "${FAIL}" -eq 0 ]
