#!/usr/bin/env bash
# Hermetic tests for the Flow Determinism Engine:
# - 7-harness Stage-1 parity (FlowTracker, confirmed edits, exit-code masking, Cursor unobservable)
# - Zero-secret structural command-chain normalization, routine-git rejection, maximal absorption
# - Subagent topology rollups (delegated-edit, delegated-verify, zero mutation)
# - FALSE_GREEN calibration (unverified vs weak-check, timing-noise excluded)
# - Routing ESCALATE session-spread guard (1-session outlier -> INVESTIGATE)
# - Zero-skill/zero-hook report UX, closed-loop debrief diff + History, and audit negative mutants.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT

PASS=0
FAIL=0
ok() { printf 'ok - %s\n' "$1"; PASS=$((PASS + 1)); }
no() { printf 'not ok - %s\n' "$1"; FAIL=$((FAIL + 1)); }

# 1. FlowTracker unit invariants: same-turn ordering, blocked edits, doc edits, exit masking, privacy.
if python3 - "${ROOT}" <<'PY'; then
import os, sys
sys.path.insert(0, os.path.join(sys.argv[1], "scripts", "lib"))
from debrief_flow import FlowTracker, canonicalize_shell_step, classify_edited_path
from debrief_routing_audit import classify_check_commands, has_masked_check_exit

assert classify_edited_path("src/app.py") == "code"
assert classify_edited_path("Makefile") == "code"
assert classify_edited_path(".github/workflows/ci.yml") == "code"
assert classify_edited_path("README.md") == "doc"
assert classify_edited_path("skills/debrief/SKILL.md") == "doc"

# Exit-code masking guard
assert classify_check_commands("pytest || true") == ["test"]
assert has_masked_check_exit("pytest || true") is True
assert has_masked_check_exit("go test ./...; echo done") is True
assert has_masked_check_exit("set -e; go test ./...; echo done") is False
assert has_masked_check_exit("make check") is False
assert classify_check_commands("make check") == ["lint"]
assert classify_check_commands("just verify") == ["test"]
assert classify_check_commands("scripts/verify-all.sh") == ["test"]
assert classify_check_commands("node --check scripts/assets/report.js") == ["syntax"]

# Same-turn ordering: Edit then passing check => verified
ft = FlowTracker()
ft.note_turn(1)
ft.record_edit_attempt("e1", "src/a.py", turn=1, epoch=100.0)
ft.record_tool_result("e1", ok=True, epoch=101.0)
ft.record_shell_command("c1", "pytest -q", turn=1, epoch=102.0)
ft.record_tool_result("c1", ok=True, epoch=103.0)
m = ft.to_meta()
assert m["observability"] == "full" and m["code_edits_confirmed"] == 1 and m["verified_after_last_edit"] is True, m

# Same-turn ordering reversed: passing check then Edit => unverified
ft2 = FlowTracker()
ft2.note_turn(1)
ft2.record_shell_command("c1", "pytest -q", turn=1, epoch=100.0)
ft2.record_tool_result("c1", ok=True, epoch=101.0)
ft2.record_edit_attempt("e1", "src/a.py", turn=1, epoch=102.0)
ft2.record_tool_result("e1", ok=True, epoch=103.0)
m2 = ft2.to_meta()
assert m2["verified_after_last_edit"] is False, m2

# Guard-blocked edit and masked-exit check
ft3 = FlowTracker()
ft3.record_edit_attempt("e1", "src/a.py", turn=1, epoch=100.0)
ft3.record_tool_result("e1", ok=False, guard_blocked=True, epoch=101.0)
assert ft3.to_meta()["code_edits_confirmed"] == 0, ft3.to_meta()
ft3.record_edit_attempt("e2", "src/a.py", turn=2, epoch=102.0)
ft3.record_tool_result("e2", ok=True, epoch=103.0)
ft3.record_shell_command("c1", "pytest || true", turn=2, epoch=104.0)
ft3.record_tool_result("c1", ok=True, epoch=105.0)
m3 = ft3.to_meta()
assert m3["passing_checks"] == 0 and m3["verified_after_last_edit"] is False, m3

# Doc-only edits never require verification
ft_doc = FlowTracker()
ft_doc.record_edit_attempt("d1", "README.md", turn=1, epoch=100.0)
ft_doc.record_tool_result("d1", ok=True, epoch=101.0)
md = ft_doc.to_meta()
assert md["code_edits_confirmed"] == 0 and md["doc_edits_confirmed"] == 1 and md["verified_after_last_edit"] is None, md

# Zero-secret command-chain canonicalizer & routine-git rejector
secret_cmds = [
    "GH_TOKEN=ghp_1234567890abcdef1234567890abcdef ruff check /Users/alice/secret/app.py && mypy /Users/alice/secret/app.py && pytest -k secret_token",
    "echo superpw | sudo -S make build && curl -u admin:s3cr3t https://user:pw@example.com/api",
    "git add . && git commit -m 'msg' && git push origin feat",
    "git status && git diff",
]
ft_sec = FlowTracker()
for i, cmd in enumerate(secret_cmds, 1):
    ft_sec.record_shell_command(f"s{i}", cmd, turn=i, epoch=100.0 + i)
    ft_sec.record_tool_result(f"s{i}", ok=True, epoch=100.5 + i)
chains = ft_sec.to_meta()["command_chains"]
joined = " | ".join(c["chain"] for c in chains)
for forbidden in ("ghp_", "alice", "superpw", "s3cr3t", "user:pw", "git add", "git push", "git status"):
    assert forbidden not in joined, f"forbidden token {forbidden!r} leaked in {chains!r}"
assert any(c["chain"] == "ruff check -> mypy -> pytest" for c in chains), chains
assert canonicalize_shell_step("bash scripts/verify-all.sh --flag /Users/bob/x") == "script:verify-all.sh"
PY
  ok "FlowTracker causality, blocked edits, exit masking, doc exclusion, and zero-secret chain normalization"
else
  no "FlowTracker causality, blocked edits, exit masking, doc exclusion, and zero-secret chain normalization"
fi

# 2. All 7 extractors parity (claude, codex, opencode v1+v2, agy, muse, cursor modern + resultless legacy, pi).
if python3 - "${ROOT}" "${TMP}" <<'PY'; then
import json, os, sqlite3, sys
root, tmp = sys.argv[1], sys.argv[2]
sys.path.insert(0, os.path.join(root, "scripts", "lib"))

import debrief_extract_agy as ex_agy
import debrief_extract_claude as ex_cl
import debrief_extract_codex as ex_cx
import debrief_extract_cursor as ex_cur
import debrief_extract_muse as ex_mu
import debrief_extract_opencode as ex_oc
import debrief_extract_pi as ex_pi
from debrief_common import META_SCHEMA_VERSION

assert META_SCHEMA_VERSION == 14

def write_jsonl(p, rows):
    os.makedirs(os.path.dirname(p), exist_ok=True)
    with open(p, "w", encoding="utf-8") as fh:
        for r in rows:
            fh.write(json.dumps(r) + "\n")

# Claude: Edit(a.py) -> Bash(pytest) ok => verified=True
cl_p = os.path.join(tmp, "claude", "s1.jsonl")
write_jsonl(cl_p, [
    {"type": "user", "timestamp": "2026-12-01T10:00:00Z", "message": {"role": "user", "content": "fix bug"}},
    {"type": "assistant", "timestamp": "2026-12-01T10:00:05Z", "message": {"id": "m1", "model": "claude-sonnet-4-6", "content": [
        {"type": "tool_use", "id": "u1", "name": "Edit", "input": {"file_path": "/repo/app.py"}},
        {"type": "tool_use", "id": "u2", "name": "Bash", "input": {"command": "ruff check . && pytest -q"}},
    ]}},
    {"type": "user", "timestamp": "2026-12-01T10:00:06Z", "message": {"role": "user", "content": [
        {"type": "tool_result", "tool_use_id": "u1", "content": "ok"},
        {"type": "tool_result", "tool_use_id": "u2", "content": "passed"},
    ]}},
])
cl_m, _ = ex_cl.extract_session(cl_p)
assert cl_m["meta_version"] == 14 and cl_m["flow"]["verified_after_last_edit"] is True, cl_m["flow"]
assert any(c["chain"] == "ruff check -> pytest" for c in cl_m["flow"]["command_chains"]), cl_m["flow"]

# Codex: assistants==0 tool-call loop (check passes, then apply_patch edits => verified=False)
cx_p = os.path.join(tmp, "codex", "rollout-s1.jsonl")
write_jsonl(cx_p, [
    {"type": "session_meta", "timestamp": "2026-12-01T10:00:00Z", "payload": {"id": "cx-1", "cwd": "/repo"}},
    {"type": "response_item", "timestamp": "2026-12-01T10:00:01Z", "payload": {"type": "function_call", "call_id": "c1", "name": "exec_command", "arguments": json.dumps({"cmd": "pytest -q"})}},
    {"type": "response_item", "timestamp": "2026-12-01T10:00:02Z", "payload": {"type": "function_call_output", "call_id": "c1", "output": "Exit code: 0\nok"}},
    {"type": "response_item", "timestamp": "2026-12-01T10:00:03Z", "payload": {"type": "custom_tool_call", "call_id": "c2", "name": "apply_patch", "input": "*** Update File: src/app.py\n@@\n"}},
    {"type": "response_item", "timestamp": "2026-12-01T10:00:04Z", "payload": {"type": "custom_tool_call_output", "call_id": "c2", "output": "ok"}},
])
cx_m, _ = ex_cx.extract_session(cx_p)
assert cx_m["flow"]["code_edits_confirmed"] == 1 and cx_m["flow"]["verified_after_last_edit"] is False, cx_m["flow"]

# OpenCode v1 (pre-counted assistants) + pending check status does NOT count as passing
oc_db = os.path.join(tmp, "opencode", "opencode.db")
os.makedirs(os.path.dirname(oc_db), exist_ok=True)
con = sqlite3.connect(oc_db)
con.execute("CREATE TABLE session (id TEXT, parent_id TEXT, directory TEXT, model TEXT, time_created INTEGER, time_updated INTEGER, tokens_input INTEGER, tokens_output INTEGER, tokens_cache_read INTEGER, tokens_cache_write INTEGER)")
con.execute("CREATE TABLE message (id TEXT, session_id TEXT, time_created INTEGER, data TEXT)")
con.execute("CREATE TABLE part (message_id TEXT, session_id TEXT, time_created INTEGER, data TEXT)")
con.execute("INSERT INTO session VALUES ('oc1', NULL, '/repo', 'claude-sonnet', 1764583200000, 1764583260000, 100, 50, 0, 0)")
con.execute("INSERT INTO message VALUES ('msg1', 'oc1', 1764583201000, ?)", (json.dumps({"role": "assistant", "modelID": "claude-sonnet"}),))
con.execute("INSERT INTO part VALUES ('msg1', 'oc1', 1764583202000, ?)", (json.dumps({"type": "tool", "tool": "edit", "state": {"status": "completed", "input": {"filePath": "/repo/app.py"}}}),))
con.execute("INSERT INTO part VALUES ('msg1', 'oc1', 1764583203000, ?)", (json.dumps({"type": "tool", "tool": "bash", "state": {"status": "pending", "input": {"command": "pytest -q"}}}),))
con.commit()
con.close()
oc_m, _ = ex_oc.extract_session(f"{oc_db}#v1:oc1")
assert oc_m["flow"]["code_edits_confirmed"] == 1 and oc_m["flow"]["passing_checks"] == 0 and oc_m["flow"]["verified_after_last_edit"] is False, oc_m["flow"]

# AGY: edit_file -> run_command(pytest) ok => verified=True
agy_p = os.path.join(tmp, "agy", "c1", ".system_generated", "logs", "transcript.jsonl")
write_jsonl(agy_p, [
    {"type": "USER_INPUT", "created_at": "2026-12-01T10:00:00Z", "text": "fix bug"},
    {"type": "PLANNER_RESPONSE", "created_at": "2026-12-01T10:00:01Z", "model": "gemini-4-neon", "tool_calls": [
        {"name": "edit_file", "args": {"Path": "/repo/app.py"}},
        {"name": "run_command", "args": {"CommandLine": "pytest -q"}},
    ]},
    {"type": "GENERIC", "created_at": "2026-12-01T10:00:02Z", "status": "OK"},
    {"type": "GENERIC", "created_at": "2026-12-01T10:00:03Z", "status": "OK"},
])
agy_m, _ = ex_agy.extract_session(agy_p)
assert agy_m["flow"]["verified_after_last_edit"] is True, agy_m["flow"]

# Muse: edit_file -> bash(pytest) completed => verified=True
mu_p = os.path.join(tmp, "muse", "s1", "session.jsonl")
write_jsonl(mu_p, [
    {"recorded_at": "2026-12-01T10:00:00Z", "stream": {"id": "mu1"}, "payload_type": "runtime.session", "payload": {"event": {"kind": "assistant_tool_calls_committed", "tool_calls": [
        {"call_id": "t1", "name": "edit_file", "args": {"path": "/repo/app.py"}},
        {"call_id": "t2", "name": "bash", "args": {"command": "pytest -q"}},
    ]}}},
    {"recorded_at": "2026-12-01T10:00:01Z", "stream": {"id": "mu1"}, "payload_type": "tool_batch.effect.started", "payload": {"call_id": "t1", "tool_name": "edit_file"}},
    {"recorded_at": "2026-12-01T10:00:02Z", "stream": {"id": "mu1"}, "payload_type": "tool_batch.effect.terminal", "payload": {"call_id": "t1", "outcome": {"kind": "completed"}}},
    {"recorded_at": "2026-12-01T10:00:03Z", "stream": {"id": "mu1"}, "payload_type": "tool_batch.effect.started", "payload": {"call_id": "t2", "tool_name": "bash"}},
    {"recorded_at": "2026-12-01T10:00:04Z", "stream": {"id": "mu1"}, "payload_type": "tool_batch.effect.terminal", "payload": {"call_id": "t2", "outcome": {"kind": "completed"}}},
])
mu_m, _ = ex_mu.extract_session(mu_p)
assert mu_m["flow"]["verified_after_last_edit"] is True, mu_m["flow"]

# Cursor: modern (with tool_result) => full; legacy (no tool_result) => unobservable_results
cur_leg = os.path.join(tmp, "cursor", "legacy.jsonl")
write_jsonl(cur_leg, [
    {"role": "user", "timestamp": "2026-12-01T10:00:00Z", "message": {"content": "fix bug"}},
    {"role": "assistant", "timestamp": "2026-12-01T10:00:01Z", "message": {"content": [
        {"type": "tool_use", "id": "cu1", "name": "edit_file", "input": {"file_path": "/repo/app.py"}},
        {"type": "tool_use", "id": "cu2", "name": "bash", "input": {"command": "pytest -q"}},
    ]}},
])
cur_lm, _ = ex_cur.extract_session(cur_leg)
assert cur_lm["flow"]["observability"] == "unobservable_results" and cur_lm["flow"]["verified_after_last_edit"] is None, cur_lm["flow"]

# Pi: edit -> bash(pytest) ok => verified=True
pi_p = os.path.join(tmp, "pi", "s1.jsonl")
write_jsonl(pi_p, [
    {"type": "session", "id": "pi1", "cwd": "/repo", "timestamp": "2026-12-01T10:00:00Z"},
    {"type": "message", "timestamp": "2026-12-01T10:00:01Z", "message": {"role": "assistant", "content": [
        {"type": "toolCall", "id": "p1", "name": "edit", "arguments": {"path": "/repo/app.py"}},
        {"type": "toolCall", "id": "p2", "name": "bash", "arguments": {"command": "pytest -q"}},
    ]}},
    {"type": "message", "timestamp": "2026-12-01T10:00:02Z", "message": {"role": "toolResult", "toolCallId": "p1", "toolName": "edit", "isError": False}},
    {"type": "message", "timestamp": "2026-12-01T10:00:03Z", "message": {"role": "toolResult", "toolCallId": "p2", "toolName": "bash", "isError": False}},
])
pi_m, _ = ex_pi.extract_session(pi_p)
assert pi_m["flow"]["verified_after_last_edit"] is True, pi_m["flow"]
PY
  ok "all 7 extractors emit v14 flow metadata with Codex/OpenCode-v1/Cursor-legacy parity"
else
  no "all 7 extractors emit v14 flow metadata with Codex/OpenCode-v1/Cursor-legacy parity"
fi

# 3. Stage-3 Flow Determinism: subagent tree rollups (zero mutation), SCRIPT_IT absorption, FALSE_GREEN, SHRINK_TO_CODE, ESCALATE spread guard, diff & audit mutants.
if python3 - "${ROOT}" "${TMP}" <<'PY'; then
import copy, os, sys
root, tmp = sys.argv[1], sys.argv[2]
sys.path.insert(0, os.path.join(root, "scripts", "lib"))

from debrief_agent_brief import build_agent_brief, format_agent_brief_markdown
from debrief_audit import audit_report
from debrief_coaching import build_coaching_playbook
from debrief_diff import build_snapshot, diff_snapshots
from debrief_flow import compute_flow_determinism
from debrief_history import _format_impact_from_metric
from debrief_render import render_html
from debrief_routing_scorecard import compute_routing_scorecard

def mk_meta(sid, repo="/work/myapp", verified=True, chains=None, parent=None, edit_ep=100.0, chk_ep=110.0, code_edits=1, passing=1, model="claude-sonnet-4-6", c_runs=0, c_fails=0, c_loops=0):
    return {
        "meta_version": 14, "id": sid, "harness": "claude", "project": repo,
        "parent_session": parent, "child_sessions": [],
        "prompts": 3, "tool_calls": 10, "tools": {"Edit": 2, "Bash": 4},
        "errors": {}, "error_categories": {}, "languages": {"Python": 5},
        "skill_loads": [], "subagents": 0, "tokens_in": 1000, "tokens_out": 500,
        "task_shape": "debugging", "primary_model": model, "primary_model_tier": "standard",
        "check_runs": c_runs, "check_failures_total": c_fails, "check_retry_loops": c_loops,
        "flow": {
            "observability": "full",
            "code_edits_confirmed": code_edits,
            "doc_edits_confirmed": 0,
            "edited_code_exts": {".py": code_edits} if code_edits else {},
            "last_edit_turn": 2 if code_edits else None,
            "last_edit_seq": 2 if code_edits else None,
            "last_edit_epoch": edit_ep if code_edits else None,
            "last_passing_check_turn": 3 if passing else None,
            "last_passing_check_seq": 3 if (passing and verified) else (1 if passing else None),
            "last_passing_check_epoch": chk_ep if passing else None,
            "last_passing_check_kind": "test" if passing else "",
            "passing_checks": passing,
            "failing_checks": 0,
            "verified_after_last_edit": verified if code_edits else None,
            "command_chains": chains or [],
        },
    }

super_chain = [{"chain": "ruff check -> mypy -> pytest", "steps": 3, "count": 2, "mode": "compound"},
               {"chain": "ruff check -> mypy", "steps": 2, "count": 2, "mode": "sequence"}]
metas = {
    # 3 unverified sessions + 1 verified delegated-verify tree (parent edits, child passes check after parent edit)
    "claude__u1": mk_meta("u1", verified=False, passing=0, chains=super_chain),
    "claude__u2": mk_meta("u2", verified=False, passing=0, chains=super_chain),
    "claude__u3": mk_meta("u3", verified=False, passing=0, chains=super_chain),
    "claude__p1": mk_meta("p1", verified=False, passing=0, edit_ep=200.0, chk_ep=None),
    "claude__c1": mk_meta("c1", parent="p1", code_edits=0, passing=1, edit_ep=None, chk_ep=220.0),
    # Verified session with weak-check false green
    "claude__v1": mk_meta("v1", verified=True, passing=1),
}
metas_before = copy.deepcopy(metas)
facets = {
    "claude__u1": {"outcome": "fully_achieved"},
    "claude__u2": {"outcome": "mostly_achieved"},
    "claude__v1": {"outcome": "fully_achieved"},
    "claude__p1": {"outcome": "fully_achieved"},
}
review_escapes = {
    "prs_reviewed": 4, "real_p0": 0, "real_p1": 3, "real_p2": 0, "timing_noise_p1": 2,
    "by_category": [{"category": "missing-coverage", "p0": 0, "p1": 2, "p2": 0, "total": 2, "prs": [1, 3]}],
    "per_session": {
        "claude__u1": {"prs": [{"pr_key": "o/myapp#1", "real_p0": 0, "real_p1": 1, "categories": {"missing-coverage": 1}}]},
        "claude__u2": {"prs": [{"pr_key": "o/myapp#2", "real_p0": 0, "real_p1": 0, "categories": {}}]},  # clean PR (timing noise excluded)
        "claude__v1": {"prs": [{"pr_key": "o/myapp#3", "real_p0": 0, "real_p1": 1, "categories": {"missing-coverage": 1}}]},
        "claude__p1": {"prs": [{"pr_key": "o/myapp#4", "real_p0": 0, "real_p1": 0, "categories": {}}]},
    },
}

# Create oversized skill on disk for SHRINK_TO_CODE + diff immediate verification test
sk_dir = os.path.join(tmp, "skills", "big-skill")
os.makedirs(sk_dir, exist_ok=True)
sk_file = os.path.join(sk_dir, "SKILL.md")
with open(sk_file, "w", encoding="utf-8") as fh:
    fh.write("---\nname: big-skill\n---\n" + ("x" * 18000))

fd = compute_flow_determinism(
    metas, facets=facets, review_escapes=review_escapes,
    skill_sizes={"big-skill": os.path.getsize(sk_file)},
    skill_locations={"big-skill": {"scope": "repo", "label": "repo", "path": sk_file}},
)
# Zero mutation check
assert metas == metas_before, "compute_flow_determinism mutated metas!"

# Delegated-verify tree (p1+c1) counts as verified => 2 verified (p1, v1) + 3 unverified (u1, u2, u3) = 5 code trees
assert fd["summary_kpis"]["code_editing_sessions"] == 5, fd["summary_kpis"]
assert fd["summary_kpis"]["verified_after_last_edit"] == 2, fd["summary_kpis"]
assert fd["summary_kpis"]["unverified_finishes"] == 3, fd["summary_kpis"]

# Maximal chain absorption: super-chain kept, sub-chain suppressed
assert [c["chain"] for c in fd["repeated_chains"]] == ["ruff check -> mypy -> pytest"], fd["repeated_chains"]

# False-green calibration: 2 false greens out of 4 joined green chats (1 unverified u1, 1 weak-check v1)
assert fd["false_green"]["joined_green_sessions"] == 4, fd["false_green"]
assert fd["false_green"]["false_green_sessions"] == 2, fd["false_green"]
assert fd["false_green"]["unverified_false_greens"] == 1, fd["false_green"]
assert fd["false_green"]["weak_check_false_greens"] == 1, fd["false_green"]

actions = {r["action"] for r in fd["recommendations"]}
assert {"ADD_VERIFICATION", "FALSE_GREEN", "PROMOTE_TO_CHECK", "SCRIPT_IT", "SHRINK_TO_CODE"} <= actions, actions

# Routing ESCALATE session-spread guard: 1 outlier session with 12/15 check failures + 4 loops out of 5 => INVESTIGATE (NOT ESCALATE)
spread_metas = {
    "claude__s1": mk_meta("s1", c_runs=15, c_fails=12, c_loops=4),
    "claude__s2": mk_meta("s2", c_runs=2, c_fails=0, c_loops=0),
    "claude__s3": mk_meta("s3", c_runs=2, c_fails=0, c_loops=0),
    "claude__s4": mk_meta("s4", c_runs=2, c_fails=0, c_loops=0),
    "claude__s5": mk_meta("s5", c_runs=2, c_fails=0, c_loops=0),
    "claude__op": mk_meta("op", model="claude-opus-4-6"),
}
spread_metas["claude__op"]["primary_model_tier"] = "frontier"
sc = compute_routing_scorecard(spread_metas)
dbg_recs = [r for r in sc["recommendations"] if r.get("task_shape") == "debugging"]
assert dbg_recs and dbg_recs[0]["action"] == "INVESTIGATE", dbg_recs
assert dbg_recs[0]["evidence_packet"]["outlier_session_concentrated"] is True, dbg_recs

# Zero-skill/zero-hook HTML render + Agent Brief determinism ordering + audit pass
agg = {
    "meta": {"from": "2026-12-01", "to": "2026-12-17", "days_active": 10, "harnesses": ["claude"],
             "total_sessions": 5, "top_level_sessions": 5, "child_sessions": 0, "facets_analyzed": 4,
             "prompts": 15, "tool_calls": 50, "scope": {"scope_key": "all|all|30d", "label": "All"}},
    "by_harness": {"claude": {"sessions": 5, "prompts": 15, "tool_calls": 50, "errors": 0}},
    "hooks": {"events": 0, "skills": [], "active_skills": []},
    "hook_health": {"hooks": [], "summary": [], "totals": {}},
    "charts": {}, "projects": {}, "repositories": [], "skill_table": [], "skill_recommendations": [],
    "skill_costs": {"unattributed": {"sessions": 5}}, "review_escapes": review_escapes,
    "flow_determinism": fd, "model_routing": sc, "not_tracked": [],
}
agg["coaching_playbook"] = build_coaching_playbook(agg, {})
assert not any("baseline instructions" in str(c.get("title") or "").lower() for c in agg["coaching_playbook"]["for_you"]), agg["coaching_playbook"]
assert any("passing check" in str(c.get("title") or "").lower() for c in agg["coaching_playbook"]["for_you"]), agg["coaching_playbook"]
brief = build_agent_brief(agg)
assert brief["flow_determinism"]["verification_rate_pct"] == 40.0, brief["flow_determinism"]
md_brief = format_agent_brief_markdown(agg)
assert "Determinism Order" in md_brief and "## Flow Determinism" in md_brief, md_brief
html = render_html(agg, {})
assert 'id="section-flow-determinism"' in html and "Copy stub" in html
aud = audit_report(agg, html=html)
assert aud["ok"] is True, aud

# Closed-loop diff accountability: shrink big-skill from 18 KB -> 9 KB => immediate implemented_verified!
snap1 = build_snapshot(agg, skills_dirs=[os.path.join(tmp, "skills")], snapshot_id="snap-1")
with open(sk_file, "w", encoding="utf-8") as fh:
    fh.write("---\nname: big-skill\n---\n" + ("y" * 9000))
agg2 = copy.deepcopy(agg)
agg2["flow_determinism"] = compute_flow_determinism(
    metas, facets=facets, review_escapes=review_escapes,
    skill_sizes={"big-skill": os.path.getsize(sk_file)},
    skill_locations={"big-skill": {"scope": "repo", "label": "repo", "path": sk_file}},
)
snap2 = build_snapshot(agg2, skills_dirs=[os.path.join(tmp, "skills")], snapshot_id="snap-2")
diff = diff_snapshots(snap1, snap2, skills_dirs=[os.path.join(tmp, "skills")])
shrink_acct = [a for a in diff["accountability"] if a.get("action") == "shrink_to_code" and a.get("target") == "big-skill"]
assert shrink_acct and shrink_acct[0]["status"] == "implemented_verified", shrink_acct
assert "checks after edit" in _format_impact_from_metric({"name": "post_edit_verified_pct", "prev": 40.0, "curr": 80.0}, "implemented_verified")

# Negative mutant proofs: debrief audit MUST catch injected determinism bugs!
mut1 = copy.deepcopy(agg)
mut1["flow_determinism"]["summary_kpis"]["verified_after_last_edit"] = 99
assert any(f["code"] == "det_verification_conservation" for f in audit_report(mut1)["findings"])

mut2 = copy.deepcopy(agg)
mut2["flow_determinism"]["repeated_chains"][0]["chain"] = "ghp_secret1234567890 -> pytest"
assert any(f["code"] == "det_chain_privacy" for f in audit_report(mut2)["findings"])

mut3 = copy.deepcopy(agg)
mut3["review_escapes"]["real_p0"] = 0
mut3["review_escapes"]["real_p1"] = 0
assert any(f["code"] == "det_false_green_honesty" for f in audit_report(mut3)["findings"])

mut_html = html.replace('data-det-metric="repeated-chains" data-det-value="1"', 'data-det-metric="repeated-chains" data-det-value="99"')
assert any(f["code"] == "det_html_consistency" for f in audit_report(agg, html=mut_html)["findings"])
PY
  ok "Stage-3 determinism engine, subagent rollups, spread guard, closed-loop diff, and audit mutants"
else
  no "Stage-3 determinism engine, subagent rollups, spread guard, closed-loop diff, and audit mutants"
fi

# 4. Live-data calibration & review regressions:
#    - scratch/brain/tmp paths excluded from code edits; repo YAML counts as code
#    - read-only inspect & shell-keyword chains dropped (both Stage 1 and Stage 3); substantive chains preserved
#    - Muse date-sharded YYYY/MM/DD/<sid>/session.jsonl discovery (+ subagents)
#    - false_green reads real pr_escapes list & categories even when entry["prs"] is an int
#    - central T3 worktree paths collapse to the real repo name (not ".t3")
#    - canonical rung-5 label ("5. Model Escalation") & demo HTML exercises Flow Determinism card
if python3 - "${ROOT}" "${TMP}" <<'PY'; then
import json, os, sys
root, tmp = sys.argv[1], sys.argv[2]
sys.path.insert(0, os.path.join(root, "scripts", "lib"))

import debrief_extract_muse as ex_mu
from debrief_flow import FlowTracker, classify_edited_path, compute_flow_determinism
from debrief_render_flow import render_flow_determinism_card
from debrief_repos import normalize_repo_name

# 4a. Scratch / brain / tmp paths are not repo code edits; repo YAML is code
assert classify_edited_path("/Users/alice/.gemini/antigravity-cli/brain/abc/scratch/draft_issues.py") == "other"
assert classify_edited_path("/Users/alice/.t3/userdata/brain/abc/scratch/helper.sh") == "other"
assert classify_edited_path("/tmp/one_off.py") == "other"
assert classify_edited_path("/private/var/folders/xx/tmp.py") == "other"
assert classify_edited_path("config/settings.yaml") == "code"
assert classify_edited_path(".github/workflows/ci.yml") == "code"

# 4b. Read-only inspect chains & shell keywords dropped; substantive chains preserved cleanly
ft = FlowTracker()
for i, cmd in enumerate([
    "rg -n foo src/ | head -n 20 && rg -n bar src/ | head -n 20",
    "sed -n '1,20p' a.go | rg -n func | head -n 10",
    "for r in a b; do echo $r; done && for x in c d; do echo $x; done",
    "go test ./... | head -n 30 && go vet ./...",
    "gh pr view 12 --json state && gh api repos/o/r/pulls/12/comments",
], 1):
    ft.record_shell_command(f"c{i}", cmd, turn=i, epoch=100.0 + i)
    ft.record_tool_result(f"c{i}", ok=True, epoch=100.5 + i)
chain_strs = {c["chain"] for c in ft.to_meta()["command_chains"]}
assert not any(tok in s for s in chain_strs for tok in ("rg", "sed", "head", "for", "do")), chain_strs
assert "go test -> go vet" in chain_strs, chain_strs
assert "gh pr view -> gh api" in chain_strs, chain_strs

# 4c. Muse date-sharded discovery (YYYY/MM/DD/<sid>/session.jsonl + subagent)
muse_root = os.path.join(tmp, "muse-sharded", "sessions")
m_main = os.path.join(muse_root, "2026", "11", "24", "sess-root", "session.jsonl")
m_sub = os.path.join(muse_root, "2026", "11", "24", "sess-root", "subagent", "sess-child", "session.jsonl")
for p in (m_main, m_sub):
    os.makedirs(os.path.dirname(p), exist_ok=True)
    with open(p, "w", encoding="utf-8") as fh:
        fh.write(json.dumps({"type": "session_meta", "id": os.path.basename(os.path.dirname(p))}) + "\n")
found_paths = {os.path.abspath(p) for p, _ in ex_mu.discover([muse_root], 0)}
assert os.path.abspath(m_main) in found_paths and os.path.abspath(m_sub) in found_paths, found_paths

# 4d. false_green reads pr_escapes list & categories when entry["prs"] is an integer, and Stage-3 drops noisy cached chains
metas = {}
for idx in range(3):
    sid = f"fg-{idx}"
    metas[f"agy__{sid}"] = {
        "meta_version": 14, "id": sid, "harness": "agy",
        "project": "/Users/alice/.t3/worktrees/eshu/t3-52fda953-a186d616179594dc",
        "languages": {"Go": 5},
        "flow": {
            "observability": "full", "code_edits_confirmed": 2, "doc_edits_confirmed": 0,
            "last_edit_seq": 4, "last_edit_turn": 2, "last_edit_epoch": 100.0,
            "last_passing_check_seq": 5, "last_passing_check_turn": 2, "last_passing_check_epoch": 101.0,
            "last_passing_check_kind": "test", "passing_checks": 1, "failing_checks": 0,
            "verified_after_last_edit": True,
            "command_chains": [
                {"chain": "rg -n -> head -> rg -n -> head", "steps": 4, "count": 5, "mode": "compound"},
                {"chain": "go test -> go vet", "steps": 2, "count": 2, "mode": "compound"},
            ],
        },
    }
facets = {f"agy__fg-{i}": {"outcome": "fully_achieved"} for i in range(3)}
re_int_prs = {
    "prs_reviewed": 3, "real_p0": 0, "real_p1": 1,
    "per_session": {
        "agy__fg-0": {
            "prs": 2, "blamed_prs": 2, "real_p0": 0, "real_p1": 1,
            "pr_escapes": [{"pr_key": "linuxdynasty/debrief#19", "p0": 0, "p1": 1, "cats": {"false-green-proof": 2}}],
        },
    },
}
fd_reg = compute_flow_determinism(metas, facets=facets, review_escapes=re_int_prs)
ex0 = fd_reg["false_green"]["examples"][0]
assert ex0["prs"] == ["linuxdynasty/debrief#19"], ex0
assert "false-green-proof" in ex0["categories"], ex0
assert fd_reg["false_green"]["top_categories"].get("false-green-proof") == 2, fd_reg["false_green"]
assert [c["chain"] for c in fd_reg["repeated_chains"]] == ["go test -> go vet"], fd_reg["repeated_chains"]
assert fd_reg["verification"]["by_repo"][0]["repo"] == "eshu", fd_reg["verification"]["by_repo"]

# 4e. Central T3 worktree repo-name normalization (including when parent .t3 dir exists on disk)
t3_real = os.path.join(tmp, ".t3")
os.makedirs(t3_real, exist_ok=True)
assert normalize_repo_name(os.path.join(t3_real, "worktrees", "eshu", "t3-1cdc429a-4db7528674d01256")) == "eshu"
assert normalize_repo_name("/Users/alice/.t3/worktrees/eshu/t3-52fda953-a186d616179594dc") == "eshu"
assert normalize_repo_name("-Users-alice--t3-worktrees-eshu-t3-52fda953-a186d616179594dc") == "eshu"

# 4f. Canonical rung-5 label & demo HTML renders Flow Determinism card
card_html = render_flow_determinism_card({"flow_determinism": fd_reg})
assert "5. Model Escalation" in card_html and "Stronger Model" not in card_html, card_html
demo_html = open(os.path.join(root, "examples", "demo-sample-report.html"), encoding="utf-8").read()
assert 'id="section-flow-determinism"' in demo_html and "5. Model Escalation" in demo_html
PY
  ok "Live-data calibration regressions (scratch paths, chain noise, Muse sharded discover, false_green pr_escapes, T3 worktree repo, demo card)"
else
  no "Live-data calibration regressions (scratch paths, chain noise, Muse sharded discover, false_green pr_escapes, T3 worktree repo, demo card)"
fi

echo "PASS test-debrief-flow-determinism: ${PASS} passed, ${FAIL} failed"
[ "${FAIL}" -eq 0 ]
