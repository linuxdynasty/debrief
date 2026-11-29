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
python3 -B - "${LIB}" "${TMP}/pi/proj/pi-2.jsonl" "${CHECK}" <<'PY' && ok "pi confirms skill loads by toolCallId and ignores typed slash mentions" || no "pi confirms skill loads by toolCallId and ignores typed slash mentions"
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

# --- 5. Shell triggers across all 4 harnesses, Pi compaction, prefix normalization, edge cases ---
mkdir -p "${TMP}/x/agy/c2/.system_generated/logs" "${TMP}/x/codex" "${TMP}/x/pi/proj" "${TMP}/x/claude/proj"
python3 -B - "${TMP}/x" <<'PY'
import json, os, sqlite3, sys
root = sys.argv[1]
BRANCH = "BLOCKED: Cannot commit/merge directly on 'main'. You are on a protected branch."

# AGY shell trigger
open(os.path.join(root, "agy/c2/.system_generated/logs/transcript.jsonl"), "w").write("\n".join(json.dumps(r) for r in [
    {"type": "USER_INPUT", "created_at": "2026-11-26T10:00:00Z", "text": "check branch"},
    {"type": "PLANNER_RESPONSE", "created_at": "2026-11-26T10:00:10Z",
     "tool_calls": [{"name": "run_command", "args": {"CommandLine": "cat notes.md && git merge-base HEAD main"}}]},
    {"type": "GENERIC", "created_at": "2026-11-26T10:00:11Z", "status": "ERROR",
     "error": "tool call denied by pre-tool hook: " + BRANCH},
]) + "\n")

# Codex shell trigger (argv list form)
open(os.path.join(root, "codex/rollout-2026-11-26-00000000-0000-4000-8000-000000000003.jsonl"), "w").write("\n".join(json.dumps(r) for r in [
    {"timestamp": "2026-11-26T11:00:00Z", "type": "session_meta", "payload": {"id": "codex-3", "cwd": "/r"}},
    {"timestamp": "2026-11-26T11:00:10Z", "type": "response_item", "payload": {
        "type": "function_call", "call_id": "sh1", "name": "shell",
        "arguments": json.dumps({"command": ["bash", "-lc", "cat notes.md && git merge-base HEAD main"]})}},
    {"timestamp": "2026-11-26T11:00:11Z", "type": "response_item", "payload": {
        "type": "function_call_output", "call_id": "sh1",
        "output": "blocked by pre-tool hook: /r/.codex/hooks/branch-guard.sh: " + BRANCH}},
]) + "\n")

# OpenCode v2 shell trigger
db = os.path.join(root, "oc.db")
con = sqlite3.connect(db)
con.executescript("""
CREATE TABLE session_v2 (id TEXT PRIMARY KEY, parent_id TEXT, directory TEXT, model TEXT,
    time_created INTEGER, time_updated INTEGER, tokens_input INTEGER, tokens_output INTEGER,
    tokens_cache_read INTEGER, tokens_cache_write INTEGER);
CREATE TABLE session_message (session_id TEXT, seq INTEGER, type TEXT, time_created INTEGER, data TEXT);
""")
t0 = 1795651200000
con.execute("INSERT INTO session_v2 VALUES ('oc-sh', NULL, '/r', 'claude-sonnet', ?, ?, 0, 0, 0, 0)", (t0, t0 + 20000))
con.execute("INSERT INTO session_message VALUES ('oc-sh', 1, 'assistant', ?, ?)", (t0 + 10000, json.dumps({
    "content": [{"type": "tool", "name": "bash", "state": {
        "status": "error", "input": {"command": "cat notes.md; git merge-base HEAD main"},
        "error": "blocked by pre-tool hook: /r/.opencode/hooks/branch-guard.sh: " + BRANCH}}]
})))
con.commit(); con.close()

# Pi shell trigger + compaction event
open(os.path.join(root, "pi/proj/pi-sh.jsonl"), "w").write("\n".join(json.dumps(r) for r in [
    {"type": "session", "id": "pi-sh", "cwd": "/r", "timestamp": "2026-11-26T12:00:00Z"},
    {"type": "compaction", "timestamp": "2026-11-26T12:00:05Z"},
    {"type": "message", "timestamp": "2026-11-26T12:00:10Z", "message": {
        "role": "assistant", "content": [{"type": "toolCall", "id": "b1", "name": "bash",
                                          "arguments": {"command": "cat notes.md && git merge-base HEAD main"}}]}},
    {"type": "message", "timestamp": "2026-11-26T12:00:11Z", "message": {
        "role": "toolResult", "toolCallId": "b1", "toolName": "bash", "isError": True,
        "content": [{"type": "text", "text": "tool call denied by pre-tool hook: " + BRANCH}]}},
]) + "\n")

# Claude dual attachment + tool_result trigger preservation AND empty-id skill load guard
open(os.path.join(root, "claude/proj/c-dual.jsonl"), "w").write("\n".join(json.dumps(r) for r in [
    {"type": "user", "sessionId": "cd1", "timestamp": "2026-11-26T13:00:00Z", "message": {"role": "user", "content": [{"type": "text", "text": "push"}]}},
    {"type": "assistant", "sessionId": "cd1", "timestamp": "2026-11-26T13:00:05Z", "message": {
        "id": "m1", "role": "assistant", "content": [
            {"type": "tool_use", "id": "", "name": "Skill", "input": {"skill": "api-review"}},
            {"type": "tool_use", "id": "g1", "name": "Bash", "input": {"command": "cd /r && git push origin main"}},
        ]}},
    {"type": "user", "sessionId": "cd1", "timestamp": "2026-11-26T13:00:06Z", "message": {"role": "user", "content": [
        {"type": "tool_result", "tool_use_id": "", "content": "ok"}]}},
    {"type": "attachment", "sessionId": "cd1", "timestamp": "2026-11-26T13:00:07Z", "attachment": {
        "type": "hook_blocking_error", "hookEvent": "PreToolUse", "hookName": "PreToolUse:Bash",
        "toolUseID": "g1", "blockingError": {"blockingError": "BLOCKED: Cannot push to main"}}},
    {"type": "user", "sessionId": "cd1", "timestamp": "2026-11-26T13:00:08Z", "message": {"role": "user", "content": [
        {"type": "tool_result", "tool_use_id": "g1", "is_error": True,
         "content": "PreToolUse:Bash hook error: BLOCKED: Cannot push to main"}]}},
    {"type": "assistant", "sessionId": "cd1", "timestamp": "2026-11-26T13:00:09Z", "message": {
        "id": "m2", "role": "assistant", "content": [{"type": "tool_use", "id": "e1", "name": "Edit", "input": {}}]}},
    {"type": "user", "sessionId": "cd1", "timestamp": "2026-11-26T13:00:10Z", "message": {"role": "user", "content": [
        {"type": "tool_result", "tool_use_id": "e1", "is_error": True,
         "content": "PreToolUse:Edit hook error: [/r/.claude/hooks/skill-nudge.sh]: BLOCKED: skill(s) not loaded: api-review"}]}},
]) + "\n")
PY
python3 -B - "${LIB}" "${TMP}/x" <<'PY' && ok "shell triggers, Pi compaction, prefix normalization, skill-list edges, and empty-id guards hold" || no "shell triggers, Pi compaction, prefix normalization, skill-list edges, and empty-id guards hold"
import os, sys
sys.path.insert(0, sys.argv[1])
root = sys.argv[2]
import debrief_extract_agy as A, debrief_extract_claude as C, debrief_extract_codex as X, debrief_extract_opencode as O, debrief_extract_pi as P
from debrief_hook_causes import parse_block_message as PM, pick_trigger
from debrief_hook_health import HookTracker
from debrief_hook_report import render_hook_health_card

am, _ = A.extract_session(os.path.join(root, "agy/c2/.system_generated/logs/transcript.jsonl"), 1.0)
assert am["hook_health"]["causes"]["PreToolUse:run_command hook"]["trigger"] == {"git merge-base": 1}, am["hook_health"]
xm, _ = X.extract_session(os.path.join(root, "codex/rollout-2026-11-26-00000000-0000-4000-8000-000000000003.jsonl"), 1.0)
assert xm["hook_health"]["causes"]["branch-guard.sh"]["trigger"] == {"git merge-base": 1}, xm["hook_health"]
om, _ = O.extract_session(os.path.join(root, "oc.db#v2:oc-sh"), 1.0)
assert om["hook_health"]["causes"]["branch-guard.sh"]["trigger"] == {"git merge-base": 1}, om["hook_health"]
pm, _ = P.extract_session(os.path.join(root, "pi/proj/pi-sh.jsonl"), 1.0)
assert pm["hook_health"]["compactions"] == 1, pm["hook_health"]
assert pm["hook_health"]["causes"]["PreToolUse:bash hook"]["trigger"] == {"git merge-base": 1}, pm["hook_health"]
assert pm["hook_health"]["causes"]["PreToolUse:bash hook"]["phase"] == {"post_compaction": 1}, pm["hook_health"]

# Wrapper prefixes strip to the exact same canonical reason across harnesses.
BODY = "BLOCKED (auto-hook): /r/a.go\nThat surface is governed by project skill(s) not loaded in this context: golang-engineering"
r_claude, _ = PM("PreToolUse:Edit hook error: [/r/.claude/hooks/skill-nudge.sh]: " + BODY)
r_agy, _ = PM("tool call denied by pre-tool hook: " + BODY)
r_codex, _ = PM("blocked by pre-tool hook: /r/.codex/hooks/skill-nudge.sh: " + BODY)
assert r_claude == r_agy == r_codex, (r_claude, r_agy, r_codex)

# Skill-list edge cases + single-word command trigger.
assert PM("BLOCKED: skill(s) not loaded: golang-engineering.")[1] == ["golang-engineering"]
assert PM("BLOCKED: skill(s) not loaded: `golang-engineering`")[1] == ["golang-engineering"]
assert PM("BLOCKED: skill(s) not loaded: architect, explain")[1] == ["architect", "explain"]
assert PM("BLOCKED: load the skill first: then retry the edit")[1] == []
assert PM("BLOCKED: load the skill: first, then retry")[1] == []
assert pick_trigger(["cat", "grep"], "BLOCKED: do not use grep, use rg") == "grep"

# Empty-key guard on HookTracker.skill_attempt/call_result.
ht = HookTracker(tracks_skill_loads=True)
ht.skill_attempt("", "api-review")
ht.call_result("", True)
assert "api-review" not in ht.loaded_skills, ht.loaded_skills

# Claude dual attachment + tool_result preserves git push trigger and empty-id Skill doesn't confirm.
cm, _ = C.extract_session(os.path.join(root, "claude/proj/c-dual.jsonl"), 1.0)
chh = cm["hook_health"]
assert chh["blocked"]["PreToolUse:Bash hook"] == 1, chh
assert chh["causes"]["PreToolUse:Bash hook"]["trigger"] == {"git push": 1}, chh["causes"]
assert chh["causes"]["skill-nudge.sh"]["kind"] == {"never_loaded": 1}, chh["causes"]

# Defensive prefix handling in render_hook_health_card when explanation does not start with hook name.
card = render_hook_health_card({"hook_health": {
    "hooks": [{"hook": "g.sh", "verdict": "guarding", "failed": 0, "timed_out": 0, "blocked": 12, "retry_loops": 0, "sessions": 1}],
    "explanations": [{"hook": "g.sh", "blocks": 12, "because": "Custom summary text", "suggestions": ["Check it"]}],
}})
assert "Custom summary text" in card, card
PY

echo ""
echo "hook-causes-harnesses: ${pass} passed, ${fail} failed"
[ "${fail}" -eq 0 ]
