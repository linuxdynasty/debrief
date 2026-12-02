#!/usr/bin/env bash
# scripts/tests/test-debrief-accuracy-invariants.sh — Wave E1 statistical accuracy invariants:
# Rate-normalized Wilson-CI check escalation, outlier-safe & recovery-aware skill MODIFY,
# evidence-matched suggestions, and strict error-reconciliation conservation.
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

# 1. Routing check escalation: real-data counterexamples vs positive Wilson-CI & retry-loop legs.
if python3 -B - "${LIB}" <<'PYEOF'
import sys

sys.path.insert(0, sys.argv[1])
from debrief_routing_recs import _wilson_ci
from debrief_routing_scorecard import compute_routing_scorecard

def _obs_frontier(harness="claude", model="claude-opus-4-6"):
    return {
        f"{harness}__frontier-obs": {
            "id": "frontier-obs", "harness": harness,
            "primary_model": model, "model_tier": "frontier",
            "task_shape": "planning_or_review", "tokens_in": 4000, "tokens_out": 800,
            "tool_calls": 6, "tools": {"Read": 6}, "errors": {},
        }
    }

# 1a. Exact claude-sonnet-5-5 counterexample:
# n=148, c_runs=2703, cf=55 (2.0% fail rate), c_loops=4 (2.7% loop rate)
# -> MUST emit NEITHER ESCALATE NOR noisy INVESTIGATE!
metas_sonnet = _obs_frontier("claude", "claude-opus-4-6")
base_runs, rem_runs = divmod(2703, 148)
for i in range(148):
    runs_i = base_runs + (1 if i < rem_runs else 0)
    cf_i = 1 if i < 55 else 0
    loops_i = 1 if i < 4 else 0
    metas_sonnet[f"claude__sonnet-{i:03d}"] = {
        "id": f"sonnet-{i:03d}", "harness": "claude",
        "primary_model": "claude-sonnet-5-5", "model_tier": "standard",
        "task_shape": "multi_file_impl", "tokens_in": 20000, "tokens_out": 4000,
        "tool_calls": 50, "tools": {"Bash": runs_i, "Edit": max(1, 50 - runs_i)},
        "errors": {"Bash": cf_i} if cf_i else {},
        "error_categories": {"Command Failed": cf_i} if cf_i else {},
        "non_path_errors": cf_i,
        "check_runs": {"test": runs_i},
        "check_failures": {"test": cf_i} if cf_i else {},
        "check_failures_total": cf_i,
        "check_retry_loops": loops_i,
    }
sc_sonnet = compute_routing_scorecard(metas_sonnet)
row_sonnet = next(r for r in sc_sonnet["by_shape_model"] if r["model"] == "claude-sonnet-5-5")
assert row_sonnet["sessions"] == 148 and row_sonnet["check_runs"] == 2703, row_sonnet
assert row_sonnet["check_failures"] == 55 and row_sonnet["check_retry_loops"] == 4, row_sonnet
sonnet_recs = [r for r in sc_sonnet["recommendations"] if r["model"] == "claude-sonnet-5-5"]
assert not sonnet_recs, f"98%-passing sonnet cell must emit neither ESCALATE nor INVESTIGATE: {sonnet_recs}"

# 1b. Exact claude-fable-5-1 counterexample:
# n=7, c_runs=8, cf=4 (50% fail rate, below c_runs>=10 Wilson floor), c_loops=1
# -> MUST emit INVESTIGATE (NEVER ESCALATE!) with full evidence_packet including top_failures.
metas_fable = _obs_frontier("claude", "claude-opus-4-6")
for i in range(7):
    runs_i = 2 if i == 0 else 1
    cf_i = 1 if i < 4 else 0
    loops_i = 1 if i == 0 else 0
    metas_fable[f"claude__fable-{i:02d}"] = {
        "id": f"fable-{i:02d}", "harness": "claude",
        "primary_model": "claude-fable-5-1", "model_tier": "standard",
        "task_shape": "debugging", "tokens_in": 12000, "tokens_out": 2000,
        "tool_calls": 20, "tools": {"Bash": 10, "Read": 10},
        "errors": {"Bash": cf_i} if cf_i else {},
        "error_categories": {"Command Failed": cf_i} if cf_i else {},
        "non_path_errors": cf_i,
        "check_runs": {"test": runs_i},
        "check_failures": {"test": cf_i} if cf_i else {},
        "check_failures_total": cf_i,
        "check_retry_loops": loops_i,
    }
fe_fable = {
    "by_shape_model": {
        "claude|debugging|claude-fable-5-1": [
            {"tool": "bash", "category": "Command Failed", "command": "pytest -q", "reason": "AssertionError", "count": 4, "recovered": 2},
        ]
    }
}
sc_fable = compute_routing_scorecard(metas_fable, failure_evidence=fe_fable)
fable_recs = [r for r in sc_fable["recommendations"] if r["model"] == "claude-fable-5-1"]
assert len(fable_recs) == 1 and fable_recs[0]["action"] == "INVESTIGATE", fable_recs
assert not any(r["action"] == "ESCALATE" for r in fable_recs), fable_recs
ep_fable = fable_recs[0]["evidence_packet"]
assert ep_fable["check_runs"] == 8 and ep_fable["check_failures"] == 4 and ep_fable["check_retry_loops"] == 1, ep_fable
assert ep_fable["top_failures"][0]["command"] == "pytest -q", ep_fable

# 1c. High-volume TDD counterexample:
# n=5, c_runs=250, cf=5 (c_fail_rate=2%, cf_per_sess=1.0!), c_loops=0 -> NO ESCALATE, NO INVESTIGATE!
metas_tdd = _obs_frontier("claude", "claude-opus-4-6")
for i in range(5):
    metas_tdd[f"claude__tdd-{i}"] = {
        "id": f"tdd-{i}", "harness": "claude",
        "primary_model": "claude-haiku-4-5", "model_tier": "fast",
        "task_shape": "multi_file_impl", "tokens_in": 30000, "tokens_out": 6000,
        "tool_calls": 100, "tools": {"Bash": 50, "Edit": 50},
        "errors": {"Bash": 1}, "error_categories": {"Command Failed": 1},
        "non_path_errors": 1,
        "check_runs": {"test": 50}, "check_failures": {"test": 1},
        "check_failures_total": 1, "check_retry_loops": 0,
    }
sc_tdd = compute_routing_scorecard(metas_tdd)
tdd_recs = [r for r in sc_tdd["recommendations"] if r["model"] == "claude-haiku-4-5"]
assert not tdd_recs, f"2% fail-rate TDD bucket must not trigger ESCALATE or INVESTIGATE: {tdd_recs}"

# 1d. Wilson CI floor negative leg: c_runs=20, cf=5 (25% fail rate, Wilson low=0.112 < 0.15) -> NO ESCALATE!
w_low_5_20, _ = _wilson_ci(5, 20)
assert w_low_5_20 < 0.15, w_low_5_20
metas_wfloor = _obs_frontier("claude", "claude-opus-4-6")
for i in range(10):
    cf_i = 1 if i < 5 else 0
    metas_wfloor[f"claude__wf-{i}"] = {
        "id": f"wf-{i}", "harness": "claude",
        "primary_model": "claude-sonnet-4-6", "model_tier": "standard",
        "task_shape": "multi_file_impl", "tokens_in": 10000, "tokens_out": 2000,
        "tool_calls": 20, "tools": {"Bash": 10, "Edit": 10},
        "errors": {"Bash": cf_i} if cf_i else {}, "non_path_errors": cf_i,
        "check_runs": {"test": 2}, "check_failures": {"test": cf_i} if cf_i else {},
        "check_failures_total": cf_i, "check_retry_loops": 0,
    }
sc_wfloor = compute_routing_scorecard(metas_wfloor)
assert not any(r["action"] == "ESCALATE" for r in sc_wfloor["recommendations"]), sc_wfloor["recommendations"]

# 1e. Positive Wilson-CI check-failure leg: n=10, c_runs=20, cf=10 (50%, Wilson low=0.299 >= 0.15) -> ESCALATE!
w_low_10_20, _ = _wilson_ci(10, 20)
assert w_low_10_20 >= 0.15, w_low_10_20
metas_pos_cf = _obs_frontier("claude", "claude-opus-4-6")
for i in range(10):
    metas_pos_cf[f"claude__pcf-{i}"] = {
        "id": f"pcf-{i}", "harness": "claude",
        "primary_model": "claude-sonnet-4-6", "model_tier": "standard",
        "task_shape": "debugging", "tokens_in": 12000, "tokens_out": 2400,
        "tool_calls": 20, "tools": {"Bash": 10, "Edit": 10},
        "errors": {"Bash": 1}, "non_path_errors": 1,
        "check_runs": {"test": 2}, "check_failures": {"test": 1},
        "check_failures_total": 1, "check_retry_loops": 0,
    }
sc_pos_cf = compute_routing_scorecard(metas_pos_cf)
pos_cf_recs = [r for r in sc_pos_cf["recommendations"] if r["model"] == "claude-sonnet-4-6"]
assert len(pos_cf_recs) == 1 and pos_cf_recs[0]["action"] == "ESCALATE", pos_cf_recs
assert "10/20 check failures (50% fail rate)" in pos_cf_recs[0]["reason"], pos_cf_recs[0]["reason"]

# 1f. Positive retry-loop rate leg: n=10, c_loops=3 (30% >= 15%, low c_fail_rate) -> ESCALATE!
metas_pos_loop = _obs_frontier("claude", "claude-opus-4-6")
for i in range(10):
    loops_i = 1 if i < 3 else 0
    metas_pos_loop[f"claude__ploop-{i}"] = {
        "id": f"ploop-{i}", "harness": "claude",
        "primary_model": "claude-sonnet-4-6", "model_tier": "standard",
        "task_shape": "multi_file_impl", "tokens_in": 12000, "tokens_out": 2400,
        "tool_calls": 50, "tools": {"Bash": 30, "Edit": 20},
        "errors": {"Bash": loops_i} if loops_i else {}, "non_path_errors": loops_i,
        "check_runs": {"test": 20}, "check_failures": {"test": loops_i} if loops_i else {},
        "check_failures_total": loops_i, "check_retry_loops": loops_i,
    }
sc_pos_loop = compute_routing_scorecard(metas_pos_loop)
pos_loop_recs = [r for r in sc_pos_loop["recommendations"] if r["model"] == "claude-sonnet-4-6"]
assert len(pos_loop_recs) == 1 and pos_loop_recs[0]["action"] == "ESCALATE", pos_loop_recs
assert "3 check retry loop(s) across 10 sessions (30%" in pos_loop_recs[0]["reason"], pos_loop_recs[0]["reason"]

# 1g. Borderline retry-loop rate leg: n=20, c_loops=2 (10% >= 5%, < 15%) -> INVESTIGATE (NOT ESCALATE).
metas_bl_loop = _obs_frontier("claude", "claude-opus-4-6")
for i in range(20):
    loops_i = 1 if i < 2 else 0
    metas_bl_loop[f"claude__bll-{i:02d}"] = {
        "id": f"bll-{i:02d}", "harness": "claude",
        "primary_model": "claude-sonnet-4-6", "model_tier": "standard",
        "task_shape": "multi_file_impl", "tokens_in": 10000, "tokens_out": 2000,
        "tool_calls": 50, "tools": {"Bash": 30, "Edit": 20},
        "errors": {"Bash": loops_i} if loops_i else {}, "non_path_errors": loops_i,
        "check_runs": {"test": 20}, "check_failures": {"test": loops_i} if loops_i else {},
        "check_failures_total": loops_i, "check_retry_loops": loops_i,
    }
sc_bl_loop = compute_routing_scorecard(metas_bl_loop)
bl_recs = [r for r in sc_bl_loop["recommendations"] if r["model"] == "claude-sonnet-4-6"]
assert len(bl_recs) == 1 and bl_recs[0]["action"] == "INVESTIGATE", bl_recs
PYEOF
then
	ok "routing check escalation: sonnet-5-5, fable-5-1, high-volume TDD, Wilson CI floor, and positive ESCALATE legs"
else
	no "routing check escalation: sonnet-5-5, fable-5-1, high-volume TDD, Wilson CI floor, and positive ESCALATE legs"
fi

# 2. Outlier-safe skill error distribution, exact conservation invariant, and recovered Edit Failed guard.
if python3 -B - "${LIB}" <<'PYEOF'
import sys

sys.path.insert(0, sys.argv[1])
from debrief_evidence import rollup_failure_evidence
from debrief_hooks import _aggregate_hooks
from debrief_insights import build_skill_recommendations
from debrief_skill_costs import attribute_skill_costs

# 2a. Exact eshu-publish 1-session outlier counterexample:
# 49 clean sessions + 1 session with 449 Permission/Sandbox errors (plus unattributed & pre-load sessions for conservation).
metas_outlier = []
for i in range(49):
    metas_outlier.append({
        "id": f"pub-clean-{i:02d}", "harness": "claude",
        "tokens_in": 2000, "tokens_out": 400, "tokens_cache_read": 500, "tokens_cache_write": 0,
        "errors": {}, "skill_loads": ["eshu-publish"],
    })
metas_outlier.append({
    "id": "pub-outlier-49", "harness": "claude",
    "tokens_in": 10000, "tokens_out": 1500, "tokens_cache_read": 2000, "tokens_cache_write": 0,
    "errors": {"Bash": 449}, "skill_loads": ["eshu-publish"],
    "post_load_attribution": {
        "eshu-publish": {"tokens_in": 8000, "tokens_out": 1200, "tokens_cache_read": 1500, "tokens_cache_write": 0, "errors": 445},
    },
})
# Also add 1 genuinely unattributed session with 3 errors to exercise full conservation equation.
metas_outlier.append({
    "id": "unattr-0", "harness": "claude",
    "tokens_in": 1000, "tokens_out": 200, "tokens_cache_read": 0, "tokens_cache_write": 0,
    "errors": {"Bash": 3}, "skill_loads": [],
})

sc_out = attribute_skill_costs(metas_outlier)
# Strict error reconciliation invariant: attributed + pre_load + unattributed == totals (global & per-harness).
sum_attr_err = sum(r["attributed_errors"] for r in sc_out["per_skill"])
assert abs((sum_attr_err + sc_out["pre_load"]["errors"] + sc_out["unattributed"]["errors"]) - sc_out["totals"]["errors"]) < 1e-6, sc_out
bh_cl = sc_out["by_harness"]["claude"]
assert abs((bh_cl["attributed_errors"] + bh_cl["pre_load_errors"] + bh_cl["unattributed_errors"]) - bh_cl["errors"]) < 1e-6, bh_cl
assert sc_out["pre_load"]["errors"] == 4.0 and sc_out["unattributed"]["errors"] == 3.0 and sum_attr_err == 445.0, sc_out

pub_cost = next(r for r in sc_out["per_skill"] if r["skill"] == "eshu-publish")
assert pub_cost["sessions"] == 50, pub_cost
assert pub_cost["error_rate_per_session"] == 8.9, pub_cost
assert pub_cost["median_errors_per_session"] == 0.0, pub_cost
assert pub_cost["affected_error_sessions"] == 1, pub_cost
assert pub_cost["max_session_error_share_pct"] == 100.0, pub_cost

costs_by_sk = {r["skill"]: r for r in sc_out["per_skill"]}
sk_table, _ = _aggregate_hooks([], sc_out["mined_skills"], costs_by_sk)
pub_row = next(r for r in sk_table if r["skill"] == "eshu-publish")
assert pub_row["median_errors_per_session"] == 0.0, pub_row
assert pub_row["affected_error_sessions"] == 1, pub_row
assert pub_row["max_session_error_share_pct"] == 100.0, pub_row

fe_outlier = {
    "by_skill": {
        "eshu-publish": [
            {"tool": "bash", "category": "Permission/Sandbox", "command": "gh pr edit", "reason": "permission denied", "count": 445, "recovered": 0},
        ]
    }
}
recs_out = build_skill_recommendations(sk_table, [], {}, {}, days_active=21, failure_evidence=fe_outlier)
assert not any(r["target"] == "eshu-publish" for r in recs_out), f"1-session outlier must NOT trigger MODIFY: {recs_out}"

# Independent signal (open papercut) STILL triggers MODIFY on outlier-dominated skill without boilerplate error reason!
pub_row_pc = dict(pub_row, papercut_open=1)
recs_out_pc = build_skill_recommendations([pub_row_pc], [], {}, {}, days_active=21, failure_evidence=fe_outlier)
assert len(recs_out_pc) == 1 and recs_out_pc[0]["action"] == "modify", recs_out_pc
assert "open papercut" in recs_out_pc[0]["reason"] and "errors/session" not in recs_out_pc[0]["reason"], recs_out_pc[0]

# 2b. Equal-split (legacy meta without post_load_attribution) outlier concentration + conservation.
metas_legacy_out = [
    {"id": f"leg-{i}", "harness": "codex", "tokens_in": 1000, "tokens_out": 200, "errors": {"bash": 449} if i == 0 else {}, "skill_loads": ["eshu-publish"]}
    for i in range(50)
]
sc_leg = attribute_skill_costs(metas_legacy_out)
leg_row = sc_leg["per_skill"][0]
assert leg_row["attributed_errors"] == 449.0 and leg_row["error_rate_per_session"] == 8.98, leg_row
assert leg_row["median_errors_per_session"] == 0.0 and leg_row["affected_error_sessions"] == 1 and leg_row["max_session_error_share_pct"] == 100.0, leg_row
assert abs((leg_row["attributed_errors"] + sc_leg["pre_load"]["errors"] + sc_leg["unattributed"]["errors"]) - sc_leg["totals"]["errors"]) < 1e-6

# 2c. Exact postgres-rigor 100%-recovered Edit Failed counterexample:
# 20 sessions x 3 Edit Failed, all recovered -> MUST NOT emit MODIFY!
metas_pg = [
    {"id": f"pg-{i:02d}", "harness": "claude", "tokens_in": 3000, "tokens_out": 600, "errors": {"Edit": 3}, "skill_loads": ["postgres-rigor"]}
    for i in range(20)
]
sc_pg = attribute_skill_costs(metas_pg)
pg_tbl, _ = _aggregate_hooks([], sc_pg["mined_skills"], {r["skill"]: r for r in sc_pg["per_skill"]})
assert pg_tbl[0]["median_errors_per_session"] == 3.0 and pg_tbl[0]["affected_error_sessions"] == 20, pg_tbl[0]
fe_pg = {
    "by_skill": {
        "postgres-rigor": [
            {"tool": "edit_file", "category": "Edit Failed", "command": "edit_file", "reason": "target not found", "count": 60, "recovered": 60},
        ]
    }
}
recs_pg = build_skill_recommendations(pg_tbl, [], {}, {}, days_active=21, failure_evidence=fe_pg)
assert not any(r["target"] == "postgres-rigor" for r in recs_pg), f"100%-recovered Edit Failed must NOT trigger MODIFY: {recs_pg}"

# Boundary: 80% recovered Edit Failed (8/10) -> suppressed; 70% recovered Edit Failed (7/10) + 3 unrecovered Command Failed -> MODIFY!
fe_80 = {
    "by_skill": {
        "postgres-rigor": [
            {"tool": "edit_file", "category": "Edit Failed", "command": "edit_file", "reason": "whitespace mismatch", "count": 8, "recovered": 8},
            {"tool": "bash", "category": "Command Failed", "command": "psql -c ...", "reason": "syntax error", "count": 2, "recovered": 0},
        ]
    }
}
assert not build_skill_recommendations(pg_tbl, [], {}, {}, days_active=21, failure_evidence=fe_80)
fe_70 = {
    "by_skill": {
        "postgres-rigor": [
            {"tool": "edit_file", "category": "Edit Failed", "command": "edit_file", "reason": "whitespace mismatch", "count": 7, "recovered": 7},
            {"tool": "bash", "category": "Command Failed", "command": "psql -c ...", "reason": "syntax error", "count": 3, "recovered": 0},
        ]
    }
}
recs_70 = build_skill_recommendations(pg_tbl, [], {}, {}, days_active=21, failure_evidence=fe_70)
assert len(recs_70) == 1 and recs_70[0]["action"] == "modify", recs_70
assert "add explicit verification commands and recovery steps" in recs_70[0]["suggestion"].lower(), recs_70[0]

# 2d. Truncation regression: 5 distinct recovered Edit Failed (5x each = 25) + 10 distinct lower-count
# unrecovered Command Failed (3x each = 30) + File Not Found (2x, excluded). Top-5 by_skill is 100%
# recovered Edit Failed, yet untruncated by_skill_totals prevents false MODIFY suppression!
metas_trunc = []
for i in range(10):
    ev_rows = [
        {"tool": "bash", "category": "Command Failed", "command": f"make check-{i}", "reason": f"exit {i + 1}", "count": 3, "recovered": 0},
    ]
    errs = {"Bash": 3}
    if i < 5:
        ev_rows.append(
            {"tool": "edit_file", "category": "Edit Failed", "command": "edit_file", "reason": f"target mismatch {i}", "count": 5, "recovered": 5}
        )
        errs["Edit"] = 5
    if i == 0:
        ev_rows.append(
            {"tool": "read_file", "category": "File Not Found", "command": "read_file", "reason": "ENOENT", "count": 2, "recovered": 0}
        )
    metas_trunc.append({
        "id": f"trunc-{i:02d}", "harness": "claude",
        "tokens_in": 3000, "tokens_out": 600, "errors": errs,
        "skill_loads": ["trunc-skill"],
        "failure_evidence": ev_rows,
    })
fe_trunc = rollup_failure_evidence(metas_trunc)
assert len(fe_trunc["by_skill"]["trunc-skill"]) == 5, fe_trunc["by_skill"]["trunc-skill"]
assert all(r["category"] == "Edit Failed" and r["count"] == 5 and r["recovered"] == 5 for r in fe_trunc["by_skill"]["trunc-skill"]), fe_trunc["by_skill"]["trunc-skill"]
assert fe_trunc["by_skill_totals"]["trunc-skill"] == {"total": 55, "recovered_edit": 25}, fe_trunc["by_skill_totals"]
sc_trunc = attribute_skill_costs(metas_trunc)
trunc_tbl, _ = _aggregate_hooks([], sc_trunc["mined_skills"], {r["skill"]: r for r in sc_trunc["per_skill"]})
recs_trunc = build_skill_recommendations(trunc_tbl, [], {}, {}, days_active=21, failure_evidence=fe_trunc)
assert len(recs_trunc) == 1 and recs_trunc[0]["action"] == "modify" and recs_trunc[0]["target"] == "trunc-skill", recs_trunc
assert "errors/session" in recs_trunc[0]["reason"], recs_trunc[0]
PYEOF
then
	ok "outlier-safe distribution, exact error conservation, and recovered Edit Failed suppression"
else
	no "outlier-safe distribution, exact error conservation, and recovered Edit Failed suppression"
fi

# 3. Positive widespread unrecovered skill failures & evidence-matched MODIFY suggestions (+ legacy fallback).
if python3 -B - "${LIB}" <<'PYEOF'
import sys

sys.path.insert(0, sys.argv[1])
from debrief_hooks import _aggregate_hooks
from debrief_insights import build_skill_recommendations
from debrief_skill_costs import attribute_skill_costs

# 3a. 10 sessions, 7 with 3 unrecovered Command Failed -> median=3.0, affected=7, max_share=14.3% < 60% -> MODIFY fires!
metas_wide = [
    {
        "id": f"wide-{i:02d}", "harness": "claude",
        "tokens_in": 4000, "tokens_out": 800,
        "errors": {"Bash": 3} if i < 7 else {},
        "skill_loads": ["deploy-check"],
    }
    for i in range(10)
]
sc_wide = attribute_skill_costs(metas_wide)
wide_row = sc_wide["per_skill"][0]
assert wide_row["median_errors_per_session"] == 3.0, wide_row
assert wide_row["affected_error_sessions"] == 7, wide_row
assert wide_row["max_session_error_share_pct"] < 60.0, wide_row
wide_tbl, _ = _aggregate_hooks([], sc_wide["mined_skills"], {r["skill"]: r for r in sc_wide["per_skill"]})

cases = [
    ("Command Failed", "go test ./...", 21, 3, "add explicit verification commands and recovery steps"),
    ("Permission/Sandbox", "kubectl apply", 21, 0, "check sandbox/hook permissions or document allowed paths/commands in this skill"),
    ("Timeout", "pytest --slow", 21, 2, "run slow verification commands asynchronously or narrow test scope in this skill"),
    ("MCP/API Error", "mcp_query", 21, 1, "check mcp/api query limits, pagination, and bounded retry rules in this skill"),
    ("Edit Failed", "edit_file", 21, 2, "add a read-before-edit step so target snippets stay fresh in this skill"),
]
for cat, cmd, cnt, rec_n, expected_phrase in cases:
    fe = {
        "by_skill": {
            "deploy-check": [
                {"tool": "bash", "category": cat, "command": cmd, "reason": f"{cat} failure", "count": cnt, "recovered": rec_n},
            ]
        }
    }
    recs = build_skill_recommendations(wide_tbl, [], {}, {}, days_active=21, failure_evidence=fe)
    assert len(recs) == 1 and recs[0]["action"] == "modify", (cat, recs)
    assert "(median 3.0)" in recs[0]["reason"], (cat, recs[0]["reason"])
    assert expected_phrase in recs[0]["suggestion"].lower(), (cat, recs[0]["suggestion"])

# 3b. Legacy/minimal synthetic row omitting distribution fields keeps backwards-compatible MODIFY on err_rate >= 2.0.
legacy_tbl = [
    {"skill": "legacy-skill", "mined_loads": 6, "hook_loads": 0, "forced_pct": None, "estimated_context_tax_tokens": 0, "error_rate_per_session": 2.5},
]
recs_leg = build_skill_recommendations(legacy_tbl, [], {}, {}, days_active=21)
assert len(recs_leg) == 1 and recs_leg[0]["action"] == "modify", recs_leg
assert "add explicit verification commands and recovery steps" in recs_leg[0]["suggestion"].lower(), recs_leg[0]
PYEOF
then
	ok "widespread unrecovered skill failures emit evidence-matched MODIFY suggestions and preserve legacy fallback"
else
	no "widespread unrecovered skill failures emit evidence-matched MODIFY suggestions and preserve legacy fallback"
fi

# 4. End-to-end isolated CLI aggregate -> render (--no-snapshot) proves full pipeline propagation.
E2E_DATA="${WORK}/debrief-data"
E2E_HOME="${WORK}/fakehome"
E2E_CACHE="${WORK}/e2e-cache"
E2E_SKILLS="${WORK}/e2e-skills"
E2E_LOG="${WORK}/e2e-usage.jsonl"
mkdir -p "${E2E_DATA}" "${E2E_HOME}" "${E2E_CACHE}/meta" "${E2E_CACHE}/facets" "${E2E_SKILLS}"
: >"${E2E_LOG}"

NOW="$(python3 -B -c 'import time; print(int(time.time()))')"
python3 -B - "${E2E_CACHE}/meta" "${NOW}" <<'PYEOF'
import json
import os
import sys

mdir, now = sys.argv[1], int(sys.argv[2])

def write_meta(harness, sid, payload):
    base = {
        "meta_version": 13, "id": sid, "harness": harness,
        "project": "/work/demo", "workspaces": ["/work/demo"],
        "first_ts": "2026-11-28T10:00:00Z", "last_ts": "2026-11-28T10:10:00Z",
        "first_epoch": now - 600, "last_epoch": now - 300, "source_mtime": now - 300,
        "prompts": 2, "tool_calls": 20, "tools": {"Bash": 10, "Edit": 10},
        "errors": {}, "error_categories": {}, "non_path_errors": 0,
        "check_runs": {}, "check_failures": {}, "check_failures_total": 0, "check_retry_loops": 0,
        "failure_evidence": [],
        "tokens_in": 4000, "tokens_out": 800, "tokens_cache_read": 500, "tokens_cache_write": 0,
        "primary_model": "claude-opus-4-6", "model_tier": "frontier",
        "task_shape": "planning_or_review", "model_transitions": [],
        "side_effects": [], "has_side_effects": False, "checked_by_stronger_tier": False,
        "skill_loads": [],
    }
    base.update(payload)
    with open(os.path.join(mdir, f"{harness}__{sid}.json"), "w", encoding="utf-8") as fh:
        json.dump(base, fh)

# Observed frontier model in claude
write_meta("claude", "frontier-0", {})

# Small-sample 4/8 check failure model (n=7) -> INVESTIGATE (NOT ESCALATE)
for i in range(7):
    cf_i = 1 if i < 4 else 0
    write_meta("claude", f"fable-{i}", {
        "primary_model": "claude-fable-5-1", "model_tier": "standard", "task_shape": "debugging",
        "errors": {"Bash": cf_i} if cf_i else {}, "error_categories": {"Command Failed": cf_i} if cf_i else {},
        "non_path_errors": cf_i,
        "check_runs": {"test": 2 if i == 0 else 1}, "check_failures": {"test": cf_i} if cf_i else {},
        "check_failures_total": cf_i, "check_retry_loops": 1 if i == 0 else 0,
        "failure_evidence": [
            {"tool": "bash", "category": "Command Failed", "command": "pytest", "reason": "AssertionError", "count": cf_i, "recovered": 0, "models": {"claude-fable-5-1": cf_i}}
        ] if cf_i else [],
    })

# Outlier skill: 9 clean + 1 session with 40 Permission/Sandbox errors -> NO MODIFY
for i in range(10):
    errs = 40 if i == 0 else 0
    write_meta("claude", f"outlier-sk-{i}", {
        "errors": {"Bash": errs} if errs else {},
        "error_categories": {"Permission/Sandbox": errs} if errs else {},
        "non_path_errors": errs,
        "skill_loads": ["outlier-skill"],
        "failure_evidence": [
            {"tool": "bash", "category": "Permission/Sandbox", "command": "gh pr edit", "reason": "denied", "count": errs, "recovered": 0}
        ] if errs else [],
    })

# Widespread Timeout skill: 8 sessions x 3 Timeout errors -> MODIFY with Timeout suggestion!
for i in range(8):
    write_meta("claude", f"timeout-sk-{i}", {
        "errors": {"Bash": 3},
        "error_categories": {"Timeout": 3},
        "non_path_errors": 3,
        "skill_loads": ["slow-skill"],
        "failure_evidence": [
            {"tool": "bash", "category": "Timeout", "command": "make e2e", "reason": "timed out after 120s", "count": 3, "recovered": 0}
        ],
    })
PYEOF

E2E_AGG="${WORK}/e2e-agg.json"
E2E_HTML="${WORK}/e2e-report.html"
HOME="${E2E_HOME}" DEBRIEF_DATA_DIR="${E2E_DATA}" \
	bash "${DEBRIEF}" aggregate --days 30 --cache-dir "${E2E_CACHE}" --skills-dir "${E2E_SKILLS}" --log "${E2E_LOG}" --no-github-cache --out "${E2E_AGG}" >/dev/null
HOME="${E2E_HOME}" DEBRIEF_DATA_DIR="${E2E_DATA}" \
	bash "${DEBRIEF}" render --aggregate "${E2E_AGG}" --out "${E2E_HTML}" --no-snapshot >/dev/null

if python3 -B - "${E2E_AGG}" "${E2E_HTML}" <<'PYEOF'
import json
import sys

agg = json.load(open(sys.argv[1], encoding="utf-8"))
html = open(sys.argv[2], encoding="utf-8").read()

# Skill table carries distribution fields propagated from skill_costs
by_sk = {r["skill"]: r for r in agg["skill_table"]}
assert by_sk["outlier-skill"]["median_errors_per_session"] == 0.0, by_sk["outlier-skill"]
assert by_sk["outlier-skill"]["affected_error_sessions"] == 1, by_sk["outlier-skill"]
assert by_sk["outlier-skill"]["max_session_error_share_pct"] == 100.0, by_sk["outlier-skill"]
assert by_sk["slow-skill"]["median_errors_per_session"] == 3.0, by_sk["slow-skill"]
assert by_sk["slow-skill"]["affected_error_sessions"] == 8, by_sk["slow-skill"]
assert by_sk["slow-skill"]["max_session_error_share_pct"] == 12.5, by_sk["slow-skill"]

# Skill recommendations: outlier-skill suppressed, slow-skill gets Timeout-matched MODIFY
sk_recs = agg["skill_recommendations"]
assert not any(r["target"] == "outlier-skill" for r in sk_recs), sk_recs
slow_rec = next(r for r in sk_recs if r["target"] == "slow-skill")
assert slow_rec["action"] == "modify" and "(median 3.0)" in slow_rec["reason"], slow_rec
assert "asynchronously or narrow test scope" in slow_rec["suggestion"], slow_rec

# Routing recommendations: fable-5-1 small-sample 4/8 -> INVESTIGATE, NOT ESCALATE
mr_recs = agg["model_routing"]["recommendations"]
fable_recs = [r for r in mr_recs if r["model"] == "claude-fable-5-1"]
assert len(fable_recs) == 1 and fable_recs[0]["action"] == "INVESTIGATE", fable_recs

# Offline HTML rendered cleanly with tailored suggestion
assert "asynchronously or narrow test scope" in html
PYEOF
then
	ok "end-to-end isolated CLI aggregate -> render propagates distribution fields, suppresses outliers, and gates small-sample checks"
else
	no "end-to-end isolated CLI aggregate -> render propagates distribution fields, suppresses outliers, and gates small-sample checks"
fi

echo "PASS test-debrief-accuracy-invariants: ${PASS} checks green, ${FAIL} failed"
[ "${FAIL}" -eq 0 ]
