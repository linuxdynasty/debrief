#!/usr/bin/env bash
# scripts/tests/test-debrief-hook-causes-harnesses.sh — Verify the Antigravity,
# Codex, OpenCode, and Pi extractors record confirmed skill loads and
# compactions, so a guard's skill demand is classified as "had not loaded" or
# "loaded earlier and lost" on every harness instead of "load state unknown".
# A load attempt that errors is never a load.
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

# Shared expectation: golang-engineering loads successfully, api-review fails to
# load, the harness compacts, then a guard demands each skill once.
CHECK='
def check(meta, hook, compactions=1):
    hh = meta["hook_health"]
    c = hh["causes"][hook]
    assert c["kind"] == {"context_lost": 1, "never_loaded": 1}, c
    assert c["demands"] == {"golang-engineering": 1, "api-review": 1}, c
    assert c["demand_state"] == {"reload": 1, "never_loaded": 1}, c
    assert "unknown" not in c["demand_state"] and "skill_demanded" not in c["kind"], c
    assert hh["compactions"] == compactions, hh["compactions"]
    if compactions:
        assert c["phase"] == {"post_compaction": 2}, c
    assert "<skills>" in list(c["reason"])[0] and "/r/" not in list(c["reason"])[0], c
'

# --- 1. Antigravity: skill file reads confirmed by their result; CHECKPOINT is a compaction ---
mkdir -p "${TMP}/agy/conv-1/.system_generated/logs"
python3 -B - "${TMP}/agy/conv-1/.system_generated/logs/transcript.jsonl" <<'PY'
import json, sys
out = []
sec = [0]
def ts():
    sec[0] += 10
    return f"2026-11-26T10:{sec[0] // 60:02d}:{sec[0] % 60:02d}Z"
def plan(calls):
    out.append({"type": "PLANNER_RESPONSE", "created_at": ts(), "tool_calls": [{"name": n, "args": a} for n, a in calls]})
def gen(status="DONE", error=None):
    rec = {"type": "GENERIC", "created_at": ts(), "status": status}
    if error is not None:
        rec["error"] = error
    out.append(rec)
def block(skill):
    return ("tool call denied by pre-tool hook: BLOCKED (auto-hook): /r/go/a.go\n"
            "That surface is governed by project skill(s) not loaded in this context: " + skill)
out.append({"type": "USER_INPUT", "created_at": ts(), "text": "Edit the files"})
# Two parallel skill reads: the first succeeds, the second fails.
plan([("view_file", {"AbsolutePath": "/r/.gemini/config/skills/golang-engineering/SKILL.md"}),
      ("view_file", {"AbsolutePath": "/r/.gemini/config/skills/api-review/SKILL.md"})])
gen("DONE"); gen("ERROR", "no such file or directory")
# Only the harness's resume template is a compaction; a checkpoint that merely mentions the word is not.
out.append({"type": "CHECKPOINT", "created_at": ts(), "status": "DONE", "content": "# Progress note\n\nNo compaction has happened yet."})
out.append({"type": "CHECKPOINT", "created_at": ts(), "status": "DONE", "content": "# Resuming from a compaction\n\nYou are continuing work"})
plan([("edit_file", {})]); gen("ERROR", block("golang-engineering"))
plan([("edit_file", {})]); gen("ERROR", block("api-review"))
open(sys.argv[1], "w").write("\n".join(json.dumps(r) for r in out) + "\n")
PY
python3 -B - "${LIB}" "${TMP}/agy/conv-1/.system_generated/logs/transcript.jsonl" "${CHECK}" <<'PY' && ok "antigravity confirms skill loads by result and reads CHECKPOINT as a compaction" || no "antigravity confirms skill loads by result and reads CHECKPOINT as a compaction"
import sys
sys.path.insert(0, sys.argv[1])
exec(sys.argv[3])
import debrief_extract_agy as A
meta, _ = A.extract_session(sys.argv[2], 1.0)
check(meta, "PreToolUse:edit_file hook")
PY

# --- 2. Codex: skill tool confirmed by its output; "compacted" record is a compaction ---
mkdir -p "${TMP}/codex"
python3 -B - "${TMP}/codex/rollout-2026-11-26-00000000-0000-4000-8000-000000000002.jsonl" <<'PY'
import json, sys
out = []
sec = [0]
def ts():
    sec[0] += 10
    return f"2026-11-26T11:{sec[0] // 60:02d}:{sec[0] % 60:02d}Z"
def rec(rtype, payload):
    out.append({"timestamp": ts(), "type": rtype, "payload": payload})
def call(cid, name, args, output):
    rec("response_item", {"type": "function_call", "call_id": cid, "name": name, "arguments": json.dumps(args)})
    rec("response_item", {"type": "function_call_output", "call_id": cid, "output": output})
def block(skill):
    return ("blocked by pre-tool hook: /r/.codex/hooks/skill-nudge.sh: BLOCKED: /r/go/a.go is governed by "
            "skill(s) not loaded in this context: " + skill)
rec("session_meta", {"id": "codex-2", "cwd": "/r"})
rec("response_item", {"type": "message", "role": "user", "content": [{"type": "input_text", "text": "Run tests"}]})
call("s1", "read_skill", {"name": "golang-engineering"}, "skill body")
call("s2", "read_skill", {"name": "api-review"}, json.dumps({"error": "skill not found"}))
# A skill file read through the shell also counts once its output is not an error.
rec("compacted", {"message": "", "replacement_history": []})
call("b1", "apply_patch", {}, block("golang-engineering"))
call("b2", "apply_patch", {}, block("api-review"))
open(sys.argv[1], "w").write("\n".join(json.dumps(r) for r in out) + "\n")
PY
python3 -B - "${LIB}" "${TMP}/codex/rollout-2026-11-26-00000000-0000-4000-8000-000000000002.jsonl" "${CHECK}" <<'PY' && ok "codex confirms skill loads by output and reads compacted records" || no "codex confirms skill loads by output and reads compacted records"
import sys
sys.path.insert(0, sys.argv[1])
exec(sys.argv[3])
import debrief_extract_codex as X
meta, _ = X.extract_session(sys.argv[2], 1.0)
check(meta, "skill-nudge.sh")
PY

# --- 3. OpenCode v2 and v1: skill tool status, compaction message / part ---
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
def block(skill):
    return ("blocked by pre-tool hook: /r/.opencode/hooks/skill-nudge.sh: BLOCKED: /r/go/a.go is governed by "
            "skill(s) not loaded in this context: " + skill)
def skill(name, okay):
    state = {"status": "completed", "input": {"name": name}, "output": "body"} if okay else {"status": "error", "input": {"name": name}, "error": "skill not found"}
    return state
# v2
con.execute("INSERT INTO session_v2 VALUES ('oc-v2', NULL, '/r', 'claude-sonnet', ?, ?, 0, 0, 0, 0)", (t0, t0 + 90000))
rows = [
    ("user", {"text": "Fix bug"}),
    ("assistant", {"content": [{"type": "tool", "name": "skill", "state": skill("golang-engineering", True)},
                               {"type": "tool", "name": "skill", "state": skill("api-review", False)}]}),
    ("compaction", {"status": "completed", "reason": "auto", "summary": "## Goal"}),
    ("assistant", {"content": [{"type": "tool", "name": "edit", "state": {"status": "error", "error": block("golang-engineering")}}]}),
    ("assistant", {"content": [{"type": "tool", "name": "edit", "state": {"status": "error", "error": block("api-review")}}]}),
]
for i, (mtype, data) in enumerate(rows):
    con.execute("INSERT INTO session_message VALUES ('oc-v2', ?, ?, ?, ?)", (i + 1, mtype, t0 + i * 10000, json.dumps(data)))
# v1
con.execute("INSERT INTO session VALUES ('oc-v1', NULL, '/r', 'claude-sonnet', ?, ?, 0, 0, 0, 0)", (t0, t0 + 60000))
con.execute("INSERT INTO message VALUES ('m1', 'oc-v1', ?, ?)", (t0, json.dumps({"role": "user"})))
con.execute("INSERT INTO part VALUES ('p0', 'oc-v1', 'm1', ?, ?)", (t0, json.dumps({"type": "text", "text": "Do work"})))
parts = [
    ("m2", {"type": "tool", "tool": "skill", "state": skill("golang-engineering", True)}),
    ("m2", {"type": "tool", "tool": "skill", "state": skill("api-review", False)}),
    ("m3", {"type": "compaction"}),
    ("m4", {"type": "tool", "tool": "edit", "state": {"status": "error", "error": block("golang-engineering")}}),
    ("m5", {"type": "tool", "tool": "edit", "state": {"status": "error", "error": block("api-review")}}),
]
for mid in ("m2", "m3", "m4", "m5"):
    con.execute("INSERT INTO message VALUES (?, 'oc-v1', ?, ?)", (mid, t0 + 10000, json.dumps({"role": "assistant"})))
for i, (mid, data) in enumerate(parts):
    con.execute("INSERT INTO part VALUES (?, 'oc-v1', ?, ?, ?)", (f"p{i + 1}", mid, t0 + 11000 + i * 1000, json.dumps(data)))
con.commit()
con.close()
PY
python3 -B - "${LIB}" "${TMP}/opencode.db" "${CHECK}" <<'PY' && ok "opencode v1 and v2 confirm skill loads by status and read compaction records" || no "opencode v1 and v2 confirm skill loads by status and read compaction records"
import sys
sys.path.insert(0, sys.argv[1])
exec(sys.argv[3])
import debrief_extract_opencode as O
for sid in ("oc-v2", "oc-v1"):
    meta, _ = O.extract_session(f"{sys.argv[2]}#{sid[3:]}:{sid}", 1.0)
    check(meta, "skill-nudge.sh")
PY

# --- 4. Pi: skill file reads confirmed by toolCallId; slash-command loads count directly ---
mkdir -p "${TMP}/pi/proj"
python3 -B - "${TMP}/pi/proj/pi-2.jsonl" <<'PY'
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
def block(skill):
    return ("tool call denied by pre-tool hook: BLOCKED (auto-hook): /r/a.go\n"
            "That surface is governed by project skill(s) not loaded in this context: " + skill)
out.append({"type": "session", "id": "pi-2", "cwd": "/r", "timestamp": ts()})
msg("user", [{"type": "text", "text": "Fix it"}])
msg("assistant", [
    {"type": "toolCall", "id": "c1", "name": "read", "arguments": {"path": "/r/.pi/agent/skills/golang-engineering/SKILL.md"}},
    {"type": "toolCall", "id": "c2", "name": "read", "arguments": {"path": "/r/.pi/agent/skills/api-review/SKILL.md"}},
])
msg("toolResult", [{"type": "text", "text": "body"}], toolCallId="c1", toolName="read", isError=False)
msg("toolResult", [{"type": "text", "text": "ENOENT: no such file"}], toolCallId="c2", toolName="read", isError=True)
msg("assistant", [{"type": "toolCall", "id": "c3", "name": "edit", "arguments": {}}])
msg("toolResult", [{"type": "text", "text": block("golang-engineering")}], toolCallId="c3", toolName="edit", isError=True)
msg("assistant", [{"type": "toolCall", "id": "c4", "name": "edit", "arguments": {}}])
msg("toolResult", [{"type": "text", "text": block("api-review")}], toolCallId="c4", toolName="edit", isError=True)
# Typing a skill command is not a confirmed load: nothing in the transcript shows it succeeded.
msg("user", [{"type": "text", "text": "/skill:postgres-rigor then continue"}])
msg("assistant", [{"type": "toolCall", "id": "c5", "name": "edit", "arguments": {}}])
msg("toolResult", [{"type": "text", "text": block("postgres-rigor")}], toolCallId="c5", toolName="edit", isError=True)
open(sys.argv[1], "w").write("\n".join(json.dumps(r) for r in out) + "\n")
PY
python3 -B - "${LIB}" "${TMP}/pi/proj/pi-2.jsonl" "${CHECK}" <<'PY' && ok "pi confirms skill loads by toolCallId; compaction is not read from Pi sessions" || no "pi confirms skill loads by toolCallId; compaction is not read from Pi sessions"
import sys
sys.path.insert(0, sys.argv[1])
exec(sys.argv[3])
import debrief_extract_pi as P
meta, _ = P.extract_session(sys.argv[2], 1.0)
c = meta["hook_health"]["causes"]["PreToolUse:edit hook"]
assert c["kind"] == {"context_lost": 1, "never_loaded": 2}, c
assert c["demands"] == {"golang-engineering": 1, "api-review": 1, "postgres-rigor": 1}, c
assert c["demand_state"] == {"reload": 1, "never_loaded": 2}, c
assert meta["hook_health"]["compactions"] == 0
# The mention still counts toward the session's skill-load attribution, as before.
assert "postgres-rigor" in meta["skill_loads"], meta["skill_loads"]
PY

echo ""
echo "hook-causes-harnesses: ${pass} passed, ${fail} failed"
[ "${fail}" -eq 0 ]
