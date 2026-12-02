#!/usr/bin/env bash
# scripts/tests/test-debrief-diagnosis.sh — Wave D2: Honest Routing (INVESTIGATE vs ESCALATE),
# Cost-of-Mistake ADD_CHECK, Frontmatter-Aware CREATE_HOOK, Failure Proof Packets, & Rendering.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
LIB="${ROOT}/scripts/lib"
DEBRIEF="${ROOT}/scripts/debrief.sh"

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); echo "ok - $1"; }
no() { FAIL=$((FAIL + 1)); echo "not ok - $1"; }

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

# 1. classify_model_tier_with_source + Honest cost-of-mistake ADD_CHECK gating.
if python3 -B - "${LIB}" "${WORK}" <<'PYEOF'
import json
import os
import sys

sys.path.insert(0, sys.argv[1])
work = sys.argv[2]

from debrief_routing import (
    classify_model_tier,
    classify_model_tier_with_source,
    compute_routing_scorecard,
)

# 1a. Tier source classification: override vs heuristic vs unknown
tier_file = os.path.join(work, "tiers.json")
with open(tier_file, "w", encoding="utf-8") as fh:
    json.dump({"my-cheap-model": "fast", "gemini-3-flash": "fast"}, fh)

os.environ.pop("DEBRIEF_MODEL_TIERS_FILE", None)
assert classify_model_tier_with_source("gemini-3-flash") == ("fast", "heuristic")
assert classify_model_tier("gemini-3-flash") == "fast"
assert classify_model_tier_with_source("claude-opus-4-6") == ("frontier", "heuristic")
assert classify_model_tier_with_source("mystery-model-x") == ("unknown", "unknown")
assert classify_model_tier_with_source("") == ("unknown", "unknown")

assert classify_model_tier_with_source("my-cheap-model", overrides={"my-cheap-model": "fast"}) == ("fast", "override")
os.environ["DEBRIEF_MODEL_TIERS_FILE"] = tier_file
assert classify_model_tier_with_source("gemini-3-flash") == ("fast", "override")
os.environ.pop("DEBRIEF_MODEL_TIERS_FILE", None)

# 1b. Heuristic-fast session with PASSING checks (check_runs > 0, check_failures == 0, escaped_prs == 0)
# MUST NOT be flagged in unchecked_side_effects or trigger ADD_CHECK!
metas_pass = {
    "agy__pass-1": {
        "id": "pass-1", "harness": "agy",
        "primary_model": "gemini-3-flash", "model_tier": "fast",
        "task_shape": "multi_file_impl", "tokens_in": 2000, "tokens_out": 400,
        "tool_calls": 10, "tools": {"edit_file": 4, "run_command": 6}, "errors": {},
        "check_runs": {"test": 2, "lint": 1}, "check_failures": {}, "check_failures_total": 0,
        "has_side_effects": True,
        "side_effects": [{"kind": "git_push", "command": "git push", "tier": "fast"}],
        "checked_by_stronger_tier": False,
    },
    "agy__pro-1": {
        "id": "pro-1", "harness": "agy",
        "primary_model": "gemini-2.5-pro", "model_tier": "frontier",
        "task_shape": "planning_or_review", "tokens_in": 3000, "tokens_out": 500,
        "tool_calls": 4, "tools": {"read_file": 4}, "errors": {},
    },
}
sc_pass = compute_routing_scorecard(metas_pass)
assert sc_pass["unchecked_side_effects_count"] == 0, sc_pass["unchecked_side_effects"]
assert not any(r["action"] == "ADD_CHECK" for r in sc_pass["recommendations"]), sc_pass["recommendations"]
row_pass = next(r for r in sc_pass["by_shape_model"] if r["model"] == "gemini-3-flash")
assert row_pass["tier_source"] == "heuristic", row_pass

# 1c. Heuristic-fast session with 0 checks OR check failures DOES trigger neutral cost-of-mistake ADD_CHECK
# WITHOUT suggesting a stronger-tier model (even when gemini-2.5-pro is observed in agy!).
metas_unverified = {
    "agy__nocheck-1": {
        "id": "nocheck-1", "harness": "agy",
        "primary_model": "gemini-3-flash", "model_tier": "fast",
        "task_shape": "multi_file_impl", "tokens_in": 2000, "tokens_out": 400,
        "tool_calls": 5, "tools": {"run_command": 5}, "errors": {},
        "check_runs": {}, "check_failures": {}, "check_failures_total": 0,
        "has_side_effects": True,
        "side_effects": [{"kind": "git_push", "command": "git push", "tier": "fast"}],
        "checked_by_stronger_tier": False,
    },
    "agy__failcheck-2": {
        "id": "failcheck-2", "harness": "agy",
        "primary_model": "gemini-3-flash", "model_tier": "fast",
        "task_shape": "multi_file_impl", "tokens_in": 2000, "tokens_out": 400,
        "tool_calls": 6, "tools": {"run_command": 6}, "errors": {"run_command": 1},
        "check_runs": {"test": 2}, "check_failures": {"test": 1}, "check_failures_total": 1,
        "has_side_effects": True,
        "side_effects": [{"kind": "git_push", "command": "git push", "tier": "fast"}],
        "checked_by_stronger_tier": False,
        "failure_evidence": [
            {"tool": "run_command", "category": "File Not Found", "command": "cat missing.txt", "reason": "No such file", "count": 5, "recovered": 5},
            {"tool": "run_command", "category": "Command Failed", "command": "pytest -q", "reason": "AssertionError: 1 != 2", "count": 2, "recovered": 1},
        ],
    },
    "agy__checked-other": {
        "id": "checked-other", "harness": "agy",
        "primary_model": "gemini-3-flash", "model_tier": "fast",
        "task_shape": "multi_file_impl", "tokens_in": 2000, "tokens_out": 400,
        "tool_calls": 6, "tools": {"run_command": 6}, "errors": {"run_command": 3},
        "check_runs": {"test": 2}, "check_failures": {}, "check_failures_total": 0,
        "has_side_effects": True,
        "side_effects": [{"kind": "git_push", "command": "git push", "tier": "fast"}],
        "checked_by_stronger_tier": True,
        "failure_evidence": [
            {"tool": "run_command", "category": "Command Failed", "command": "other-checked-cmd", "reason": "must not leak into ADD_CHECK", "count": 9, "recovered": 0},
        ],
    },
    "agy__pro-obs": {
        "id": "pro-obs", "harness": "agy",
        "primary_model": "gemini-2.5-pro", "model_tier": "frontier",
        "task_shape": "planning_or_review", "tokens_in": 3000, "tokens_out": 500,
        "tool_calls": 4, "tools": {"read_file": 4}, "errors": {},
    },
}
fe_unv = {
    "by_shape_model": {
        "agy|multi_file_impl|gemini-3-flash": [
            {"tool": "run_command", "category": "File Not Found", "command": "cat missing.txt", "reason": "No such file", "count": 5, "recovered": 5},
            {"tool": "run_command", "category": "Command Failed", "command": "other-checked-cmd", "reason": "must not leak into ADD_CHECK", "count": 9, "recovered": 0},
            {"tool": "run_command", "category": "Command Failed", "command": "pytest -q", "reason": "AssertionError: 1 != 2", "count": 2, "recovered": 1},
        ]
    }
}
sc_unv = compute_routing_scorecard(metas_unverified, failure_evidence=fe_unv)
assert sc_unv["unchecked_side_effects_count"] == 2, sc_unv["unchecked_side_effects"]
ac = next(r for r in sc_unv["recommendations"] if r["action"] == "ADD_CHECK")
assert ac["tier_source"] == "heuristic", ac
assert "Add a pre-action check, verification command, or hook gate within agy before gemini-3-flash executes git push." == ac["suggestion"], ac["suggestion"]
assert "gemini-2.5-pro" not in ac["suggestion"], f"heuristic tier must NOT suggest stronger model: {ac['suggestion']}"
ep = ac["evidence_packet"]
assert ep["tier_source"] == "heuristic" and ep["check_runs"] == 2 and ep["check_failures"] == 1, ep
assert ep["sample_sessions"] == ["failcheck-2", "nocheck-1"], ep
assert len(ep["top_failures"]) == 1 and ep["top_failures"][0]["command"] == "pytest -q", ep["top_failures"]

# 1d. Heuristic-fast session with passing checks BUT a PR review escape DOES trigger ADD_CHECK.
sc_esc_se = compute_routing_scorecard(
    metas_pass,
    review_escapes={"per_session": {"agy__pass-1": {"real_escape_prs": 1, "real_p1": 1}}},
)
assert sc_esc_se["unchecked_side_effects_count"] == 1, sc_esc_se["unchecked_side_effects"]
assert any(r["action"] == "ADD_CHECK" for r in sc_esc_se["recommendations"]), sc_esc_se["recommendations"]

# 1e. Explicit DEBRIEF_MODEL_TIERS_FILE override 'fast' DOES trigger ADD_CHECK even with passing checks,
# AND suggests the observed stronger-tier model in that harness!
os.environ["DEBRIEF_MODEL_TIERS_FILE"] = tier_file
try:
    sc_ov = compute_routing_scorecard(metas_pass)
finally:
    os.environ.pop("DEBRIEF_MODEL_TIERS_FILE", None)
assert sc_ov["unchecked_side_effects_count"] == 1, sc_ov["unchecked_side_effects"]
ac_ov = next(r for r in sc_ov["recommendations"] if r["action"] == "ADD_CHECK")
assert ac_ov["tier_source"] == "override", ac_ov
assert "(e.g. gemini-2.5-pro)" in ac_ov["suggestion"], ac_ov["suggestion"]
assert ac_ov["evidence_packet"]["tier_source"] == "override", ac_ov["evidence_packet"]
row_ov = next(r for r in sc_ov["by_shape_model"] if r["model"] == "gemini-3-flash")
assert row_ov["tier_source"] == "override", row_ov
PYEOF
then
	ok "classify_model_tier_with_source and honest cost-of-mistake ADD_CHECK (verified-by-checks vs unverified vs override)"
else
	no "classify_model_tier_with_source and honest cost-of-mistake ADD_CHECK (verified-by-checks vs unverified vs override)"
fi

# 2. Hard split: Causal ESCALATE vs Observational INVESTIGATE, higher-tier guard, and TDD low-error-rate guard.
if python3 -B - "${LIB}" <<'PYEOF'
import sys

sys.path.insert(0, sys.argv[1])
from debrief_routing_scorecard import compute_routing_scorecard

# 2a. ESCALATE NEVER fires when no higher-tier model exists in the harness -> emits INVESTIGATE instead!
metas_no_higher = {
    f"agy__solo-{i}": {
        "id": f"solo-{i:02d}-abcdef123456", "harness": "agy",
        "primary_model": "gemini-3-flash", "model_tier": "fast",
        "task_shape": "debugging", "tokens_in": 4000, "tokens_out": 800,
        "tool_calls": 10, "tools": {"run_command": 10}, "errors": {"run_command": 2},
        "non_path_errors": 2,
        "check_runs": {"test": 3}, "check_failures": {"test": 2}, "check_failures_total": 2, "check_retry_loops": 1,
    }
    for i in range(5)
}
facets_no_higher = {k: {"outcome": "not_achieved"} for k in metas_no_higher}
fe_no_higher = {
    "by_shape_model": {
        "agy|debugging|gemini-3-flash": [
            {"tool": "run_command", "category": "File Not Found", "command": "cat missing", "reason": "No such file", "count": 9, "recovered": 9},
            {"tool": "run_command", "category": "Command Failed", "command": "go test ./...", "reason": "FAIL pkg/auth", "count": 6, "recovered": 4},
        ]
    }
}
sc_nh = compute_routing_scorecard(metas_no_higher, facets=facets_no_higher, failure_evidence=fe_no_higher)
assert not any(r["action"] == "ESCALATE" for r in sc_nh["recommendations"]), sc_nh["recommendations"]
inv_nh = next(r for r in sc_nh["recommendations"] if r["action"] == "INVESTIGATE")
assert inv_nh["priority"] == "P2", inv_nh
assert "No higher-tier model was observed in agy" in inv_nh["suggestion"], inv_nh["suggestion"]
ep_nh = inv_nh["evidence_packet"]
assert ep_nh["higher_tier_available"] is False, ep_nh
assert ep_nh["check_runs"] == 15 and ep_nh["check_failures"] == 10 and ep_nh["check_retry_loops"] == 5, ep_nh
assert ep_nh["tier_source"] == "heuristic", ep_nh
assert len(ep_nh["sample_sessions"]) == 3 and all(len(s) <= 12 for s in ep_nh["sample_sessions"]), ep_nh
assert len(ep_nh["top_failures"]) == 1 and ep_nh["top_failures"][0]["command"] == "go test ./...", ep_nh["top_failures"]
assert sc_nh["by_shape_model"][0]["top_failures"] == ep_nh["top_failures"]

# 2b. Low error-rate long TDD session (3.9 non-path errors/sess on 1000 tool calls = 0.4% error rate, 0 check failures)
# MUST NOT trigger ESCALATE or INVESTIGATE!
metas_tdd = {
    f"claude__tdd-{i}": {
        "id": f"tdd-{i}", "harness": "claude",
        "primary_model": "claude-haiku-4-5", "model_tier": "fast",
        "task_shape": "multi_file_impl", "tokens_in": 50000, "tokens_out": 10000,
        "tool_calls": 1000, "tools": {"Bash": 500, "Edit": 500}, "errors": {"Bash": 4},
        "non_path_errors": 4,
        "check_runs": {"test": 20}, "check_failures": {}, "check_failures_total": 0, "check_retry_loops": 0,
    }
    for i in range(4)
}
metas_tdd["claude__opus-obs"] = {
    "id": "opus-obs", "harness": "claude",
    "primary_model": "claude-opus-4-6", "model_tier": "frontier",
    "task_shape": "planning_or_review", "tokens_in": 3000, "tokens_out": 500,
    "tool_calls": 5, "tools": {"Read": 5}, "errors": {},
}
sc_tdd = compute_routing_scorecard(metas_tdd)
assert not any(r["action"] in ("ESCALATE", "INVESTIGATE") for r in sc_tdd["recommendations"]), sc_tdd["recommendations"]

# 2c. Observational PR review escapes without causal proof emit INVESTIGATE (NOT ESCALATE), even when stronger model exists!
metas_obs = {
    f"claude__obs-{i}": {
        "id": f"obs-{i}", "harness": "claude",
        "primary_model": "claude-haiku-4-5", "model_tier": "fast",
        "task_shape": "multi_file_impl", "tokens_in": 4000, "tokens_out": 600,
        "tool_calls": 20, "tools": {"Edit": 10, "Read": 10}, "errors": {},
        "non_path_errors": 0,
        "check_runs": {"test": 2}, "check_failures": {}, "check_failures_total": 0, "check_retry_loops": 0,
        "branches": [f"feat/obs-{i}"],
    }
    for i in range(3)
}
metas_obs["claude__sonnet-obs"] = {
    "id": "sonnet-obs", "harness": "claude",
    "primary_model": "claude-sonnet-4-6", "model_tier": "standard",
    "task_shape": "planning_or_review", "tokens_in": 3000, "tokens_out": 500,
    "tool_calls": 4, "tools": {"Read": 4}, "errors": {},
}
rev_obs = {"per_session": {"claude__obs-0": {"real_escape_prs": 1, "real_p1": 1}}}
fe_obs = {
    "by_shape_model": {
        "claude|multi_file_impl|claude-haiku-4-5": [
            {"tool": "bash", "category": "Command Failed", "command": "npm run lint", "reason": "unused var", "count": 2, "recovered": 2},
        ]
    }
}
sc_obs = compute_routing_scorecard(metas_obs, review_escapes=rev_obs, failure_evidence=fe_obs)
assert not any(r["action"] == "ESCALATE" for r in sc_obs["recommendations"]), sc_obs["recommendations"]
inv_obs = next(r for r in sc_obs["recommendations"] if r["action"] == "INVESTIGATE")
assert inv_obs["evidence_packet"]["higher_tier_available"] is True, inv_obs["evidence_packet"]
assert inv_obs["evidence_packet"]["review_escapes"] == 1, inv_obs["evidence_packet"]
assert inv_obs["evidence_packet"]["top_failures"][0]["command"] == "npm run lint", inv_obs["evidence_packet"]

# 2d. Causal proof (check failures WITH observed higher-tier model) DOES emit ESCALATE,
# and sort order is ADD_CHECK < ESCALATE < INVESTIGATE < DOWNGRADE!
metas_mix = {}
facets_mix = {}
# ADD_CHECK
metas_mix["claude__se-0"] = {
    "id": "se-0", "harness": "claude",
    "primary_model": "claude-haiku-4-5", "model_tier": "fast",
    "task_shape": "irreversible_side_effect", "tool_calls": 2, "errors": {},
    "check_runs": {}, "side_effects": [{"kind": "git_push", "command": "git push", "tier": "fast"}],
    "checked_by_stronger_tier": False,
}
# Causal ESCALATE (check failures + observed sonnet/opus in claude)
for i in range(3):
    metas_mix[f"claude__cf-{i}"] = {
        "id": f"cf-{i}", "harness": "claude",
        "primary_model": "claude-haiku-4-5", "model_tier": "fast",
        "task_shape": "debugging", "tool_calls": 8, "errors": {"Bash": 2},
        "non_path_errors": 2, "check_runs": {"test": 2}, "check_failures": {"test": 2},
        "check_failures_total": 2, "check_retry_loops": 1,
    }
# Observational INVESTIGATE (high np_rate >= 15% only, 0 check failures)
for i in range(3):
    metas_mix[f"claude__inv-{i}"] = {
        "id": f"inv-{i}", "harness": "claude",
        "primary_model": "claude-haiku-4-5", "model_tier": "fast",
        "task_shape": "single_file_impl", "tool_calls": 10, "errors": {"Bash": 2},
        "non_path_errors": 2, "check_runs": {}, "check_failures": {}, "check_failures_total": 0,
    }
# Clean DOWNGRADE (frontier opus on lookup_read_only, 5/5 facets)
for i in range(5):
    k = f"claude__dg-{i}"
    metas_mix[k] = {
        "id": f"dg-{i}", "harness": "claude",
        "primary_model": "claude-opus-4-6", "model_tier": "frontier",
        "task_shape": "lookup_read_only", "tool_calls": 4, "errors": {},
    }
    facets_mix[k] = {"outcome": "fully_achieved"}
sc_mix = compute_routing_scorecard(metas_mix, facets=facets_mix)
act_order = [r["action"] for r in sc_mix["recommendations"]]
assert act_order == ["ADD_CHECK", "ESCALATE", "INVESTIGATE", "DOWNGRADE"], act_order
esc_rec = next(r for r in sc_mix["recommendations"] if r["action"] == "ESCALATE")
assert "(e.g. claude-opus-4-6)" in esc_rec["suggestion"], esc_rec
PYEOF
then
	ok "hard split: causal ESCALATE vs observational INVESTIGATE, higher-tier guard, TDD low-rate guard, and sort order"
else
	no "hard split: causal ESCALATE vs observational INVESTIGATE, higher-tier guard, TDD low-rate guard, and sort order"
fi

# 3. Frontmatter-aware CREATE_HOOK vs guard-hook tuning vs weak/missing frontmatter & failure-backed skill MODIFY.
if python3 -B - "${LIB}" <<'PYEOF'
import sys

sys.path.insert(0, sys.argv[1])
from debrief_insights import build_skill_recommendations

skill_table = [
    # Strong frontmatter, NO guard hook, high nudged loads -> CREATE_HOOK!
    {"skill": "strong-unguarded", "mined_loads": 8, "hook_loads": 5, "forced_pct": 60.0,
     "estimated_context_tax_tokens": 1000, "error_rate_per_session": 0.4, "papercut_open": 0, "redirect_interjections": 0},
    # Strong frontmatter, HAS guard hook, high nudged loads -> MODIFY (tune existing guard hook, NOT rewrite frontmatter!)
    {"skill": "strong-guarded", "mined_loads": 8, "hook_loads": 5, "forced_pct": 40.0,
     "estimated_context_tax_tokens": 1000, "error_rate_per_session": 0.5, "papercut_open": 0, "redirect_interjections": 0},
    # Weak frontmatter, high nudged loads -> MODIFY (tighten frontmatter, citing weak state)
    {"skill": "weak-fm-skill", "mined_loads": 8, "hook_loads": 4, "forced_pct": 50.0,
     "estimated_context_tax_tokens": 1000, "error_rate_per_session": 2.6, "papercut_open": 0, "redirect_interjections": 0},
    # Missing frontmatter, high nudged loads -> MODIFY (tighten frontmatter, citing missing state)
    {"skill": "missing-fm-skill", "mined_loads": 6, "hook_loads": 4, "forced_pct": 50.0,
     "estimated_context_tax_tokens": 1000, "error_rate_per_session": 0.2, "papercut_open": 0, "redirect_interjections": 0},
]
skill_inventory = {
    "strong-unguarded": {
        "bytes": 2400, "has_frontmatter": True, "description": "Use when deploying releases or modifying helm charts.",
        "description_words": 16, "has_trigger_cues": True, "frontmatter_quality": "strong",
        "has_guard_hook": False, "guard_hooks": [], "hook_demand_blocks": 0,
    },
    "strong-guarded": {
        "bytes": 2200, "has_frontmatter": True, "description": "Use when editing Go code under internal/.",
        "description_words": 14, "has_trigger_cues": True, "frontmatter_quality": "strong",
        "has_guard_hook": True, "guard_hooks": ["go-skill-guard.sh"], "hook_demand_blocks": 7,
    },
    "weak-fm-skill": {
        "bytes": 900, "has_frontmatter": True, "description": "Helper for database tasks.",
        "description_words": 4, "has_trigger_cues": False, "frontmatter_quality": "weak",
        "has_guard_hook": False, "guard_hooks": [], "hook_demand_blocks": 0,
    },
    "missing-fm-skill": {
        "bytes": 600, "has_frontmatter": False, "description": "",
        "description_words": 0, "has_trigger_cues": False, "frontmatter_quality": "missing",
        "has_guard_hook": False, "guard_hooks": [], "hook_demand_blocks": 0,
    },
    "demand-only-strong": {
        "bytes": 1800, "has_frontmatter": True, "description": "Use when running production migrations.",
        "description_words": 12, "has_trigger_cues": True, "frontmatter_quality": "strong",
        "has_guard_hook": False, "guard_hooks": [], "hook_demand_blocks": 4,
    },
}
failure_evidence = {
    "by_skill": {
        "weak-fm-skill": [
            {"tool": "read", "category": "File Not Found", "command": "read", "reason": "ENOENT", "count": 9, "recovered": 9},
            {"tool": "bash", "category": "Command Failed", "command": "psql -f migrate.sql", "reason": "relation exists", "count": 4, "recovered": 2},
            {"tool": "bash", "category": "Edit Failed", "command": "edit", "reason": "old string not found", "count": 3, "recovered": 3},
            {"tool": "bash", "category": "Timeout", "command": "pg_dump", "reason": "timed out", "count": 1, "recovered": 0},
        ]
    }
}

recs = build_skill_recommendations(
    skill_table, [], {}, {}, days_active=7,
    skill_inventory=skill_inventory, failure_evidence=failure_evidence,
)
by_tgt = {(r["action"], r["target"]): r for r in recs}

# Strong + no guard hook -> create_hook with frontmatter proof
assert ("create_hook", "strong-unguarded") in by_tgt, recs
assert ("modify", "strong-unguarded") not in by_tgt, recs
ch = by_tgt[("create_hook", "strong-unguarded")]
assert "strong SKILL.md frontmatter (16 words with trigger cues)" in ch["reason"], ch["reason"]
assert "PreToolUse or UserPromptSubmit hook" in ch["suggestion"], ch["suggestion"]
assert ch["frontmatter"]["frontmatter_quality"] == "strong", ch

# Inventory-only repeated guard-hook demand without guard hook -> create_hook
assert ("create_hook", "demand-only-strong") in by_tgt, recs

# Strong + existing guard hook -> modify suggesting guard hook tuning / subagent briefs (NOT rewriting frontmatter!)
assert ("modify", "strong-guarded") in by_tgt, recs
sg = by_tgt[("modify", "strong-guarded")]
assert "go-skill-guard.sh" in sg["suggestion"] and "subagent briefs" in sg["suggestion"], sg["suggestion"]
assert "tighten frontmatter" not in sg["suggestion"].lower(), sg["suggestion"]

# Weak frontmatter -> modify tightening frontmatter + citing weak state + attached top 2 non-FNF evidence_failures
assert ("modify", "weak-fm-skill") in by_tgt, recs
wf = by_tgt[("modify", "weak-fm-skill")]
assert "weak: 4 words, no trigger cues" in wf["reason"], wf["reason"]
assert "tighten frontmatter description trigger keywords" in wf["suggestion"].lower(), wf["suggestion"]
ev_f = wf.get("evidence_failures") or []
assert len(ev_f) == 2, ev_f
assert all(f["category"] != "File Not Found" for f in ev_f), ev_f
assert ev_f[0] == {
    "command": "psql -f migrate.sql",
    "reason": "relation exists",
    "category": "Command Failed",
    "count": 4,
    "recovered": 2,
}, ev_f

# Missing frontmatter -> modify citing missing state
assert ("modify", "missing-fm-skill") in by_tgt, recs
mf = by_tgt[("modify", "missing-fm-skill")]
assert "missing" in mf["reason"] and "tighten frontmatter" in mf["suggestion"].lower(), mf
PYEOF
then
	ok "frontmatter-aware CREATE_HOOK, guard-hook tuning, weak/missing frontmatter, and skill MODIFY evidence_failures"
else
	no "frontmatter-aware CREATE_HOOK, guard-hook tuning, weak/missing frontmatter, and skill MODIFY evidence_failures"
fi

# 4. Rendering across HTML, CSS, Agent Brief (JSON & Markdown), terminal summary, and 01 Summary fallback (XSS-safe, jargon-free).
if python3 -B - "${LIB}" "${ROOT}" <<'PYEOF'
import sys

sys.path.insert(0, sys.argv[1])
root = sys.argv[2]

from debrief_agent_brief import build_agent_brief, format_agent_brief_markdown
from debrief_briefing import build_fallback_at_a_glance
from debrief_insights import render_skill_recommendations_card
from debrief_render_routing import render_model_routing_card
from debrief_summary import format_terminal_summary

css = open(f"{root}/scripts/assets/report.css", encoding="utf-8").read()
for cls in (".rec-action-create_hook", ".rec-action-investigate", ".rec-proof"):
    assert cls in css, f"missing CSS class {cls} in report.css"

agg = {
    "meta": {
        "from": "2026-11-01", "to": "2026-11-10", "days_active": 10,
        "harnesses": ["agy", "claude"], "total_sessions": 8, "top_level_sessions": 8, "facets_analyzed": 0,
    },
    "by_harness": {"agy": {"sessions": 8, "prompts": 16, "tool_calls": 80, "errors": 6}},
    "charts": {"outcomes": {}, "tool_error_categories": {"Command Failed": 6}},
    "model_routing": {
        "sessions_analyzed": 8,
        "by_shape_model": [{
            "task_shape": "multi_file_impl", "harness": "agy", "model": "gemini-3-flash",
            "model_tier": "fast", "tier_source": "heuristic", "sessions": 5, "avg_tokens": 2000,
            "error_rate": 0.2, "check_runs": 5, "check_failures": 2, "check_retry_loops": 1,
            "escalations": 0, "review_escapes": 1, "success_rate": None,
        }],
        "by_role_model": [],
        "escalations": {"escalation_rate_pct": 0.0, "sessions_with_escalation": 0, "up_count": 0, "down_count": 0, "pairs": []},
        "unchecked_side_effects": [], "unchecked_side_effects_count": 0,
        "overrouted_frontier_pct": 0.0,
        "recommendations": [{
            "action": "INVESTIGATE", "priority": "P2", "harness": "agy",
            "task_shape": "multi_file_impl", "model": "gemini-3-flash", "model_tier": "fast",
            "suggested_tier": None, "sessions": 5,
            "target": "agy:gemini-3-flash (multi_file_impl)",
            "reason": "5 fast-tier gemini-3-flash sessions in agy on multi_file_impl: 1 PR review escape(s).",
            "suggestion": "Inspect the failing commands, recovery counts, and PR escape classes before changing models.",
            "evidence_packet": {
                "top_failures": [
                    {"tool": "run_command", "category": "Command Failed", "command": "pytest <script>x()</script>",
                     "reason": "AssertionError <img src=x>", "count": 4, "recovered": 3},
                ],
                "check_runs": 5, "check_failures": 2, "check_retry_loops": 1,
                "non_path_error_rate_pct": 20.0, "review_escapes": 1,
                "tier_source": "heuristic", "higher_tier_available": False, "sample_sessions": ["s1", "s2"],
            },
        }],
    },
    "skill_recommendations": [
        {
            "action": "create_hook", "target": "deploy-guard",
            "reason": "50.0% nudged loads despite strong SKILL.md frontmatter (18 words with trigger cues); no trigger/guard hook enforces it.",
            "suggestion": "Create a PreToolUse or UserPromptSubmit hook to trigger or enforce this skill instead of rewriting its frontmatter.",
            "frontmatter": {
                "frontmatter_quality": "strong", "description_words": 18,
                "has_trigger_cues": True, "has_guard_hook": False, "guard_hooks": [],
            },
        },
        {
            "action": "modify", "target": "db-migrate",
            "reason": "2.40 errors/session.",
            "suggestion": "Add explicit verification commands and recovery steps.",
            "evidence_failures": [
                {"command": "psql <script>bad()</script>", "reason": "syntax error <b>1</b>", "category": "Command Failed", "count": 3, "recovered": 1},
            ],
        },
    ],
}

# 4a. Routing HTML card: INVESTIGATE badge, .rec-proof, check counts, XSS escaping
r_html = render_model_routing_card(agg)
assert "rec-action-investigate" in r_html and "INVESTIGATE" in r_html, r_html
assert 'class="rec-proof"' in r_html, r_html
assert "3 passed / 2 failed (5 run), 1 retry loop" in r_html, r_html
assert "<script>x()</script>" not in r_html and "&lt;script&gt;x()&lt;/script&gt;" in r_html, r_html
assert "<img src=x>" not in r_html and "&lt;img src=x&gt;" in r_html, r_html
assert "4&times;, 3 recovered" in r_html, r_html

# 4b. Skill recommendations HTML card: CREATE HOOK badge, .rec-proof, XSS escaping
s_html = render_skill_recommendations_card(agg)
assert "rec-action-create_hook" in s_html and "CREATE HOOK" in s_html, s_html
assert 'class="rec-proof"' in s_html, s_html
assert "frontmatter: strong (18w, trigger cues; no guard hook)" in s_html, s_html
assert "<script>bad()</script>" not in s_html and "&lt;script&gt;bad()&lt;/script&gt;" in s_html, s_html
assert "3&times;, 1 recovered" in s_html, s_html

# 4c. 01 Summary fallback: INVESTIGATE is NOT treated as model escalation in quick_wins;
# CREATE_HOOK IS surfaced in quick_wins in plain English (no raw underscores/jargon).
fb = build_fallback_at_a_glance(agg)
qw_joined = " ".join(fb["quick_wins"])
assert "Inspect the failing commands" not in qw_joined, f"INVESTIGATE leaked into quick_wins: {fb['quick_wins']}"
assert "Create hook for deploy-guard:" in qw_joined, fb["quick_wins"]
assert "create_hook" not in qw_joined and "evidence_packet" not in qw_joined and "tier_source" not in qw_joined, qw_joined

# 4d. Agent Brief (JSON + Markdown): surfaces INVESTIGATE with failure proof + skill_create_hook
brief = build_agent_brief(agg)
pa_by_kind = {a["kind"]: a for a in brief["priority_actions"]}
assert "model_routing_investigate" in pa_by_kind, brief["priority_actions"]
assert "Top failures: pytest <script>x()</script>: AssertionError <img src=x> (4x, 3 recovered)." in pa_by_kind["model_routing_investigate"]["evidence"]
assert "skill_create_hook" in pa_by_kind, brief["priority_actions"]
assert "skill_modify" in pa_by_kind and "3x, 1 recovered" in pa_by_kind["skill_modify"]["evidence"]
md = format_agent_brief_markdown(agg)
assert "[P2 · model_routing_investigate]" in md and "[P2 · skill_create_hook]" in md, md

# 4e. Terminal summary: surfaces [INVESTIGATE] with top failure proof and [CREATE HOOK]
term = format_terminal_summary(agg)
assert "[INVESTIGATE] agy:gemini-3-flash (multi_file_impl)" in term, term
assert "Top failure: pytest" in term and "4x, 3 recovered" in term, term
assert "[CREATE HOOK] deploy-guard" in term, term
assert "[CREATE_HOOK]" not in term, term
PYEOF
then
	ok "HTML, CSS, Agent Brief, terminal summary, and 01 Summary render INVESTIGATE/CREATE_HOOK/.rec-proof safely"
else
	no "HTML, CSS, Agent Brief, terminal summary, and 01 Summary render INVESTIGATE/CREATE_HOOK/.rec-proof safely"
fi

# 5. End-to-end CLI pipeline: debrief aggregate -> render -> summary wires failure_evidence & skill_inventory!
E2E_CACHE="${WORK}/e2e-cache"
E2E_SKILLS="${WORK}/e2e-skills"
E2E_LOG="${WORK}/e2e-usage.jsonl"
mkdir -p "${E2E_CACHE}/meta" "${E2E_SKILLS}/release-gate"
cat >"${E2E_SKILLS}/release-gate/SKILL.md" <<'EOF'
---
name: release-gate
description: "Use when cutting a release, publishing packages, or running deployment checks before shipping to production."
---
# Release Gate
Always verify checksums and run tests before pushing release tags.
EOF

NOW="$(python3 -B -c 'import time; print(int(time.time()))')"
python3 -B - "${E2E_CACHE}/meta" "${E2E_LOG}" "${NOW}" <<'PYEOF'
import json
import os
import sys

mdir, log_path, now = sys.argv[1], sys.argv[2], int(sys.argv[3])
for i in range(4):
    sid = f"e2e-agy-{i:02d}"
    with open(os.path.join(mdir, f"agy__{sid}.json"), "w", encoding="utf-8") as fh:
        json.dump({
            "meta_version": 13, "id": sid, "harness": "agy",
            "project": "/work/app", "workspaces": ["/work/app"],
            "first_ts": "2026-11-28T10:00:00Z", "last_ts": "2026-11-28T10:10:00Z",
            "first_epoch": now - 600, "last_epoch": now - 300, "source_mtime": now - 300,
            "prompts": 3, "tool_calls": 10,
            "tools": {"run_command": 6, "edit_file": 4},
            "errors": {"run_command": 2},
            "error_categories": {"Command Failed": 2},
            "non_path_errors": 2,
            "check_runs": {"test": 2}, "check_failures": {"test": 1},
            "check_failures_total": 1, "check_retry_loops": 0,
            "failure_evidence": [
                {"tool": "run_command", "category": "Command Failed", "command": "go test ./...",
                 "reason": "FAIL ./pkg/release", "count": 2, "recovered": 1, "models": {"gemini-3-flash": 2}},
            ],
            "tokens_in": 4000, "tokens_out": 800, "tokens_cache_read": 1000, "tokens_cache_write": 0,
            "primary_model": "gemini-3-flash", "model_tier": "fast",
            "task_shape": "debugging", "model_transitions": [],
            "side_effects": [], "has_side_effects": False, "checked_by_stronger_tier": False,
            "skill_loads": ["release-gate"],
        }, fh)

# 4 hook-loaded sessions with 2 forced (50% forced_pct >= 25%, hook_loads >= 3) -> CREATE_HOOK!
import datetime
ts_base = datetime.datetime.fromtimestamp(now - 500, tz=datetime.timezone.utc)
ts1 = ts_base.strftime("%Y-%m-%dT%H:%M:%SZ")
ts2 = (ts_base + datetime.timedelta(seconds=5)).strftime("%Y-%m-%dT%H:%M:%SZ")
with open(log_path, "w", encoding="utf-8") as fh:
    for i in range(4):
        sid = f"e2e-agy-{i:02d}"
        if i < 2:
            fh.write(json.dumps({"ts": ts1, "type": "nudge-block", "harness": "agy", "session": sid, "detail": {"skills": ["release-gate"]}}) + "\n")
        fh.write(json.dumps({"ts": ts2, "type": "skill-load", "harness": "agy", "session": sid, "detail": {"skill": "release-gate"}}) + "\n")
PYEOF

E2E_AGG="${WORK}/e2e-agg.json"
E2E_HTML="${WORK}/e2e-report.html"
bash "${DEBRIEF}" aggregate --days 30 --cache-dir "${E2E_CACHE}" --skills-dir "${E2E_SKILLS}" --log "${E2E_LOG}" --out "${E2E_AGG}" >/dev/null
E2E_SUM="$(bash "${DEBRIEF}" render --aggregate "${E2E_AGG}" --out "${E2E_HTML}" --no-snapshot)"

if python3 -B - "${E2E_AGG}" "${E2E_HTML}" "${E2E_SUM}" <<'PYEOF'
import json
import sys

agg = json.load(open(sys.argv[1], encoding="utf-8"))
html = open(sys.argv[2], encoding="utf-8").read()
summary = sys.argv[3]

# Routing: no higher-tier model in agy -> INVESTIGATE (never ESCALATE) with top_failures proof from failure_evidence!
mr_recs = agg["model_routing"]["recommendations"]
assert not any(r["action"] == "ESCALATE" for r in mr_recs), mr_recs
inv = next(r for r in mr_recs if r["action"] == "INVESTIGATE")
assert inv["evidence_packet"]["higher_tier_available"] is False, inv["evidence_packet"]
assert inv["evidence_packet"]["top_failures"][0]["command"] == "go test ./...", inv["evidence_packet"]

# Skill recs: strong frontmatter on release-gate + no guard hook + 50% forced -> CREATE_HOOK!
sk_recs = agg["skill_recommendations"]
assert any(r["action"] == "create_hook" and r["target"] == "release-gate" for r in sk_recs), sk_recs

# Rendered HTML & terminal summary carry both badges and proof strips
assert "rec-action-investigate" in html and "rec-action-create_hook" in html and 'class="rec-proof"' in html
assert "go test ./..." in html and "CREATE HOOK" in html
assert "[INVESTIGATE]" in summary and "[CREATE HOOK] release-gate" in summary, summary
PYEOF
then
	ok "end-to-end CLI aggregate -> render -> summary wires failure_evidence and skill_inventory into INVESTIGATE and CREATE_HOOK"
else
	no "end-to-end CLI aggregate -> render -> summary wires failure_evidence and skill_inventory into INVESTIGATE and CREATE_HOOK"
fi

# 6. Regression suite: dedupe/contradiction guards, awaiting_data, multi-model tier_source leak, CSS & jargon-free copy.
if python3 -B - "${LIB}" "${ROOT}" "${WORK}" <<'PYEOF'
import json
import os
import sys

sys.path.insert(0, sys.argv[1])
root = sys.argv[2]
work = sys.argv[3]

from debrief_agent_brief import format_agent_brief_markdown
from debrief_insights import build_skill_recommendations, render_skill_recommendations_card
from debrief_render_routing import render_model_routing_card
from debrief_routing_scorecard import compute_routing_scorecard

# 6a. Strong frontmatter + high nudge + error_rate_per_session >= 2.0 -> SINGLE create_hook rec
# (NO duplicate modify, carries BOTH frontmatter AND evidence_failures).
# 6b. Strong frontmatter + high nudge + failing A/B eval -> remove ONLY (NO contradictory create_hook).
# Also check HEAD regression wins over create_hook, and inventory-only awaiting_data is suppressed!
skill_table_reg = [
    {
        "skill": "hook-plus-errs", "mined_loads": 8, "hook_loads": 5, "forced_pct": 50.0,
        "estimated_context_tax_tokens": 1000, "error_rate_per_session": 2.75,
        "papercut_open": 0, "redirect_interjections": 0,
    },
    {
        "skill": "failing-eval-strong", "mined_loads": 8, "hook_loads": 5, "forced_pct": 60.0,
        "estimated_context_tax_tokens": 1000, "error_rate_per_session": 0.4,
        "papercut_open": 0, "redirect_interjections": 0,
        "eval_win_rate": 0.2, "eval_noise_band": 0.1,
    },
    {
        "skill": "regressed-strong", "mined_loads": 8, "hook_loads": 5, "forced_pct": 55.0,
        "estimated_context_tax_tokens": 1000, "error_rate_per_session": 0.3,
        "papercut_open": 0, "redirect_interjections": 0,
    },
]
skill_inv_reg = {
    "hook-plus-errs": {
        "bytes": 2000, "has_frontmatter": True, "description": "Use when deploying services or validating rollouts.",
        "description_words": 15, "has_trigger_cues": True, "frontmatter_quality": "strong",
        "has_guard_hook": False, "guard_hooks": [], "hook_demand_blocks": 0,
    },
    "failing-eval-strong": {
        "bytes": 2000, "has_frontmatter": True, "description": "Use when migrating schemas or seeding databases.",
        "description_words": 14, "has_trigger_cues": True, "frontmatter_quality": "strong",
        "has_guard_hook": False, "guard_hooks": [], "hook_demand_blocks": 0,
    },
    "regressed-strong": {
        "bytes": 2000, "has_frontmatter": True, "description": "Use when cutting tagged releases.",
        "description_words": 13, "has_trigger_cues": True, "frontmatter_quality": "strong",
        "has_guard_hook": False, "guard_hooks": [], "hook_demand_blocks": 0,
    },
    "inv-awaiting": {
        "bytes": 1600, "has_frontmatter": True, "description": "Use when running terraform apply.",
        "description_words": 14, "has_trigger_cues": True, "frontmatter_quality": "strong",
        "has_guard_hook": False, "guard_hooks": [], "hook_demand_blocks": 5,
    },
    "inv-weak-demand": {
        "bytes": 800, "has_frontmatter": True, "description": "Helper.",
        "description_words": 1, "has_trigger_cues": False, "frontmatter_quality": "weak",
        "has_guard_hook": False, "guard_hooks": [], "hook_demand_blocks": 4,
    },
}
cp_reg = {
    "skills": {
        "inv-awaiting": {"verdict": "awaiting_data", "edited_sha": "abc1234", "post": {"loads": 1}},
    }
}
pareto_reg = {
    "head_regressions": [
        {"skill": "regressed-strong", "harness": "claude", "head_sha": "deadbee", "dominated_by": ["111aaaa"]},
    ]
}
fe_reg = {
    "by_skill": {
        "hook-plus-errs": [
            {"tool": "bash", "category": "Command Failed", "command": "helm upgrade", "reason": "chart failed", "count": 3, "recovered": 1},
        ],
        "inv-weak-demand": [
            {"tool": "bash", "category": "Command Failed", "command": "make deploy", "reason": "exit 2", "count": 2, "recovered": 0},
        ],
    }
}
recs_reg = build_skill_recommendations(
    skill_table_reg, [], {}, {}, days_active=21,
    pareto=pareto_reg, changepoints=cp_reg,
    skill_inventory=skill_inv_reg, failure_evidence=fe_reg,
)

# (a) Single create_hook for hook-plus-errs, NO duplicate modify, carries BOTH frontmatter AND evidence_failures
hpe_recs = [r for r in recs_reg if r["target"] == "hook-plus-errs"]
assert len(hpe_recs) == 1 and hpe_recs[0]["action"] == "create_hook", hpe_recs
assert "2.75 errors/session" in hpe_recs[0]["reason"], hpe_recs[0]["reason"]
assert "PreToolUse or UserPromptSubmit hook" in hpe_recs[0]["suggestion"], hpe_recs[0]["suggestion"]
assert "add explicit verification commands" in hpe_recs[0]["suggestion"], hpe_recs[0]["suggestion"]
assert hpe_recs[0]["frontmatter"]["frontmatter_quality"] == "strong", hpe_recs[0]
assert hpe_recs[0]["evidence_failures"][0]["command"] == "helm upgrade", hpe_recs[0]

# (b) Failing A/B eval skill gets remove ONLY (NO contradictory create_hook)
fes_recs = [r for r in recs_reg if r["target"] == "failing-eval-strong"]
assert len(fes_recs) == 1 and fes_recs[0]["action"] == "remove", fes_recs

# HEAD regression wins over create_hook
rs_recs = [r for r in recs_reg if r["target"] == "regressed-strong"]
assert len(rs_recs) == 1 and rs_recs[0]["action"] == "modify" and "Pareto HEAD regression" in rs_recs[0]["reason"], rs_recs

# (c) Inventory-only skill with hook_demand_blocks >= 3 + awaiting_data -> suppressed
assert not any(r["target"] == "inv-awaiting" for r in recs_reg), recs_reg

# Inventory-only loop 1a modify attaches evidence_failures
iwd_recs = [r for r in recs_reg if r["target"] == "inv-weak-demand"]
assert len(iwd_recs) == 1 and iwd_recs[0]["action"] == "modify", iwd_recs
assert iwd_recs[0]["evidence_failures"][0]["command"] == "make deploy", iwd_recs[0]

# Empty guard_hooks with has_guard_hook=True renders "guard configured" (not trailing "guard: ")
guard_html = render_skill_recommendations_card({
    "skill_recommendations": [{
        "action": "modify", "target": "guarded-empty-list",
        "reason": "40% nudged loads.", "suggestion": "Tune existing guard hook.",
        "frontmatter": {
            "frontmatter_quality": "strong", "description_words": 15,
            "has_trigger_cues": True, "has_guard_hook": True, "guard_hooks": [],
        },
    }]
})
assert "guard configured" in guard_html and "guard: )" not in guard_html, guard_html

# (d) Multi-model session with overridden standard primary model + fast side effect with passing checks
# (tokens_by_model lacking fast model) -> se_tier_src == "unknown", NOT falsely flagged by primary model's override!
ov_file = os.path.join(work, "std-override.json")
with open(ov_file, "w", encoding="utf-8") as fh:
    json.dump({"my-custom-std": "standard", "my-ov-fast": "fast"}, fh)

metas_multi_pass = {
    "agy__mm-pass": {
        "id": "mm-pass", "harness": "agy",
        "primary_model": "my-custom-std", "model_tier": "standard",
        "tokens_by_model": {"my-custom-std": {"turns": 5, "input": 3000, "output": 500}},
        "model_transitions": [],
        "task_shape": "multi_file_impl", "tool_calls": 6, "errors": {},
        "check_runs": {"test": 2}, "check_failures": {}, "check_failures_total": 0,
        "has_side_effects": True,
        "side_effects": [{"kind": "git_push", "command": "git push", "tier": "fast"}],
        "checked_by_stronger_tier": False,
    },
    "agy__mm-nocheck": {
        "id": "mm-nocheck", "harness": "agy",
        "primary_model": "my-custom-std", "model_tier": "standard",
        "tokens_by_model": {"my-custom-std": {"turns": 5, "input": 3000, "output": 500}},
        "model_transitions": [],
        "task_shape": "multi_file_impl", "tool_calls": 4, "errors": {},
        "check_runs": {}, "check_failures": {}, "check_failures_total": 0,
        "has_side_effects": True,
        "side_effects": [{"kind": "git_push", "command": "git push", "tier": "fast"}],
        "checked_by_stronger_tier": False,
    },
    "agy__mm-trans-ov": {
        "id": "mm-trans-ov", "harness": "agy",
        "primary_model": "my-custom-std", "model_tier": "standard",
        "tokens_by_model": {"my-custom-std": {"turns": 5, "input": 3000, "output": 500}},
        "model_transitions": [{"from": "my-custom-std", "to": "my-ov-fast", "from_tier": "standard", "to_tier": "fast", "direction": "down"}],
        "task_shape": "multi_file_impl", "tool_calls": 6, "errors": {},
        "check_runs": {"test": 2}, "check_failures": {}, "check_failures_total": 0,
        "has_side_effects": True,
        "side_effects": [{"kind": "git_push", "command": "git push", "tier": "fast"}],
        "checked_by_stronger_tier": False,
    },
}
os.environ["DEBRIEF_MODEL_TIERS_FILE"] = ov_file
try:
    sc_mm = compute_routing_scorecard(
        metas_multi_pass,
        review_escapes={"per_session": {"agy__mm-nocheck": {"real_escape_prs": 1, "real_p1": 1}}},
    )
finally:
    os.environ.pop("DEBRIEF_MODEL_TIERS_FILE", None)

unck_by_id = {u["session_id"]: u for u in sc_mm["unchecked_side_effects"]}
assert "mm-pass" not in unck_by_id, f"primary standard override leaked onto fast side effect: {unck_by_id}"
assert "mm-nocheck" in unck_by_id and unck_by_id["mm-nocheck"]["tier_source"] == "unknown", unck_by_id
assert "mm-trans-ov" in unck_by_id and unck_by_id["mm-trans-ov"]["model"] == "my-ov-fast" and unck_by_id["mm-trans-ov"]["tier_source"] == "override", unck_by_id
ac_nocheck = next(r for r in sc_mm["recommendations"] if r["action"] == "ADD_CHECK" and r["model"] == "my-custom-std")
assert ac_nocheck["evidence_packet"]["review_escapes"] == 1, ac_nocheck["evidence_packet"]

# (e) Zero "facets" substring in rendered Model Routing HTML and Agent Optimization Brief,
# and CSS cascade preserves .status-badge.rec-action-investigate specificity.
metas_jargon = {}
facets_jargon = {}
for i in range(5):
    k_esc = f"claude__je-{i}"
    metas_jargon[k_esc] = {
        "id": f"je-{i}", "harness": "claude",
        "primary_model": "claude-haiku-4-5", "model_tier": "fast",
        "task_shape": "debugging", "tool_calls": 8, "errors": {"Bash": 2},
        "non_path_errors": 2, "check_runs": {"test": 2}, "check_failures": {"test": 2},
        "check_failures_total": 2, "check_retry_loops": 1,
    }
    facets_jargon[k_esc] = {"outcome": "not_achieved"}
    k_dg = f"claude__jd-{i}"
    metas_jargon[k_dg] = {
        "id": f"jd-{i}", "harness": "claude",
        "primary_model": "claude-opus-4-6", "model_tier": "frontier",
        "task_shape": "lookup_read_only", "tool_calls": 4, "errors": {},
    }
    facets_jargon[k_dg] = {"outcome": "fully_achieved"}
sc_j = compute_routing_scorecard(metas_jargon, facets=facets_jargon)
assert any(r["action"] == "ESCALATE" and "0/5 reviewed" in r["reason"] for r in sc_j["recommendations"]), sc_j["recommendations"]
assert any(r["action"] == "DOWNGRADE" and "5/5 reviewed" in r["reason"] for r in sc_j["recommendations"]), sc_j["recommendations"]

agg_j = {
    "meta": {
        "from": "2026-11-01", "to": "2026-11-10", "days_active": 10,
        "harnesses": ["claude"], "total_sessions": 10, "top_level_sessions": 10, "facets_analyzed": 10,
    },
    "by_harness": {"claude": {"sessions": 10, "prompts": 20, "tool_calls": 60, "errors": 10}},
    "charts": {"outcomes": {"fully_achieved": 5, "not_achieved": 5}},
    "model_routing": sc_j,
}
mr_html = render_model_routing_card(agg_j)
brief_md = format_agent_brief_markdown(agg_j)
assert "facets" not in mr_html.lower(), f"'facets' leaked in Model Routing HTML: {mr_html}"
assert "facets" not in brief_md.lower(), f"'facets' leaked in Agent Optimization Brief: {brief_md}"

css_text = open(f"{root}/scripts/assets/report.css", encoding="utf-8").read()
assert ".status-badge.rec-action-investigate" in css_text, "missing higher-specificity .status-badge.rec-action-investigate rule"
PYEOF
then
	ok "regression suite: dedupe/contradiction guards, awaiting_data, multi-model tier_source leak, CSS specificity, and zero facets jargon"
else
	no "regression suite: dedupe/contradiction guards, awaiting_data, multi-model tier_source leak, CSS specificity, and zero facets jargon"
fi

echo "PASS test-debrief-diagnosis: ${PASS} checks green, ${FAIL} failed"
[ "${FAIL}" -eq 0 ]
