#!/usr/bin/env bash
# scripts/tests/test-debrief-hook-health-harnesses.sh — Cross-harness hook-health
# extraction (AGY, Codex, OpenCode v1/v2, Pi), parallel-turn retry-loop dedupe,
# alias extraction safety, untruncated coaching cards, and diff KPI separation.
set -euo pipefail

KIT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
LIB="${KIT_DIR}/scripts/lib"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

pass=0
fail=0
ok() {
	pass=$((pass + 1))
	echo "ok - $1"
}
no() {
	fail=$((fail + 1))
	echo "FAIL - $1"
}

# --- 1. AGY extractor: guard blocks, parallel dedupe, hook failures/timeouts, normal errors ---
mkdir -p "${TMP}/agy/conv-1/.system_generated/logs"
python3 -B - "${TMP}/agy/conv-1/.system_generated/logs/transcript.jsonl" <<'PY'
import json, sys
out = []
sec = [0]
def ts():
    sec[0] += 10
    return f"2026-11-26T10:{sec[0] // 60:02d}:{sec[0] % 60:02d}Z"
def plan(calls):
    out.append({"type": "PLANNER_RESPONSE", "created_at": ts(), "tool_calls": [{"name": n, "args": {}} for n in calls]})
def gen(status="DONE", error=None):
    rec = {"type": "GENERIC", "created_at": ts(), "status": status}
    if error is not None:
        rec["error"] = error
    out.append(rec)

out.append({"type": "USER_INPUT", "created_at": ts(), "text": "Edit the files"})
# Three parallel blocked calls in ONE turn -> 3 blocks, 0 retry loops.
BLOCK = "tool call denied by pre-tool hook: BLOCKED (auto-hook): /r/go/a.go\nThat surface is governed by project skill(s) not loaded"
plan(["edit_file", "edit_file", "edit_file"])
for _ in range(3):
    gen("ERROR", BLOCK)
# A tool succeeds, resetting any streak.
plan(["read_file"]); gen("DONE")
# Three consecutive turns blocked by the same guard -> 1 retry loop.
for _ in range(3):
    plan(["edit_file"]); gen("ERROR", BLOCK)
plan(["read_file"]); gen("DONE")
# Broken hook + timed-out hook + genuine command error (including late hook text after 400 chars).
plan(["run_command"]); gen("ERROR", "pre-tool hook failed: /r/.gemini/hooks/guard-live-gate.sh: No such file or directory")
plan(["run_command"]); gen("ERROR", "pre-tool hook timed out after 5000ms running /r/.gemini/hooks/slow-guard.sh")
plan(["run_command"]); gen("ERROR", "exit status 1: " + ("x" * 380) + " pre-tool hook failed: fake-in-log.sh")
open(sys.argv[1], "w").write("\n".join(json.dumps(r) for r in out) + "\n")
PY
python3 -B - "${LIB}" "${TMP}/agy/conv-1/.system_generated/logs/transcript.jsonl" <<'PY' && ok "agy extracts guard blocks, parallel dedupe, hook failures, and timeouts" || no "agy extracts guard blocks, parallel dedupe, hook failures, and timeouts"
import sys
sys.path.insert(0, sys.argv[1])
import debrief_extract_agy as A

meta, digest = A.extract_session(sys.argv[2], 1.0)
hh = meta["hook_health"]
assert hh["blocked"] == {"PreToolUse:edit_file hook": 6}, hh
assert hh["retry_loops"] == {"PreToolUse:edit_file hook": 1}, hh
assert hh["failed"] == {"guard-live-gate.sh": 1}, hh
assert hh["reasons"] == {"guard-live-gate.sh": {"missing_script": 1}}, hh
assert hh["timed_out"] == {"slow-guard.sh": 1}, hh
assert meta["errors"] == {"run_command": 1}, meta["errors"]
ec = meta["error_categories"]
assert "Hook Blocked" not in ec and ec.get("Hook Failed") == 1 and ec.get("Hook Timeout") == 1, ec
assert meta["hook_blocks"] == {"PreToolUse:edit_file hook": 6}, meta["hook_blocks"]
assert digest["hook_health"] == {"failed": 1, "timed_out": 1, "blocked": 6, "retry_loops": 1}, digest["hook_health"]
assert hh["times"]["guard-live-gate.sh"]["failed"][0] > meta["first_epoch"], hh["times"]
PY

# --- 2. Codex extractor: guard blocks, parallel call-batch dedupe, failures, timeouts ---
mkdir -p "${TMP}/codex"
python3 -B - "${TMP}/codex/rollout-2026-11-26-00000000-0000-4000-8000-000000000001.jsonl" <<'PY'
import json, sys
out = []
sec = [0]
def ts():
    sec[0] += 10
    return f"2026-11-26T11:{sec[0] // 60:02d}:{sec[0] % 60:02d}Z"
def rec(rtype, payload):
    out.append({"timestamp": ts(), "type": rtype, "payload": payload})

rec("session_meta", {"id": "codex-1", "cwd": "/r"})
rec("response_item", {"type": "message", "role": "user", "content": [{"type": "input_text", "text": "Run tests"}]})
# Parallel batch of 3 blocked calls -> 3 blocks, 0 retry loops.
for i in range(3):
    rec("response_item", {"type": "function_call", "call_id": f"p{i}", "name": "shell", "arguments": "{}"})
for i in range(3):
    rec("response_item", {"type": "function_call_output", "call_id": f"p{i}", "output": "blocked by pre-tool hook: /r/.codex/hooks/branch-guard.sh: cannot push main"})
rec("response_item", {"type": "function_call", "call_id": "ok1", "name": "shell", "arguments": "{}"})
rec("response_item", {"type": "function_call_output", "call_id": "ok1", "output": "ok"})
# 3 separate turns blocked -> 1 retry loop.
for i in range(3):
    rec("response_item", {"type": "function_call", "call_id": f"r{i}", "name": "shell", "arguments": "{}"})
    rec("response_item", {"type": "function_call_output", "call_id": f"r{i}", "output": "blocked by pre-tool hook: /r/.codex/hooks/branch-guard.sh: cannot push main"})
rec("response_item", {"type": "function_call", "call_id": "ok2", "name": "shell", "arguments": "{}"})
rec("response_item", {"type": "function_call_output", "call_id": "ok2", "output": "ok"})
# Broken hook, timed-out hook, and real command failure.
rec("response_item", {"type": "function_call", "call_id": "f1", "name": "shell", "arguments": "{}"})
rec("response_item", {"type": "function_call_output", "call_id": "f1", "output": "pre-tool hook failed: /r/.codex/hooks/broken.sh: command not found"})
rec("response_item", {"type": "function_call", "call_id": "t1", "name": "shell", "arguments": "{}"})
rec("response_item", {"type": "function_call_output", "call_id": "t1", "output": "pre-tool hook timed out after 3000ms: /r/.codex/hooks/slow.sh"})
rec("response_item", {"type": "function_call", "call_id": "e1", "name": "shell", "arguments": "{}"})
rec("response_item", {"type": "function_call_output", "call_id": "e1", "output": "exit status 1: test failed"})
open(sys.argv[1], "w").write("\n".join(json.dumps(r) for r in out) + "\n")
PY
python3 -B - "${LIB}" "${TMP}/codex/rollout-2026-11-26-00000000-0000-4000-8000-000000000001.jsonl" <<'PY' && ok "codex extracts guard blocks, batch dedupe, hook failures, and timeouts" || no "codex extracts guard blocks, batch dedupe, hook failures, and timeouts"
import sys
sys.path.insert(0, sys.argv[1])
import debrief_extract_codex as X

meta, digest = X.extract_session(sys.argv[2], 1.0)
hh = meta["hook_health"]
assert hh["blocked"] == {"branch-guard.sh": 6}, hh
assert hh["retry_loops"] == {"branch-guard.sh": 1}, hh
assert hh["failed"] == {"broken.sh": 1}, hh
assert hh["reasons"] == {"broken.sh": {"missing_script": 1}}, hh
assert hh["timed_out"] == {"slow.sh": 1}, hh
assert meta["errors"] == {"shell": 1}, meta["errors"]
ec = meta["error_categories"]
assert "Hook Blocked" not in ec and ec.get("Hook Failed") == 1 and ec.get("Hook Timeout") == 1, ec
assert digest["hook_health"] == {"failed": 1, "timed_out": 1, "blocked": 6, "retry_loops": 1}, digest["hook_health"]
PY

# --- 3. OpenCode v2 + v1 extractors: guard blocks, per-turn dedupe, failures, timeouts ---
python3 -B - "${TMP}/opencode.db" <<'PY'
import json, sqlite3, sys
con = sqlite3.connect(sys.argv[1])
con.executescript("""
CREATE TABLE session_v2 (id TEXT PRIMARY KEY, parent_id TEXT, directory TEXT, model TEXT,
    time_created INTEGER, time_updated INTEGER, tokens_input INTEGER, tokens_output INTEGER,
    tokens_cache_read INTEGER, tokens_cache_write INTEGER);
CREATE TABLE session_message (session_id TEXT, seq INTEGER, type TEXT, time_created INTEGER, data TEXT);
CREATE TABLE session (id TEXT PRIMARY KEY, parent_id TEXT, directory TEXT, model TEXT,
    time_created INTEGER, time_updated INTEGER, tokens_input INTEGER, tokens_output INTEGER,
    tokens_cache_read INTEGER, tokens_cache_write INTEGER);
CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, data TEXT);
CREATE TABLE part (id TEXT PRIMARY KEY, session_id TEXT, message_id TEXT, time_created INTEGER, data TEXT);
""")
t0 = 1795651200000
BLOCK = "blocked by pre-tool hook: /r/.opencode/hooks/skill-nudge.sh: load skill first"
# v2 session
con.execute("INSERT INTO session_v2 VALUES ('oc-v2', NULL, '/r', 'claude-sonnet', ?, ?, 0, 0, 0, 0)", (t0, t0 + 90000))
con.execute("INSERT INTO session_message VALUES ('oc-v2', 1, 'user', ?, ?)", (t0, json.dumps({"text": "Fix bug"})))
# 3 parallel blocked calls in one assistant message -> 3 blocks, 0 retry loops.
con.execute("INSERT INTO session_message VALUES ('oc-v2', 2, 'assistant', ?, ?)", (t0 + 10000, json.dumps({
    "content": [{"type": "tool", "name": "edit", "state": {"status": "error", "error": BLOCK}} for _ in range(3)]
})))
con.execute("INSERT INTO session_message VALUES ('oc-v2', 3, 'assistant', ?, ?)", (t0 + 20000, json.dumps({
    "content": [{"type": "tool", "name": "read", "state": {"status": "completed", "output": "ok"}}]
})))
# 3 separate turns blocked -> 1 retry loop.
for i in range(3):
    con.execute("INSERT INTO session_message VALUES ('oc-v2', ?, 'assistant', ?, ?)", (4 + i, t0 + (30 + i * 10) * 1000, json.dumps({
        "content": [{"type": "tool", "name": "edit", "state": {"status": "error", "error": BLOCK}}]
    })))
con.execute("INSERT INTO session_message VALUES ('oc-v2', 7, 'assistant', ?, ?)", (t0 + 70000, json.dumps({
    "content": [
        {"type": "tool", "name": "bash", "state": {"status": "error", "error": "pre-tool hook failed: /r/.opencode/hooks/check.sh: crashed"}},
        {"type": "tool", "name": "bash", "state": {"status": "error", "error": "pre-tool hook timed out running /r/.opencode/hooks/slow.sh"}},
        {"type": "tool", "name": "bash", "state": {"status": "error", "error": "exit status 1: fail"}},
    ]
})))
# v1 session: 3 parallel parts in one message_id -> 0 retry loops, plus 1 hook failure.
con.execute("INSERT INTO session VALUES ('oc-v1', NULL, '/r', 'claude-sonnet', ?, ?, 0, 0, 0, 0)", (t0, t0 + 40000))
con.execute("INSERT INTO message VALUES ('m1', 'oc-v1', ?, ?)", (t0, json.dumps({"role": "user"})))
con.execute("INSERT INTO message VALUES ('m2', 'oc-v1', ?, ?)", (t0 + 10000, json.dumps({"role": "assistant"})))
con.execute("INSERT INTO part VALUES ('p0', 'oc-v1', 'm1', ?, ?)", (t0, json.dumps({"type": "text", "text": "Do work"})))
for i in range(3):
    con.execute("INSERT INTO part VALUES (?, 'oc-v1', 'm2', ?, ?)", (f"pb{i}", t0 + 11000 + i, json.dumps({
        "type": "tool", "tool": "edit", "state": {"status": "error", "error": BLOCK}
    })))
con.execute("INSERT INTO part VALUES ('pf1', 'oc-v1', 'm2', ?, ?)", (t0 + 15000, json.dumps({
    "type": "tool", "tool": "bash", "state": {"status": "error", "error": "pre-tool hook failed: /r/.opencode/hooks/v1-bad.sh: no such file"}
})))
con.commit()
con.close()
PY
python3 -B - "${LIB}" "${TMP}/opencode.db" <<'PY' && ok "opencode v1 and v2 extract guard blocks, parallel dedupe, failures, and timeouts" || no "opencode v1 and v2 extract guard blocks, parallel dedupe, failures, and timeouts"
import sys
sys.path.insert(0, sys.argv[1])
import debrief_extract_opencode as O

m2, d2 = O.extract_session(f"{sys.argv[2]}#v2:oc-v2", 1.0)
hh2 = m2["hook_health"]
assert hh2["blocked"] == {"skill-nudge.sh": 6}, hh2
assert hh2["retry_loops"] == {"skill-nudge.sh": 1}, hh2
assert hh2["failed"] == {"check.sh": 1}, hh2
assert hh2["timed_out"] == {"slow.sh": 1}, hh2
assert m2["errors"] == {"bash": 1}, m2["errors"]
assert "Hook Blocked" not in m2["error_categories"], m2["error_categories"]
assert d2["hook_health"] == {"failed": 1, "timed_out": 1, "blocked": 6, "retry_loops": 1}, d2["hook_health"]

m1, d1 = O.extract_session(f"{sys.argv[2]}#v1:oc-v1", 1.0)
hh1 = m1["hook_health"]
assert hh1["blocked"] == {"skill-nudge.sh": 3} and hh1["retry_loops"] == {}, hh1
assert hh1["failed"] == {"v1-bad.sh": 1}, hh1
assert d1["hook_health"] == {"failed": 1, "timed_out": 0, "blocked": 3, "retry_loops": 0}, d1["hook_health"]
PY

# --- 4. Pi extractor: guard blocks, parallel dedupe, hook failures, timeouts ---
mkdir -p "${TMP}/pi/proj"
python3 -B - "${TMP}/pi/proj/pi-1.jsonl" <<'PY'
import json, sys
out = []
sec = [0]
def ts():
    sec[0] += 10
    return f"2026-11-26T12:{sec[0] // 60:02d}:{sec[0] % 60:02d}Z"
def msg(role, content, **extra):
    m = {"role": role, "content": content}
    m.update(extra)
    out.append({"type": "message", "timestamp": ts(), "message": m})

out.append({"type": "session", "id": "pi-1", "cwd": "/r", "timestamp": ts()})
msg("user", [{"type": "text", "text": "Fix it"}])
BLOCK = "tool call denied by pre-tool hook: BLOCKED (auto-hook): /r/a.go"
# 3 parallel blocked results in one assistant turn -> 3 blocks, 0 loops.
msg("assistant", [{"type": "toolCall", "name": "edit", "arguments": {}} for _ in range(3)])
for _ in range(3):
    msg("toolResult", [{"type": "text", "text": BLOCK}], toolName="edit", isError=True)
msg("assistant", [{"type": "toolCall", "name": "read", "arguments": {}}])
msg("toolResult", [{"type": "text", "text": "ok"}], toolName="read", isError=False)
# 3 separate turns -> 1 retry loop.
for _ in range(3):
    msg("assistant", [{"type": "toolCall", "name": "edit", "arguments": {}}])
    msg("toolResult", [{"type": "text", "text": BLOCK}], toolName="edit", isError=True)
msg("assistant", [{"type": "toolCall", "name": "bash", "arguments": {}}])
msg("toolResult", [{"type": "text", "text": "pre-tool hook failed: /r/.pi/hooks/bad.sh: no such file"}], toolName="bash", isError=True)
msg("toolResult", [{"type": "text", "text": "pre-tool hook timed out: /r/.pi/hooks/slow.sh"}], toolName="bash", isError=True)
msg("toolResult", [{"type": "text", "text": "exit status 1: boom"}], toolName="bash", isError=True)
open(sys.argv[1], "w").write("\n".join(json.dumps(r) for r in out) + "\n")
PY
python3 -B - "${LIB}" "${TMP}/pi/proj/pi-1.jsonl" <<'PY' && ok "pi extracts guard blocks, parallel dedupe, hook failures, and timeouts" || no "pi extracts guard blocks, parallel dedupe, hook failures, and timeouts"
import sys
sys.path.insert(0, sys.argv[1])
import debrief_extract_pi as P

meta, digest = P.extract_session(sys.argv[2], 1.0)
hh = meta["hook_health"]
assert hh["blocked"] == {"PreToolUse:edit hook": 6}, hh
assert hh["retry_loops"] == {"PreToolUse:edit hook": 1}, hh
assert hh["failed"] == {"bad.sh": 1}, hh
assert hh["timed_out"] == {"slow.sh": 1}, hh
assert meta["errors"] == {"bash": 1}, meta["errors"]
assert "Hook Blocked" not in meta["error_categories"], meta["error_categories"]
assert digest["hook_health"] == {"failed": 1, "timed_out": 1, "blocked": 6, "retry_loops": 1}, digest["hook_health"]
PY

# --- 5. Claude & Muse parallel-turn dedupe, alias safety, untruncated coaching, diff KPIs ---
mkdir -p "${TMP}/par"
python3 -B - "${TMP}/par/claude.jsonl" "${TMP}/par/muse.jsonl" <<'PY'
import json, sys
# Claude: 3 pre-turn-1 blocking attachments (turn 0) + 3 streaming assistant records sharing
# message.id with dual-represented attachment + tool_result blocks -> no false loops, no double-count.
NUDGE = "PreToolUse:Edit hook error: [/r/.claude/hooks/skill-nudge.sh]: BLOCKED (auto-hook): /r/go/a.go"
c_out = [
    {"type": "user", "sessionId": "cp1", "timestamp": "2026-11-26T10:00:00Z", "message": {"role": "user", "content": [{"type": "text", "text": "Edit 3 files"}]}},
    *[
        {"type": "attachment", "sessionId": "cp1", "timestamp": f"2026-11-26T10:00:0{i+1}Z",
         "attachment": {"type": "hook_blocking_error", "hookName": "UserPromptSubmit", "hookEvent": "UserPromptSubmit"}}
        for i in range(3)
    ],
    *[
        {"type": "assistant", "sessionId": "cp1", "timestamp": f"2026-11-26T10:00:1{i}Z",
         "message": {"id": "msg_par", "role": "assistant", "content": [{"type": "tool_use", "id": f"e{i}", "name": "Edit", "input": {}}]}}
        for i in range(3)
    ],
    *[
        {"type": "attachment", "sessionId": "cp1", "timestamp": f"2026-11-26T10:00:2{i}Z",
         "attachment": {"type": "hook_blocking_error", "hookName": "PreToolUse:Edit", "hookEvent": "PreToolUse",
                        "command": "/r/.claude/hooks/skill-nudge.sh", "toolUseID": f"e{i}"}}
        for i in range(3)
    ],
    {"type": "user", "sessionId": "cp1", "timestamp": "2026-11-26T10:00:30Z", "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": f"e{i}", "is_error": True, "content": NUDGE} for i in range(3)]}},
]
open(sys.argv[1], "w").write("\n".join(json.dumps(r) for r in c_out) + "\n")

# Muse: 3 parallel blocks inside ONE assistant_tool_calls_committed batch -> 0 loops;
# plus alias extraction on crashed stderr without grabbing target.py.
t = [1795651200000000]
m_out = []
def mrec(pt, pl):
    t[0] += 1000000
    m_out.append({"record_type": "event", "payload_type": pt, "recorded_at": t[0], "stream": {"id": "mp1", "kind": "x"}, "payload": pl})
mrec("runtime.user_intent.accepted", {})
mrec("runtime.session", {"event": {"kind": "assistant_tool_calls_committed", "tool_calls": []}})
for _ in range(3):
    mrec("runtime.session", {"event": {"kind": "hook_run_terminal", "event": "PreToolUse",
        "hook_key": "/r/.muse/hooks.json:pre_tool_use:def-aaaaaaaa11111111", "status": "blocked", "exit_code": 2,
        "stderr": "BLOCKED: cannot edit target.py"}})
mrec("runtime.session", {"event": {"kind": "hook_run_terminal", "event": "PreToolUse",
    "hook_key": "/r/.muse/hooks.json:pre_tool_use:def-bbbbbbbb22222222", "status": "failed", "exit_code": 1,
    "stderr": "/r/.muse/hooks/my-guard.sh: line 5: cannot open target.py: No such file or directory"}})
open(sys.argv[2], "w").write("\n".join(json.dumps(r) for r in m_out) + "\n")
PY
python3 -B - "${LIB}" "${TMP}/par/claude.jsonl" "${TMP}/par/muse.jsonl" <<'PY' && ok "parallel dedupe, safe alias extraction, untruncated coaching cards, and diff KPIs hold" || no "parallel dedupe, safe alias extraction, untruncated coaching cards, and diff KPIs hold"
import sys
sys.path.insert(0, sys.argv[1])
import debrief_extract_claude as C
import debrief_extract_muse as M
from debrief_diff import _extract_kpis, diff_snapshots
from debrief_hook_health import MAX_HOOK_ROWS, aggregate_hook_health
from debrief_hook_report import hook_coaching_cards
from debrief_radar import render_diff_accountability_card

cm, _ = C.extract_session(sys.argv[2], 1.0)
assert cm["hook_health"]["blocked"] == {"UserPromptSubmit hook": 3, "skill-nudge.sh": 3}, cm["hook_health"]
assert cm["hook_health"]["retry_loops"] == {}, cm["hook_health"]
assert cm["errors"] == {}, cm["errors"]

mm, _ = M.extract_session(sys.argv[3], 1.0)
mhh = mm["hook_health"]
assert mhh["blocked"] == {"pre_tool_use:def-aaaaaaaa": 3}, mhh
assert mhh["retry_loops"] == {}, mhh
# Target filename target.py must NOT become an alias; crashed hook script my-guard.sh MUST.
assert "pre_tool_use:def-aaaaaaaa" not in mhh["aliases"], mhh["aliases"]
assert mhh["aliases"].get("pre_tool_use:def-bbbbbbbb") == "my-guard.sh", mhh["aliases"]

# Untruncated coaching cards when hooks exceed MAX_HOOK_ROWS (15).
D26 = 1795651200.0
failed = {f"broken-{i:02d}.sh": 10 for i in range(16)}
hh_big = aggregate_hook_health([{"first_epoch": D26, "last_epoch": D26, "hook_health": {
    "failed": failed, "timed_out": {"slow-tail.sh": 5},
}}])
assert len(hh_big["hooks"]) == MAX_HOOK_ROWS and hh_big["hooks_total"] == 17, (len(hh_big["hooks"]), hh_big["hooks_total"])
cards = hook_coaching_cards({"hook_health": hh_big})
fix_card = [c for c in cards if c["title"] == "Repair hooks that are failing to run"]
slow_card = [c for c in cards if c["title"] == "Speed up hooks that time out"]
assert len(fix_card) == 1 and "160 hook runs failed" in fix_card[0]["evidence"] and "(+13 more)" in fix_card[0]["evidence"], fix_card
assert len(slow_card) == 1 and "slow-tail.sh" in slow_card[0]["evidence"], slow_card

# debrief_diff KPIs keep hook_failed separate from hook_timed_out, diff it, and render its pill.
kpis = _extract_kpis({"meta": {}, "charts": {}, "hook_health": {"totals": {"failed": 7, "timed_out": 3, "retry_loops": 2}}})
assert kpis["hook_failed"] == 7 and kpis["hook_timed_out"] == 3 and kpis["hook_retry_loops"] == 2, kpis
prev_s = {"snapshot_id": "s1", "recorded_at": "2026-11-20", "kpis": {"hook_failed": 9, "hook_timed_out": 5, "hook_retry_loops": 2}}
curr_s = {"snapshot_id": "s2", "recorded_at": "2026-11-26", "kpis": {"hook_failed": 7, "hook_timed_out": 2, "hook_retry_loops": 1}}
diff = diff_snapshots(prev_s, curr_s)
kd_to = diff["kpi_deltas"]["hook_timed_out"]
assert kd_to["prev"] == 5 and kd_to["curr"] == 2 and kd_to["delta"] == -3.0 and kd_to["improved"] is True, kd_to
card_html = render_diff_accountability_card({"diff_from_prev": diff})
assert "Hook Timeouts" in card_html and "Hook Failures" in card_html, card_html
PY

echo ""
echo "hook-health-harnesses: ${pass} passed, ${fail} failed"
[ "${fail}" -eq 0 ]
