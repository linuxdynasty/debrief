#!/usr/bin/env bash
# scripts/tests/test-debrief-classifiers-routing.sh — Wave B1 behavioral regressions:
# 1) Hardened _REDIRECT_RE (negation-aware, phrase-anchored) + full-prompt classification across all 7 extractors
# 2) Post-load split interjection attribution (zero pre-load leakage, zero 1.0 x N duplication, legacy split fallback)
# 3) Orthogonal has_side_effects (never hijacks multi_file_impl/debugging) + subtle HTML badge
# 4) Tightened task shapes (heavy single-file refactor != small_edit_or_format; 2 routine errors != debugging)
# 5) Model tier priority (claude-opus-4-fast -> frontier, gpt-5.3-codex-spark -> frontier, muse/haiku/mini intact)
# 6) Wilson 95% CI + facets_count >= 5 floors for ESCALATE / DOWNGRADE
# 7) Causal stronger-tier side-effect verification (earlier read subagent never masks unchecked destructive command)
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
LIB="${ROOT}/scripts/lib"

PASS=0
FAIL=0
ok() {
	PASS=$((PASS + 1))
	printf 'ok - %s\n' "$1"
}
no() {
	FAIL=$((FAIL + 1))
	printf 'not ok - %s\n' "$1" >&2
}

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

# 1. _REDIRECT_RE positive/negative hardening + no 260-char truncation loss across all 7 extractors.
if python3 -B - "${LIB}" "${WORK}" <<'PYEOF'
import json
import os
import sqlite3
import sys

sys.path.insert(0, sys.argv[1])
work = sys.argv[2]

from debrief_common import META_SCHEMA_VERSION, classify_interjection
import debrief_extract_agy as ex_agy
import debrief_extract_claude as ex_claude
import debrief_extract_codex as ex_codex
import debrief_extract_cursor as ex_cursor
import debrief_extract_muse as ex_muse
import debrief_extract_opencode as ex_oc
import debrief_extract_pi as ex_pi

assert META_SCHEMA_VERSION == 13, META_SCHEMA_VERSION

# Routine forward directives / constraints / negated phrases MUST NOT classify as redirect_goal
non_redirects = [
    "don't add new deps",
    "do not use external libraries",
    "don't forget",
    "keep going",
    "continue",
    "finish the PR",
    "finish up",
    "make sure you run tests",
    "make sure to check CI",
    "focus on auth next",
    "remember to update the docs",
    "wait for CI",
    "back to the main task",
    "no need to revert that",
    "I told you not to revert that",
    "please try not to undo this change",
    "don't undo that change",
    "the stop hook fired cleanly",
]
for txt in non_redirects:
    got = classify_interjection(txt)
    assert got != "redirect_goal", f"false positive redirect_goal for {txt!r} (got {got!r})"

# Genuine course-corrections MUST classify as redirect_goal
redirects = [
    "stop, wrong file — revert that and do X instead",
    "stop doing that",
    "use sqlite instead of postgres",
    "wrong file, edit routing.py",
    "you missed the edge case",
    "you skipped step 2",
    "actually do X instead",
    "revert that",
    "undo that",
    "don't touch the schema",
    "not what I asked",
    "go back to the previous implementation",
    "please stop",
    "that's wrong",
    "stop, you missed X — go back and fix Y",
]
for txt in redirects:
    got = classify_interjection(txt)
    assert got == "redirect_goal", f"missed redirect_goal for {txt!r} (got {got!r})"

# Redirect placed AFTER 400 chars of pasted log text MUST classify as redirect_goal across all 7 extractors
long_log = ("INFO 2026-11-28 processing batch item ok; " * 12) + "stop, wrong file — revert that and do X instead"
assert len(long_log) > 400
assert classify_interjection(long_log) == "redirect_goal"

# Claude
p_cl = os.path.join(work, "long-cl.jsonl")
with open(p_cl, "w", encoding="utf-8") as fh:
    for rec in [
        {"type": "user", "timestamp": "2026-11-28T10:00:00Z", "message": {"content": "Start task"}},
        {"type": "assistant", "timestamp": "2026-11-28T10:00:05Z", "message": {"id": "m1", "model": "claude-sonnet-4-6", "content": [{"type": "text", "text": "Working"}]}},
        {"type": "user", "timestamp": "2026-11-28T10:00:10Z", "message": {"content": long_log}},
    ]:
        fh.write(json.dumps(rec) + "\n")
m_cl, d_cl = ex_claude.extract_session(p_cl, 1000.0)
assert m_cl["interjection_reasons"].get("redirect_goal") == 1, m_cl["interjection_reasons"]
assert len(d_cl["user_prompts"][1]) <= 260, len(d_cl["user_prompts"][1])

# Codex
p_cx = os.path.join(work, "rollout-2026-11-28-aaaa1111-2222-3333-4444-555555555555.jsonl")
with open(p_cx, "w", encoding="utf-8") as fh:
    for rec in [
        {"type": "session_meta", "timestamp": "2026-11-28T10:00:00Z", "payload": {"id": "cx-long", "cwd": "/repo/app"}},
        {"type": "response_item", "timestamp": "2026-11-28T10:00:01Z", "payload": {"type": "message", "role": "user", "content": "Start task"}},
        {"type": "response_item", "timestamp": "2026-11-28T10:00:05Z", "payload": {"type": "message", "role": "user", "content": long_log}},
    ]:
        fh.write(json.dumps(rec) + "\n")
m_cx, d_cx = ex_codex.extract_session(p_cx, 1000.0)
assert m_cx["interjection_reasons"].get("redirect_goal") == 1, m_cx["interjection_reasons"]
assert len(d_cx["user_prompts"][1]) <= 260

# OpenCode v2
oc_db = os.path.join(work, "long-oc.db")
con = sqlite3.connect(oc_db)
con.execute("CREATE TABLE session_v2 (id TEXT, parent_id TEXT, directory TEXT, model TEXT, time_created INTEGER, time_updated INTEGER, tokens_input INTEGER, tokens_output INTEGER, tokens_cache_read INTEGER, tokens_cache_write INTEGER)")
con.execute("CREATE TABLE session_message (session_id TEXT, seq INTEGER, type TEXT, time_created INTEGER, data TEXT)")
con.execute("INSERT INTO session_v2 VALUES ('oc-long', NULL, '/repo/app', 'claude-sonnet-4-6', 1764320000000, 1764320060000, 0, 0, 0, 0)")
con.execute("INSERT INTO session_message VALUES ('oc-long', 1, 'user', 1764320001000, ?)", (json.dumps({"text": "Start task"}),))
con.execute("INSERT INTO session_message VALUES ('oc-long', 2, 'user', 1764320005000, ?)", (json.dumps({"text": long_log}),))
con.commit()
con.close()
m_oc, d_oc = ex_oc.extract_session(f"{oc_db}#v2:oc-long", 1000.0)
assert m_oc["interjection_reasons"].get("redirect_goal") == 1, m_oc["interjection_reasons"]
assert len(d_oc["user_prompts"][1]) <= 260

# Agy
p_agy = os.path.join(work, "agy-long", ".system_generated", "logs", "transcript.jsonl")
os.makedirs(os.path.dirname(p_agy), exist_ok=True)
with open(p_agy, "w", encoding="utf-8") as fh:
    for rec in [
        {"type": "USER_INPUT", "created_at": "2026-11-28T10:00:00Z", "text": "Start task"},
        {"type": "USER_INPUT", "created_at": "2026-11-28T10:00:10Z", "text": long_log},
    ]:
        fh.write(json.dumps(rec) + "\n")
m_agy, d_agy = ex_agy.extract_session(p_agy, 1000.0)
assert m_agy["interjection_reasons"].get("redirect_goal") == 1, m_agy["interjection_reasons"]
assert len(d_agy["user_prompts"][1]) <= 260

# Muse
p_muse = os.path.join(work, "muse-long", "session.jsonl")
os.makedirs(os.path.dirname(p_muse), exist_ok=True)
with open(p_muse, "w", encoding="utf-8") as fh:
    for rec in [
        {"recorded_at": "2026-11-28T10:00:00Z", "stream": {"id": "muse-long"}, "payload_type": "runtime.user_intent.accepted", "payload": {"record": {"text": "Start task"}}},
        {"recorded_at": "2026-11-28T10:00:10Z", "stream": {"id": "muse-long"}, "payload_type": "runtime.user_intent.accepted", "payload": {"record": {"text": long_log}}},
    ]:
        fh.write(json.dumps(rec) + "\n")
m_muse, d_muse = ex_muse.extract_session(p_muse, 1000.0)
assert m_muse["interjection_reasons"].get("redirect_goal") == 1, m_muse["interjection_reasons"]
assert len(d_muse["user_prompts"][1]) <= 260

# Pi
p_pi = os.path.join(work, "2026-11-28T10:00:00Z_pi-long.jsonl")
with open(p_pi, "w", encoding="utf-8") as fh:
    for rec in [
        {"type": "session", "id": "pi-long", "cwd": "/repo/app", "timestamp": "2026-11-28T10:00:00Z"},
        {"type": "message", "timestamp": "2026-11-28T10:00:01Z", "message": {"role": "user", "content": "Start task"}},
        {"type": "message", "timestamp": "2026-11-28T10:00:10Z", "message": {"role": "user", "content": long_log}},
    ]:
        fh.write(json.dumps(rec) + "\n")
m_pi, d_pi = ex_pi.extract_session(p_pi, 1000.0)
assert m_pi["interjection_reasons"].get("redirect_goal") == 1, m_pi["interjection_reasons"]
assert len(d_pi["user_prompts"][1]) <= 260

# Cursor
p_cur = os.path.join(work, "cur-long.jsonl")
with open(p_cur, "w", encoding="utf-8") as fh:
    for rec in [
        {"role": "user", "timestamp": "2026-11-28T10:00:00Z", "message": {"content": [{"type": "text", "text": "<user_query>Start task</user_query>"}]}},
        {"role": "user", "timestamp": "2026-11-28T10:00:10Z", "message": {"content": [{"type": "text", "text": f"<user_query>{long_log}</user_query>"}]}},
    ]:
        fh.write(json.dumps(rec) + "\n")
m_cur, d_cur = ex_cursor.extract_session(p_cur, 1000.0)
assert m_cur["interjection_reasons"].get("redirect_goal") == 1, m_cur["interjection_reasons"]
assert len(d_cur["user_prompts"][1]) <= 260
PYEOF
then
	ok "hardened _REDIRECT_RE and full-prompt classification (>400 chars) across all 7 extractors"
else
	no "hardened _REDIRECT_RE and full-prompt classification (>400 chars) across all 7 extractors"
fi

# 2. Post-load split interjection attribution (no post-redirect blame, split credit, unattributed residual, legacy split).
if python3 -B - "${LIB}" "${WORK}" <<'PYEOF'
import json
import os
import sys

sys.path.insert(0, sys.argv[1])
work = sys.argv[2]

import debrief_extract_claude as ex_claude
from debrief_insights import interjection_reason_stats

# Case A: load skill-a -> redirect -> load skill-b => skill-a gets 1.0, skill-b gets 0.0
p_seq = os.path.join(work, "seq-redir.jsonl")
with open(p_seq, "w", encoding="utf-8") as fh:
    for rec in [
        {"type": "user", "timestamp": "2026-11-28T10:00:00Z", "message": {"content": "Start work"}},
        {"type": "assistant", "timestamp": "2026-11-28T10:00:05Z", "message": {"id": "a1", "model": "claude-sonnet-4-6", "content": [{"type": "tool_use", "id": "s1", "name": "Skill", "input": {"skill": "skill-a"}}]}},
        {"type": "user", "timestamp": "2026-11-28T10:00:10Z", "message": {"content": "stop, wrong file — revert that"}},
        {"type": "assistant", "timestamp": "2026-11-28T10:00:15Z", "message": {"id": "a2", "model": "claude-sonnet-4-6", "content": [{"type": "tool_use", "id": "s2", "name": "Skill", "input": {"skill": "skill-b"}}]}},
    ]:
        fh.write(json.dumps(rec) + "\n")
m_seq, _ = ex_claude.extract_session(p_seq, 1000.0)
assert m_seq["skill_loads"] == ["skill-a", "skill-b"], m_seq["skill_loads"]
assert m_seq["interjection_reasons_by_skill"] == {"skill-a": {"redirect_goal": 1.0}}, m_seq["interjection_reasons_by_skill"]
g_seq, ps_seq, un_seq = interjection_reason_stats([m_seq], [m_seq])
assert g_seq["redirect_goal"] == 1
assert ps_seq.get("skill-a", {}).get("redirect_goal") == 1.0, ps_seq
assert ps_seq.get("skill-b", {}).get("redirect_goal", 0.0) == 0.0, ps_seq
assert un_seq == {}, un_seq

# Case B: load skill-a + skill-b -> redirect => 0.5 each (NOT 1.0 each!)
p_both = os.path.join(work, "both-redir.jsonl")
with open(p_both, "w", encoding="utf-8") as fh:
    for rec in [
        {"type": "user", "timestamp": "2026-11-28T10:00:00Z", "message": {"content": "Start work"}},
        {"type": "assistant", "timestamp": "2026-11-28T10:00:05Z", "message": {"id": "b1", "model": "claude-sonnet-4-6", "content": [
            {"type": "tool_use", "id": "s1", "name": "Skill", "input": {"skill": "skill-a"}},
            {"type": "tool_use", "id": "s2", "name": "Skill", "input": {"skill": "skill-b"}},
        ]}},
        {"type": "user", "timestamp": "2026-11-28T10:00:10Z", "message": {"content": "you missed the validation step"}},
    ]:
        fh.write(json.dumps(rec) + "\n")
m_both, _ = ex_claude.extract_session(p_both, 1000.0)
assert m_both["interjection_reasons_by_skill"] == {
    "skill-a": {"redirect_goal": 0.5},
    "skill-b": {"redirect_goal": 0.5},
}, m_both["interjection_reasons_by_skill"]
_, ps_both, un_both = interjection_reason_stats([m_both], [m_both])
assert ps_both["skill-a"]["redirect_goal"] == 0.5 and ps_both["skill-b"]["redirect_goal"] == 0.5, ps_both
assert un_both == {}, un_both

# Case C: redirect BEFORE any skill loads, then load skill-c => unattributed=1.0, skill-c=0.0
p_pre = os.path.join(work, "pre-redir.jsonl")
with open(p_pre, "w", encoding="utf-8") as fh:
    for rec in [
        {"type": "user", "timestamp": "2026-11-28T10:00:00Z", "message": {"content": "Start work"}},
        {"type": "user", "timestamp": "2026-11-28T10:00:05Z", "message": {"content": "not what I asked"}},
        {"type": "assistant", "timestamp": "2026-11-28T10:00:10Z", "message": {"id": "c1", "model": "claude-sonnet-4-6", "content": [{"type": "tool_use", "id": "s1", "name": "Skill", "input": {"skill": "skill-c"}}]}},
    ]:
        fh.write(json.dumps(rec) + "\n")
m_pre, _ = ex_claude.extract_session(p_pre, 1000.0)
assert m_pre["interjection_reasons_by_skill"] == {}, m_pre["interjection_reasons_by_skill"]
_, ps_pre, un_pre = interjection_reason_stats([m_pre], [m_pre])
assert ps_pre == {}, ps_pre
assert un_pre == {"redirect_goal": 1.0}, un_pre

# Case D: legacy meta (no interjection_reasons_by_skill) splits 1/N instead of 1.0 x N duplication
legacy = {"id": "leg-1", "harness": "claude", "skill_loads": ["s1", "s2", "s3", "s4"], "interjection_reasons": {"redirect_goal": 2}}
_, ps_leg, un_leg = interjection_reason_stats([legacy], [legacy])
assert all(ps_leg[sk]["redirect_goal"] == 0.5 for sk in ("s1", "s2", "s3", "s4")), ps_leg
assert abs(sum(ps_leg[sk]["redirect_goal"] for sk in ps_leg) - 2.0) < 1e-6
assert un_leg == {}, un_leg
PYEOF
then
	ok "post-load split interjection attribution prevents post-redirect blame and N-way double-counting"
else
	no "post-load split interjection attribution prevents post-redirect blame and N-way double-counting"
fi

# 3. Orthogonal has_side_effects, tightened task shapes, and model tier priority.
if python3 -B - "${LIB}" "${WORK}" <<'PYEOF'
import json
import os
import sys

sys.path.insert(0, sys.argv[1])
work = sys.argv[2]

import debrief_extract_claude as ex_claude
from debrief_render_routing import render_model_routing_card
from debrief_routing import _SIMPLE_SHAPES, classify_model_tier, classify_task_shape, compute_routing_scorecard

# Orthogonal has_side_effects: multi_file_impl ending with git push keeps task_shape == "multi_file_impl" AND has_side_effects == True
p_push = os.path.join(work, "mf-push.jsonl")
with open(p_push, "w", encoding="utf-8") as fh:
    for rec in [
        {"type": "user", "timestamp": "2026-11-28T10:00:00Z", "message": {"content": "Implement auth helper and push branch"}},
        {"type": "assistant", "timestamp": "2026-11-28T10:00:05Z", "message": {
            "id": "m1", "model": "claude-sonnet-4-6", "usage": {"input_tokens": 500, "output_tokens": 120},
            "content": [
                {"type": "tool_use", "id": "e1", "name": "Edit", "input": {"file_path": "/repo/a.py"}},
                {"type": "tool_use", "id": "e2", "name": "Edit", "input": {"file_path": "/repo/b.py"}},
                {"type": "tool_use", "id": "b1", "name": "Bash", "input": {"command": "git push origin feat/auth"}},
            ],
        }},
    ]:
        fh.write(json.dumps(rec) + "\n")
m_push, _ = ex_claude.extract_session(p_push, 1000.0)
assert m_push["task_shape"] == "multi_file_impl", m_push["task_shape"]
assert m_push["has_side_effects"] is True, m_push["has_side_effects"]
assert any(se["kind"] == "git_push" for se in m_push["side_effects"]), m_push["side_effects"]

# Rendered routing table includes subtle side-effects badge on multi_file_impl row
sc_push = compute_routing_scorecard({"claude__mf-push": m_push})
assert sc_push["by_shape_model"][0]["has_side_effects"] is True
assert sc_push["by_shape_model"][0]["side_effect_sessions"] == 1
html_push = render_model_routing_card({"model_routing": sc_push})
assert "Multi-File Impl" in html_push and "side effects</span>" in html_push, html_push

# Tightened small_edit_or_format: 15-edit single-file refactor MUST NOT be small_edit_or_format
heavy_single = classify_task_shape(
    tools={"Read": 3, "Edit": 15},
    edited_files={"big_parser.py"},
    prompts=["Refactor the parser state machine"],
)
assert heavy_single == "single_file_impl" and heavy_single not in _SIMPLE_SHAPES, heavy_single

# 10 clean frontier single_file_impl sessions MUST NEVER emit DOWNGRADE
sf_metas = {}
sf_facets = {}
for i in range(10):
    k = f"claude__sf-{i}"
    sf_metas[k] = {
        "id": f"sf-{i}", "harness": "claude",
        "primary_model": "claude-opus-4-6", "model_tier": "frontier",
        "task_shape": heavy_single, "tokens_in": 4000, "tokens_out": 800,
        "tool_calls": 18, "tools": {"Read": 3, "Edit": 15}, "errors": {},
        "side_effects": [], "has_side_effects": False, "checked_by_stronger_tier": False,
    }
    sf_facets[k] = {"outcome": "fully_achieved"}
sc_sf = compute_routing_scorecard(sf_metas, facets=sf_facets)
assert not any(r["action"] == "DOWNGRADE" for r in sc_sf["recommendations"]), sc_sf["recommendations"]

# Tightened debugging: 2 routine errors on a feature session MUST NOT classify as debugging
feat_with_2_errs = classify_task_shape(
    tools={"Read": 5, "Edit": 4, "Bash": 3},
    errors={"Bash": 2},
    edited_files={"a.py", "b.py"},
    prompts=["Add structured error handling for API timeouts"],
)
assert feat_with_2_errs == "multi_file_impl", feat_with_2_errs

# Prompt merely mentioning "error" with 1 Read tool call MUST NOT classify as debugging
read_mention_err = classify_task_shape(
    tools={"Read": 1},
    prompts=["Where is the error response serialized?"],
)
assert read_mention_err == "lookup_read_only", read_mention_err

# Concrete debugging signals DO classify as debugging:
assert classify_task_shape(
    tools={"Bash": 10},
    errors={"Bash": 3},
    prompts=["Run suite"],
) == "debugging"
assert classify_task_shape(
    tools={"Bash": 4, "Edit": 2},
    edited_files={"a.py", "b.py"},
    check_retry_loops=1,
    prompts=["Update handler"],
) == "debugging"
assert classify_task_shape(
    tools={"Bash": 2},
    commands=["pytest tests/"],
    prompts=["Diagnose crash in parser"],
) == "debugging"

# Tier priority: frontier/standard model families beat generic fast/spark tokens
tier_cases = [
    ("claude-opus-4-fast", "frontier"),
    ("gpt-5.3-codex-spark", "frontier"),
    ("codex-spark", "standard"),
    ("claude-sonnet-4-fast", "standard"),
    ("muse-spark-1.3", "standard"),
    ("muse-ember-1.0", "fast"),
    ("muse-wonder-full-1.0", "frontier"),
    ("claude-haiku-4-5", "fast"),
    ("claude-instant-1.2", "fast"),
    ("gpt-5-mini", "fast"),
    ("gpt-5-nano", "fast"),
    ("o3-mini", "fast"),
    ("gemini-2.5-flash", "fast"),
    ("gemini-2.5-pro", "frontier"),
    ("gemini-3-pro", "frontier"),
    ("acme-fast-v1", "fast"),
]
for model_name, want_tier in tier_cases:
    got_tier = classify_model_tier(model_name)
    assert got_tier == want_tier, f"{model_name!r} -> {got_tier!r}, want {want_tier!r}"
PYEOF
then
	ok "orthogonal has_side_effects, tightened task shapes, and model tier priority"
else
	no "orthogonal has_side_effects, tightened task shapes, and model tier priority"
fi

# 4. Wilson 95% CI + facets_count >= 5 floors for DOWNGRADE and ESCALATE.
if python3 -B - "${LIB}" <<'PYEOF'
import sys

sys.path.insert(0, sys.argv[1])
from debrief_routing_scorecard import MIN_ROUTING_FACETS, _wilson_ci, compute_routing_scorecard

assert MIN_ROUTING_FACETS == 5
lo5, hi5 = _wilson_ci(5, 5)
assert 0.50 <= lo5 < 0.60 and hi5 == 1.0, (lo5, hi5)
lo4, _ = _wilson_ci(4, 5)
assert lo4 < 0.50, lo4
_, hi05 = _wilson_ci(0, 5)
assert hi05 < 0.50, hi05

def _make_ro_metas(prefix, count):
    return {
        f"claude__{prefix}-{i}": {
            "id": f"{prefix}-{i}", "harness": "claude",
            "primary_model": "claude-opus-4-6", "model_tier": "frontier",
            "task_shape": "lookup_read_only", "tokens_in": 1000, "tokens_out": 100,
            "tool_calls": 4, "tools": {"Read": 4}, "errors": {},
            "model_transitions": [], "side_effects": [], "checked_by_stronger_tier": False,
        }
        for i in range(count)
    }

# (a) DOWNGRADE NEVER fires with facets_count == 0 (sr is None) even with 10 clean sessions
sc_zero = compute_routing_scorecard(_make_ro_metas("z", 10), facets={})
assert not any(r["action"] == "DOWNGRADE" for r in sc_zero["recommendations"]), sc_zero["recommendations"]

# (b) DOWNGRADE NEVER fires with facets_count == 3 (3/3)
m3 = _make_ro_metas("f3", 3)
f3 = {k: {"outcome": "fully_achieved"} for k in m3}
sc_3 = compute_routing_scorecard(m3, facets=f3)
assert not any(r["action"] == "DOWNGRADE" for r in sc_3["recommendations"]), sc_3["recommendations"]

# (c) DOWNGRADE NEVER fires with 4/5 (Wilson low = 0.376 < 0.50)
m45 = _make_ro_metas("f45", 5)
f45 = {k: {"outcome": "fully_achieved" if idx < 4 else "not_achieved"} for idx, k in enumerate(sorted(m45))}
sc_45 = compute_routing_scorecard(m45, facets=f45)
assert not any(r["action"] == "DOWNGRADE" for r in sc_45["recommendations"]), sc_45["recommendations"]

# (d) DOWNGRADE DOES fire with 5/5 clean facets (Wilson low = 0.566 >= 0.50)
m55 = _make_ro_metas("f55", 5)
f55 = {k: {"outcome": "fully_achieved"} for k in m55}
sc_55 = compute_routing_scorecard(m55, facets=f55)
assert any(r["action"] == "DOWNGRADE" for r in sc_55["recommendations"]), sc_55["recommendations"]

def _make_fast_metas(prefix, count):
    return {
        f"claude__{prefix}-{i}": {
            "id": f"{prefix}-{i}", "harness": "claude",
            "primary_model": "claude-haiku-4-5", "model_tier": "fast",
            "task_shape": "multi_file_impl", "tokens_in": 1000, "tokens_out": 200,
            "tool_calls": 10, "tools": {"Edit": 5, "Read": 5}, "errors": {},
            "model_transitions": [], "side_effects": [], "checked_by_stronger_tier": False,
        }
        for i in range(count)
    }

# (e) ESCALATE NEVER fires from 1 bad facet out of 10 sessions (facets_count == 1, 0/1)
m10 = _make_fast_metas("e10", 10)
f_one_bad = {"claude__e10-0": {"outcome": "not_achieved"}}
sc_one_bad = compute_routing_scorecard(m10, facets=f_one_bad)
assert not any(r["action"] == "ESCALATE" for r in sc_one_bad["recommendations"]), sc_one_bad["recommendations"]

# (f) 0/5 bad facets WITHOUT an observed higher-tier model in claude emits INVESTIGATE (never ESCALATE);
# WITH an observed higher-tier model in claude it DOES emit ESCALATE (facets_count == 5, Wilson high = 0.434 < 0.75)
m5_bad = _make_fast_metas("e5", 5)
f_five_bad = {k: {"outcome": "not_achieved"} for k in m5_bad}
sc_five_bad_no_alt = compute_routing_scorecard(m5_bad, facets=f_five_bad)
assert not any(r["action"] == "ESCALATE" for r in sc_five_bad_no_alt["recommendations"]), sc_five_bad_no_alt["recommendations"]
inv_no_alt = next(r for r in sc_five_bad_no_alt["recommendations"] if r["action"] == "INVESTIGATE")
assert inv_no_alt["evidence_packet"]["higher_tier_available"] is False, inv_no_alt

m5_bad_with_higher = dict(m5_bad)
m5_bad_with_higher["claude__sonnet-ref"] = {
    "id": "sonnet-ref", "harness": "claude",
    "primary_model": "claude-sonnet-4-6", "model_tier": "standard",
    "task_shape": "planning_or_review", "tokens_in": 1000, "tokens_out": 200,
    "tool_calls": 4, "tools": {"Read": 4}, "errors": {},
    "model_transitions": [], "side_effects": [], "checked_by_stronger_tier": False,
}
sc_five_bad = compute_routing_scorecard(m5_bad_with_higher, facets=f_five_bad)
assert any(r["action"] == "ESCALATE" for r in sc_five_bad["recommendations"]), sc_five_bad["recommendations"]
PYEOF
then
	ok "Wilson 95% CI and facets_count >= 5 floors guard ESCALATE and DOWNGRADE"
else
	no "Wilson 95% CI and facets_count >= 5 floors guard ESCALATE and DOWNGRADE"
fi

# 5. Causal stronger-tier side-effect verification (earlier read subagent never masks unchecked destructive command).
if python3 -B - "${LIB}" <<'PYEOF'
import sys

sys.path.insert(0, sys.argv[1])
from debrief_routing_scorecard import compute_routing_scorecard

# Case 1: Fast parent runs earlier frontier read subagent (t=1050..1100), THEN runs destructive rm -rf at t=1400 -> MUST stay UNCHECKED!
metas_early_read = {
    "claude__fast-main": {
        "id": "fast-main", "harness": "claude",
        "primary_model": "claude-haiku-4-5", "model_tier": "fast",
        "task_shape": "multi_file_impl", "first_epoch": 1000, "last_epoch": 1500,
        "tokens_in": 1000, "tokens_out": 200, "tool_calls": 6, "tools": {"Edit": 4, "Bash": 2}, "errors": {},
        "model_transitions": [],
        "has_side_effects": True,
        "side_effects": [{"kind": "destructive_rm", "command": "rm -rf", "tier": "fast", "turn": 4, "epoch": 1400.0}],
        "checked_by_stronger_tier": False,
        "child_sessions": ["early-read-sub"],
    },
    "claude__early-read-sub": {
        "id": "early-read-sub", "harness": "claude",
        "parent_session": "fast-main",
        "primary_model": "claude-opus-4-6", "model_tier": "frontier",
        "task_shape": "lookup_read_only", "first_epoch": 1050, "last_epoch": 1100,
        "tokens_in": 500, "tokens_out": 100, "tool_calls": 3, "tools": {"Read": 3}, "errors": {},
        "model_transitions": [], "side_effects": [], "checked_by_stronger_tier": False,
    },
}
sc_early = compute_routing_scorecard(metas_early_read)
assert sc_early["unchecked_side_effects_count"] == 1, sc_early["unchecked_side_effects"]
assert sc_early["unchecked_side_effects"][0]["session_id"] == "fast-main", sc_early["unchecked_side_effects"]
assert any(r["action"] == "ADD_CHECK" for r in sc_early["recommendations"]), sc_early["recommendations"]

# Case 2: Same scenario WITHOUT per-command epoch on side_effects -> earlier read subagent STILL does NOT verify!
metas_early_no_ep = {
    "claude__fast-main": dict(metas_early_read["claude__fast-main"], side_effects=[{"kind": "destructive_rm", "command": "rm -rf", "tier": "fast"}]),
    "claude__early-read-sub": dict(metas_early_read["claude__early-read-sub"]),
}
sc_early_no_ep = compute_routing_scorecard(metas_early_no_ep)
assert sc_early_no_ep["unchecked_side_effects_count"] == 1, sc_early_no_ep["unchecked_side_effects"]

# Case 3: Post-action frontier verifier subagent spawned AT/AFTER the side effect (t=1420..1480 >= 1400) -> VERIFIED!
metas_post_verify = {
    "claude__fast-main": dict(metas_early_read["claude__fast-main"], child_sessions=["post-verifier"]),
    "claude__post-verifier": {
        "id": "post-verifier", "harness": "claude",
        "parent_session": "fast-main",
        "primary_model": "claude-opus-4-6", "model_tier": "frontier",
        "task_shape": "planning_or_review", "first_epoch": 1420, "last_epoch": 1480,
        "tokens_in": 500, "tokens_out": 100, "tool_calls": 3, "tools": {"Bash": 3}, "errors": {},
        "model_transitions": [], "side_effects": [], "checked_by_stronger_tier": False,
    },
}
sc_post = compute_routing_scorecard(metas_post_verify)
assert sc_post["unchecked_side_effects_count"] == 0, sc_post["unchecked_side_effects"]

# Case 4: Unrelated earlier frontier read-only session in same team that ended BEFORE fast session started -> UNCHECKED!
metas_team_early = {
    "claude__team-early-read": {
        "id": "team-early-read", "harness": "claude", "team_id": "t-1",
        "primary_model": "claude-opus-4-6", "model_tier": "frontier",
        "task_shape": "lookup_read_only", "first_epoch": 800, "last_epoch": 900,
        "subagents": 0, "tokens_in": 400, "tokens_out": 80, "tool_calls": 2, "tools": {"Read": 2}, "errors": {},
        "model_transitions": [], "side_effects": [], "checked_by_stronger_tier": False,
    },
    "claude__team-fast-push": {
        "id": "team-fast-push", "harness": "claude", "team_id": "t-1",
        "primary_model": "claude-haiku-4-5", "model_tier": "fast",
        "task_shape": "multi_file_impl", "first_epoch": 1000, "last_epoch": 1200,
        "tokens_in": 800, "tokens_out": 150, "tool_calls": 5, "tools": {"Edit": 4, "Bash": 1}, "errors": {},
        "model_transitions": [],
        "has_side_effects": True,
        "side_effects": [{"kind": "git_push", "command": "git push", "tier": "fast", "turn": 3, "epoch": 1150.0}],
        "checked_by_stronger_tier": False,
    },
}
sc_team = compute_routing_scorecard(metas_team_early)
assert sc_team["unchecked_side_effects_count"] == 1, sc_team["unchecked_side_effects"]

# Case 5: Read-only team ancestor ending between k_first and k_last when se_ep is missing/0 -> UNCHECKED!
from debrief_routing_scorecard import _tree_stronger_tier_verified

metas_team_mid = {
    "claude__team-ro-mid": {
        "id": "team-ro-mid", "harness": "claude", "team_id": "t-2",
        "primary_model": "claude-opus-4-6", "model_tier": "frontier",
        "task_shape": "lookup_read_only", "first_epoch": 950, "last_epoch": 1100,
        "subagents": 0, "tokens_in": 400, "tokens_out": 80, "tool_calls": 2, "tools": {"Read": 2}, "errors": {},
        "model_transitions": [], "side_effects": [], "checked_by_stronger_tier": False,
    },
    "claude__team-fast-no-ep": {
        "id": "team-fast-no-ep", "harness": "claude", "team_id": "t-2",
        "primary_model": "claude-haiku-4-5", "model_tier": "fast",
        "task_shape": "multi_file_impl", "first_epoch": 1000, "last_epoch": 1200,
        "tokens_in": 800, "tokens_out": 150, "tool_calls": 5, "tools": {"Edit": 4, "Bash": 1}, "errors": {},
        "model_transitions": [],
        "has_side_effects": True,
        "side_effects": [{"kind": "git_push", "command": "git push", "tier": "fast", "turn": 3, "epoch": 0}],
        "checked_by_stronger_tier": False,
    },
}
sinfo_mid = {
    "claude__team-ro-mid": ("claude", "claude-opus-4-6", "frontier"),
    "claude__team-fast-no-ep": ("claude", "claude-haiku-4-5", "fast"),
}
assert _tree_stronger_tier_verified(
    "claude__team-fast-no-ep",
    metas_team_mid["claude__team-fast-no-ep"],
    metas_team_mid["claude__team-fast-no-ep"]["side_effects"],
    True,
    {"claude__team-fast-no-ep": "claude__team-ro-mid"},
    {},
    sinfo_mid,
    metas_team_mid,
) is False, "read-only team ancestor ending between k_first and k_last must NOT verify"
sc_team_mid = compute_routing_scorecard(metas_team_mid)
assert sc_team_mid["unchecked_side_effects_count"] == 1, sc_team_mid["unchecked_side_effects"]

# Case 6: Read-only team ancestor with missing/0 timestamps -> UNCHECKED!
metas_team_notime = {
    "claude__team-ro-notime": {
        "id": "team-ro-notime", "harness": "claude", "team_id": "t-3",
        "primary_model": "claude-opus-4-6", "model_tier": "frontier",
        "task_shape": "lookup_read_only", "first_epoch": 0, "last_epoch": 0,
        "subagents": 0, "tokens_in": 400, "tokens_out": 80, "tool_calls": 2, "tools": {"Read": 2}, "errors": {},
        "model_transitions": [], "side_effects": [], "checked_by_stronger_tier": False,
    },
    "claude__team-fast-notime": {
        "id": "team-fast-notime", "harness": "claude", "team_id": "t-3",
        "primary_model": "claude-haiku-4-5", "model_tier": "fast",
        "task_shape": "multi_file_impl", "first_epoch": 1000, "last_epoch": 1200,
        "tokens_in": 800, "tokens_out": 150, "tool_calls": 5, "tools": {"Edit": 4, "Bash": 1}, "errors": {},
        "model_transitions": [],
        "has_side_effects": True,
        "side_effects": [{"kind": "git_push", "command": "git push", "tier": "fast", "turn": 3}],
        "checked_by_stronger_tier": False,
    },
}
sinfo_notime = {
    "claude__team-ro-notime": ("claude", "claude-opus-4-6", "frontier"),
    "claude__team-fast-notime": ("claude", "claude-haiku-4-5", "fast"),
}
assert _tree_stronger_tier_verified(
    "claude__team-fast-notime",
    metas_team_notime["claude__team-fast-notime"],
    metas_team_notime["claude__team-fast-notime"]["side_effects"],
    True,
    {"claude__team-fast-notime": "claude__team-ro-notime"},
    {},
    sinfo_notime,
    metas_team_notime,
) is False, "read-only team ancestor with missing/0 timestamps must NOT verify"
sc_team_notime = compute_routing_scorecard(metas_team_notime)
assert sc_team_notime["unchecked_side_effects_count"] == 1, sc_team_notime["unchecked_side_effects"]

# Case 7: Non-read-only ancestor AND non-read-only descendant with missing/0 timestamps -> fail-closed (UNCHECKED!)
metas_fail_closed = {
    "claude__anc-notime": {
        "id": "anc-notime", "harness": "claude",
        "primary_model": "claude-opus-4-6", "model_tier": "frontier",
        "task_shape": "planning_or_review", "first_epoch": 0, "last_epoch": 0,
        "subagents": 1, "child_sessions": ["fast-mid"],
        "tokens_in": 600, "tokens_out": 120, "tool_calls": 3, "tools": {"Read": 2, "Agent": 1}, "errors": {},
        "model_transitions": [], "side_effects": [], "checked_by_stronger_tier": False,
    },
    "claude__fast-mid": {
        "id": "fast-mid", "harness": "claude",
        "parent_session": "anc-notime", "child_sessions": ["desc-notime"],
        "primary_model": "claude-haiku-4-5", "model_tier": "fast",
        "task_shape": "multi_file_impl", "first_epoch": 1000, "last_epoch": 1200,
        "tokens_in": 800, "tokens_out": 150, "tool_calls": 5, "tools": {"Edit": 4, "Bash": 1}, "errors": {},
        "model_transitions": [],
        "has_side_effects": True,
        "side_effects": [{"kind": "git_push", "command": "git push", "tier": "fast", "turn": 3}],
        "checked_by_stronger_tier": False,
    },
    "claude__desc-notime": {
        "id": "desc-notime", "harness": "claude",
        "parent_session": "fast-mid",
        "primary_model": "claude-opus-4-6", "model_tier": "frontier",
        "task_shape": "planning_or_review",
        "tokens_in": 500, "tokens_out": 100, "tool_calls": 3, "tools": {"Bash": 3}, "errors": {},
        "model_transitions": [], "side_effects": [], "checked_by_stronger_tier": False,
    },
}
sinfo_fc = {
    "claude__anc-notime": ("claude", "claude-opus-4-6", "frontier"),
    "claude__fast-mid": ("claude", "claude-haiku-4-5", "fast"),
    "claude__desc-notime": ("claude", "claude-opus-4-6", "frontier"),
}
assert _tree_stronger_tier_verified(
    "claude__fast-mid",
    metas_fail_closed["claude__fast-mid"],
    metas_fail_closed["claude__fast-mid"]["side_effects"],
    True,
    {"claude__fast-mid": "claude__anc-notime"},
    {"claude__fast-mid": ["claude__desc-notime"]},
    sinfo_fc,
    metas_fail_closed,
) is False, "non-read-only ancestor and descendant with missing/0 timestamps must NOT verify"
# Also fail-closed when side_effect carries an explicit epoch, and when fast session itself lacks timestamps
se_with_ep = [{"kind": "git_push", "command": "git push", "tier": "fast", "turn": 3, "epoch": 1150.0}]
assert _tree_stronger_tier_verified(
    "claude__fast-mid",
    metas_fail_closed["claude__fast-mid"],
    se_with_ep,
    True,
    {"claude__fast-mid": "claude__anc-notime"},
    {"claude__fast-mid": ["claude__desc-notime"]},
    sinfo_fc,
    metas_fail_closed,
) is False, "missing ancestor/descendant timestamps must stay fail-closed even with side-effect epoch"
metas_k_notime = {
    "claude__anc-timed": dict(metas_fail_closed["claude__anc-notime"], id="anc-timed", first_epoch=900, last_epoch=1300, child_sessions=["fast-notime"]),
    "claude__fast-notime": dict(metas_fail_closed["claude__fast-mid"], id="fast-notime", parent_session="anc-timed", child_sessions=["desc-timed"], first_epoch=0, last_epoch=0),
    "claude__desc-timed": dict(metas_fail_closed["claude__desc-notime"], id="desc-timed", parent_session="fast-notime", first_epoch=1150, last_epoch=1250),
}
sinfo_knt = {
    "claude__anc-timed": ("claude", "claude-opus-4-6", "frontier"),
    "claude__fast-notime": ("claude", "claude-haiku-4-5", "fast"),
    "claude__desc-timed": ("claude", "claude-opus-4-6", "frontier"),
}
assert _tree_stronger_tier_verified(
    "claude__fast-notime",
    metas_k_notime["claude__fast-notime"],
    metas_k_notime["claude__fast-notime"]["side_effects"],
    True,
    {"claude__fast-notime": "claude__anc-timed"},
    {"claude__fast-notime": ["claude__desc-timed"]},
    sinfo_knt,
    metas_k_notime,
) is False, "fast session with missing/0 timestamps must stay fail-closed"
sc_fc = compute_routing_scorecard(metas_fail_closed)
assert sc_fc["unchecked_side_effects_count"] == 1, sc_fc["unchecked_side_effects"]
assert sc_fc["unchecked_side_effects"][0]["session_id"] == "fast-mid", sc_fc["unchecked_side_effects"]
PYEOF
then
	ok "causal stronger-tier side-effect verification rejects earlier read subagents and read-only team ancestors"
else
	no "causal stronger-tier side-effect verification rejects earlier read subagents and read-only team ancestors"
fi

# 6. Fractional redirect preservation across diff, pareto, changepoints, insights, and Codex same-turn skill-block ordering.
if python3 -B - "${LIB}" "${WORK}" <<'PYEOF'
import json
import os
import sys

sys.path.insert(0, sys.argv[1])
work = sys.argv[2]

import debrief_extract_codex as ex_codex
from debrief_changepoints import compute_changepoint_impact
from debrief_diff import build_snapshot
from debrief_insights import build_skill_recommendations, interjection_reason_stats
from debrief_pareto import compute_pareto_analysis

# (a) debrief_diff.build_snapshot preserves fractional redirect_interjections == 0.5 and rate == 0.1 for mined_loads == 5
agg_frac = {
    "meta": {"top_level_sessions": 5, "scope": {"mode": "window"}},
    "charts": {"interjection_reasons": {"redirect_goal": 1}},
    "by_harness": {"claude": {"sessions": 5, "errors": 0}},
    "skill_table": [{
        "skill": "split-skill",
        "mined_loads": 5,
        "hook_loads": 0,
        "forced_pct": None,
        "estimated_context_tax_tokens": 5000,
        "error_rate_per_session": 0.0,
        "redirect_interjections": 0.5,
        "papercut_open": 0,
        "papercut_fixed": 0,
    }],
}
snap = build_snapshot(agg_frac, snapshot_id="snap-frac")
sm = snap["skill_metrics"]["split-skill"]
assert sm["redirect_interjections"] == 0.5, sm
assert sm["redirect_rate_per_session"] == 0.1, sm

# (b) debrief_pareto.compute_pareto_analysis preserves redirect_rate_per_load == 0.1 for 0.5 / 5
pareto = compute_pareto_analysis(agg_frac["skill_table"])
obs = [r for r in pareto["observational_scatter"] if r["skill"] == "split-skill"]
assert len(obs) == 1 and obs[0]["redirect_rate_per_load"] == 0.1, obs

# (c) debrief_changepoints uses post-load split redirects (late-loaded == 0.0, co-loaded == 0.5 each)
edit_ep = 2000.0
cp_metas = []
for idx in range(5):
    # Pre-edit sessions: late-skill loaded AFTER redirect (0.0), co-a & co-b split 0.5 each
    cp_metas.append({
        "id": f"pre-{idx}", "harness": "claude",
        "first_epoch": 1000.0 + idx * 10, "last_epoch": 1005.0 + idx * 10,
        "skill_loads": ["co-a", "co-b", "late-skill"],
        "errors": {},
        "interjection_reasons": {"redirect_goal": 1},
        "interjection_reasons_by_skill": {
            "co-a": {"redirect_goal": 0.5},
            "co-b": {"redirect_goal": 0.5},
        },
    })
    # Post-edit sessions: co-a & co-b split 0.5 each, late-skill has 0.0
    cp_metas.append({
        "id": f"post-{idx}", "harness": "claude",
        "first_epoch": 2100.0 + idx * 10, "last_epoch": 2105.0 + idx * 10,
        "skill_loads": ["co-a", "co-b", "late-skill"],
        "errors": {},
        "interjection_reasons": {"redirect_goal": 1},
        "interjection_reasons_by_skill": {
            "co-a": {"redirect_goal": 0.5},
            "co-b": {"redirect_goal": 0.5},
        },
    })
cp_cfg = {
    "skills": {
        "co-a": {"edited_epoch": edit_ep, "edited_at": "2026-11-28T00:00:00Z", "edited_sha": "aaa1111", "source": "git"},
        "co-b": {"edited_epoch": edit_ep, "edited_at": "2026-11-28T00:00:00Z", "edited_sha": "bbb2222", "source": "git"},
        "late-skill": {"edited_epoch": edit_ep, "edited_at": "2026-11-28T00:00:00Z", "edited_sha": "ccc3333", "source": "git"},
    },
    "hooks": None,
}
cp_imp = compute_changepoint_impact(cp_metas, [], {}, cp_cfg)
assert cp_imp["skills"]["late-skill"]["pre"]["redirects_per_session"] == 0.0, cp_imp["skills"]["late-skill"]
assert cp_imp["skills"]["late-skill"]["post"]["redirects_per_session"] == 0.0, cp_imp["skills"]["late-skill"]
assert cp_imp["skills"]["co-a"]["pre"]["redirects_per_session"] == 0.5, cp_imp["skills"]["co-a"]
assert cp_imp["skills"]["co-b"]["post"]["redirects_per_session"] == 0.5, cp_imp["skills"]["co-b"]

# Legacy changepoint fallback (no interjection_reasons_by_skill) splits equally across loaded skills
legacy_cp_metas = [
    {
        "id": f"lpre-{idx}", "harness": "claude",
        "first_epoch": 1000.0 + idx * 10, "last_epoch": 1005.0 + idx * 10,
        "skill_loads": ["leg-a", "leg-b"], "errors": {},
        "interjection_reasons": {"redirect_goal": 1},
    }
    for idx in range(5)
] + [
    {
        "id": f"lpost-{idx}", "harness": "claude",
        "first_epoch": 2100.0 + idx * 10, "last_epoch": 2105.0 + idx * 10,
        "skill_loads": ["leg-a", "leg-b"], "errors": {},
        "interjection_reasons": {"redirect_goal": 1},
    }
    for idx in range(5)
]
leg_imp = compute_changepoint_impact(
    legacy_cp_metas, [], {},
    {"skills": {"leg-a": {"edited_epoch": edit_ep, "edited_at": "2026-11-28T00:00:00Z", "edited_sha": "ddd4444", "source": "git"}}, "hooks": None},
)
assert leg_imp["skills"]["leg-a"]["pre"]["redirects_per_session"] == 0.5, leg_imp["skills"]["leg-a"]
assert leg_imp["skills"]["leg-a"]["post"]["redirects_per_session"] == 0.5, leg_imp["skills"]["leg-a"]

# (d) debrief_insights preserves fractional redirect precision from post-edit changepoints (never rounds 4.75 -> 5 or 5.5 -> 6)
recs_below = build_skill_recommendations(
    [{"skill": "frac-below", "mined_loads": 10, "hook_loads": 0, "forced_pct": None, "estimated_context_tax_tokens": 0, "error_rate_per_session": 0.0, "redirect_interjections": 9.0}],
    [], {}, {},
    changepoints={"skills": {"frac-below": {"verdict": "unchanged", "edited_sha": "abc1234", "post": {"loads": 5, "redirects_per_session": 0.95}}}},
)
assert not any(r["target"] == "frac-below" for r in recs_below), recs_below

recs_above = build_skill_recommendations(
    [{"skill": "frac-above", "mined_loads": 20, "hook_loads": 0, "forced_pct": None, "estimated_context_tax_tokens": 0, "error_rate_per_session": 0.0, "redirect_interjections": 20.0}],
    [], {}, {},
    changepoints={"skills": {"frac-above": {"verdict": "unchanged", "edited_sha": "def5678", "post": {"loads": 11, "redirects_per_session": 0.5}}}},
)
above_matches = [r for r in recs_above if r["target"] == "frac-above"]
assert len(above_matches) == 1 and "5.5 goal-redirect interjections" in above_matches[0]["reason"], above_matches

# Tiny floats (<0.005) that round to 0.0 are filtered out of interjection_reason_stats
tiny_meta = {
    "id": "tiny-1", "harness": "claude",
    "skill_loads": ["tiny-sk"],
    "interjection_reasons": {"redirect_goal": 1},
    "interjection_reasons_by_skill": {"tiny-sk": {"redirect_goal": 0.001}},
}
_, ps_tiny, un_tiny = interjection_reason_stats([tiny_meta], [tiny_meta])
assert "tiny-sk" not in ps_tiny, ps_tiny
assert un_tiny.get("redirect_goal") == 1.0, un_tiny

# (e) Codex same-turn <skill> block ordering prevents blaming a skill loaded in the same redirect turn
p_cx_order = os.path.join(work, "rollout-2026-11-28-bbbb1111-2222-3333-4444-555555555555.jsonl")
with open(p_cx_order, "w", encoding="utf-8") as fh:
    for rec in [
        {"type": "session_meta", "timestamp": "2026-11-28T10:00:00Z", "payload": {"id": "cx-order", "cwd": "/repo/app"}},
        {"type": "response_item", "timestamp": "2026-11-28T10:00:01Z", "payload": {"type": "message", "role": "user", "content": "Start work"}},
        {"type": "response_item", "timestamp": "2026-11-28T10:00:05Z", "payload": {"type": "message", "role": "user", "content": "stop, wrong file — revert that <skill><name>late-codex</name></skill>"}},
    ]:
        fh.write(json.dumps(rec) + "\n")
m_cx_order, _ = ex_codex.extract_session(p_cx_order, 1000.0)
assert "late-codex" in m_cx_order["skill_loads"], m_cx_order["skill_loads"]
assert m_cx_order["interjection_reasons"].get("redirect_goal") == 1, m_cx_order["interjection_reasons"]
assert m_cx_order["interjection_reasons_by_skill"] == {}, m_cx_order["interjection_reasons_by_skill"]
PYEOF
then
	ok "fractional redirects preserved across diff, pareto, changepoints, insights, and Codex same-turn skill-block ordering"
else
	no "fractional redirects preserved across diff, pareto, changepoints, insights, and Codex same-turn skill-block ordering"
fi

echo "PASS test-debrief-classifiers-routing: ${PASS} checks green, ${FAIL} failed"
[ "${FAIL}" -eq 0 ]
