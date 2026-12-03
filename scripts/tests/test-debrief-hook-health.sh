#!/usr/bin/env bash
# scripts/tests/test-debrief-hook-health.sh — Verify hook outcomes are split into
# broken hooks (could not run), slow hooks (timed out), and deliberate guard
# blocks, and that only broken hooks, slow hooks, and retry loops are reported
# as friction. A guard that blocks an action once is the hook working. (Busy
# guards do get a separate "Make X fire less" explanation card; that is covered
# in test-debrief-hook-causes.sh.)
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

# --- 1. Muse hook_run_terminal classification keys on status, not exit code ---
python3 -B - "${LIB}" <<'PY' && ok "muse hook events classify as failed / timed_out / blocked / ok" || no "muse hook events classify as failed / timed_out / blocked / ok"
import sys
sys.path.insert(0, sys.argv[1])
from debrief_hook_health import classify_muse_hook as c

assert c({"status": "completed", "exit_code": 0}) == ("ok", "")
assert c({"status": "failed", "exit_code": 127, "stderr": "zsh:1: no such file or directory: /r/.muse/hooks/guard-live-gate.sh"}) == ("failed", "missing_script")
# Exit 126 / permission denied means the script exists but cannot be executed.
assert c({"status": "failed", "exit_code": 126}) == ("failed", "not_executable")
assert c({"status": "failed", "exit_code": 1, "stderr": "zsh:1: permission denied: /r/.muse/hooks/stop-failure.sh"}) == ("failed", "not_executable")
assert c({"status": "failed", "exit_code": None, "error": "output_too_large: hook stderr exceeded its 16384-byte cap"}) == ("failed", "output_too_large")
assert c({"status": "failed", "exit_code": 0, "error": "`hookSpecificOutput.hookEventName` must be `PreCompact`"}) == ("failed", "invalid_output")
assert c({"status": "failed", "exit_code": 1, "stderr": "boom"}) == ("failed", "crashed")
assert c({"status": "failed", "exit_code": None, "error": "hook timed out after 5000ms"}) == ("timed_out", "timeout")
# A timeout status with no timeout text is still a timeout, not a crash.
assert c({"status": "timed_out", "exit_code": None}) == ("timed_out", "timeout")
assert c({"status": "timeout", "exit_code": 1, "stderr": "killed"}) == ("timed_out", "timeout")
assert c({"status": "blocked", "exit_code": 2, "stderr": "BLOCKED: nope"}) == ("blocked", "")
assert c({"status": "blocked", "exit_code": 0}) == ("blocked", "")
# Older records carry no status: exit 2 is the block convention, other non-zero is a failure.
assert c({"exit_code": 2}) == ("blocked", "")
assert c({"exit_code": 127}) == ("failed", "missing_script")
assert c({"exit_code": 0}) == ("ok", "")
PY

# --- 2. Readable hook names ---
python3 -B - "${LIB}" <<'PY' && ok "hook labels resolve to script names without leaking paths" || no "hook labels resolve to script names without leaking paths"
import sys
sys.path.insert(0, sys.argv[1])
from debrief_hook_health import hook_label as L

assert L("${CLAUDE_PROJECT_DIR}/.claude/hooks/skill-nudge.sh") == "skill-nudge.sh"
assert L("/Users/x/.git-ai/bin/git-ai checkpoint claude --hook-input stdin") == "git-ai"
assert L('node "$CLAUDE_PLUGIN_ROOT"/scripts/run.cjs "$CLAUDE_PLUGIN_ROOT"/scripts/context-guard-stop.mjs') == "context-guard-stop.mjs"
assert L("command hook 5", fallback="PreToolUse:Bash") == "PreToolUse:Bash hook"
assert L("", fallback="Stop") == "Stop hook"
assert L("/home/u/repo/.muse/hooks.json:pre_tool_use:def-7202dadbaa53dedb") == "pre_tool_use:def-7202dadb"
assert L("zsh:1: no such file or directory: /home/u/repo/.muse/hooks/guard-live-gate.sh") == "guard-live-gate.sh"
PY

# --- 3. Muse extractor: broken hooks vs guard blocks vs retry loop ---
mkdir -p "${TMP}/muse/s1"
python3 -B - "${TMP}/muse/s1/session.jsonl" <<'PY'
import json, sys
out = []
t = [1795168800000000]
def rec(pt, payload):
    t[0] += 1000000
    out.append({"record_type": "event", "payload_type": pt, "recorded_at": t[0], "stream": {"id": "s1", "kind": "x"}, "payload": payload})
def hook(key, status, ec, stderr="", error=None, event="PreToolUse"):
    rec("runtime.session", {"event": {"kind": "hook_run_terminal", "event": event, "hook_key": key, "status": status, "exit_code": ec, "stderr": stderr, "error": error}})
def tool_ok(cid):
    rec("tool_batch.effect.started", {"record": {"kind": "started", "call_id": cid, "tool_name": "bash"}})
    rec("tool_batch.effect.terminal", {"record": {"kind": "terminal", "call_id": cid, "outcome": {"kind": "completed"}}})
GATE = "/r/.muse/hooks.json:pre_tool_use:def-7202dadbaa53dedb"
NUDGE = "/r/.muse/hooks.json:pre_tool_use:def-b9d38e2f7e3ea319"
BIG = "/r/.muse/hooks.json:post_tool_use:def-dbc437ca21e14b6c"
rec("runtime.user_intent.accepted", {})
rec("runtime.session", {"event": {"kind": "model_user_messages", "messages": ["Fix the reducer"]}})
for i in range(3):
    hook(GATE, "failed", 127, "zsh:1: no such file or directory: /r/.muse/hooks/guard-live-gate.sh")
    tool_ok(f"a{i}")
hook(BIG, "failed", None, "", "output_too_large: hook stderr exceeded its 16384-byte cap", event="PostToolUse")
hook("/r/.muse/hooks.json:session_start:def-51374cd92e6dbb1e", "completed", 0, event="SessionStart")
# One clean guard block, then the agent complies.
hook(GATE, "blocked", 2, "BLOCKED: a ci-gates run is already in flight.")
rec("tool_batch.effect.started", {"record": {"kind": "started", "call_id": "b0", "tool_name": "bash"}})
rec("tool_batch.effect.terminal", {"record": {"kind": "terminal", "call_id": "b0", "outcome": {"kind": "rejected", "error": "tool blocked by hook: BLOCKED: a ci-gates run is already in flight."}}})
tool_ok("b1")
# Retry loop: the same guard blocks three times in a row.
for i in range(3):
    hook(NUDGE, "blocked", 2, "BLOCKED (auto-hook): /r/go/x.go governed by skill not loaded")
tool_ok("c1")
open(sys.argv[1], "w").write("\n".join(json.dumps(r) for r in out) + "\n")
PY
python3 -B - "${LIB}" "${TMP}/muse/s1/session.jsonl" <<'PY' && ok "muse extractor separates broken hooks from guard blocks and detects retry loops" || no "muse extractor separates broken hooks from guard blocks and detects retry loops"
import sys
sys.path.insert(0, sys.argv[1])
import debrief_extract_muse as M

meta, digest = M.extract_session(sys.argv[2], 1.0)
hh = meta["hook_health"]
assert hh["failed"] == {"pre_tool_use:def-7202dadb": 3, "post_tool_use:def-dbc437ca": 1}, hh
assert hh["aliases"] == {"pre_tool_use:def-7202dadb": "guard-live-gate.sh"}, hh
assert hh["blocked"] == {"pre_tool_use:def-7202dadb": 1, "pre_tool_use:def-b9d38e2f": 3}, hh
assert hh["retry_loops"] == {"pre_tool_use:def-b9d38e2f": 1}, hh
assert hh["reasons"]["pre_tool_use:def-7202dadb"] == {"missing_script": 3}, hh
assert hh["reasons"]["post_tool_use:def-dbc437ca"] == {"output_too_large": 1}, hh
ec = meta["error_categories"]
assert ec.get("Hook Failed") == 4 and "Hook Blocked" not in ec, ec
# A tool call rejected by a guard is the guard working, not a tool error.
assert meta["errors"] == {}, meta["errors"]
assert meta["hook_blocks"] == {"pre_tool_use:def-7202dadb": 1, "pre_tool_use:def-b9d38e2f": 3}, meta["hook_blocks"]
assert digest["hook_health"] == {"failed": 4, "timed_out": 0, "blocked": 4, "retry_loops": 1}, digest["hook_health"]
# Problems are stamped with the hook event's own time, not the session's start and end.
gt = hh["times"]["pre_tool_use:def-7202dadb"]
assert meta["first_epoch"] < gt["failed"][0] < gt["failed"][1] < gt["blocked"][0] < meta["last_epoch"], (gt, meta["first_epoch"], meta["last_epoch"])
lt = hh["times"]["pre_tool_use:def-b9d38e2f"]
assert lt["retry_loops"][0] == lt["retry_loops"][1] == lt["blocked"][1], lt
assert any(s.startswith("hook failed") and "missing_script" in s for s in digest["error_samples"]), digest["error_samples"]
PY

# --- 4. Claude extractor: guard blocks, non-blocking hook errors, hook timeouts ---
mkdir -p "${TMP}/claude/proj"
python3 -B - "${TMP}/claude/proj/c1.jsonl" <<'PY'
import json, sys
out = []
n = [0]
def ts():
    n[0] += 1
    return "2026-11-20T10:%02d:00.000Z" % n[0]
def use(uid, name):
    out.append({"type": "assistant", "sessionId": "c1", "timestamp": ts(), "message": {"role": "assistant", "content": [{"type": "tool_use", "id": uid, "name": name, "input": {}}]}})
def result(uid, text=None, err=False):
    blk = {"type": "tool_result", "tool_use_id": uid, "content": text or "ok"}
    if err:
        blk["is_error"] = True
    out.append({"type": "user", "sessionId": "c1", "timestamp": ts(), "message": {"role": "user", "content": [blk]}})
def attach(a):
    out.append({"type": "attachment", "sessionId": "c1", "timestamp": ts(), "attachment": a})
out.append({"type": "user", "sessionId": "c1", "timestamp": ts(), "message": {"role": "user", "content": [{"type": "text", "text": "Fix the reducer"}]}})
NUDGE = "PreToolUse:Edit hook error: [${CLAUDE_PROJECT_DIR}/.claude/hooks/skill-nudge.sh]: BLOCKED (auto-hook): /r/go/x.go That surface is governed by project skill(s) not loaded"
for i in range(3):
    use(f"e{i}", "Edit"); result(f"e{i}", NUDGE, err=True)
use("ok1", "Read"); result("ok1")
use("b1", "Bash"); result("b1", "PreToolUse:Bash hook error: BLOCKED: Cannot commit directly on 'main'.", err=True)
use("ok2", "Read"); result("ok2")
use("x1", "Bash"); result("x1", "exit status 1: boom", err=True)
attach({"type": "hook_non_blocking_error", "hookName": "PreToolUse:Bash", "hookEvent": "PreToolUse", "exitCode": 127, "stderr": "Failed with non-blocking status code: /bin/sh: /Users/x/.git-ai/bin/git-ai: No such file or directory", "command": "/Users/x/.git-ai/bin/git-ai checkpoint claude --hook-input stdin"})
attach({"type": "hook_non_blocking_error", "hookName": "PreToolUse:Bash", "hookEvent": "PreToolUse", "exitCode": 1, "stderr": "Hook JSON output validation failed — hookSpecificOutput is missing required field", "command": "$HOME/.claude/hooks/pre-tool-guard.sh"})
attach({"type": "hook_cancelled", "hookName": "Stop", "hookEvent": "Stop", "command": 'node "$CLAUDE_PLUGIN_ROOT"/scripts/run.cjs "$CLAUDE_PLUGIN_ROOT"/scripts/context-guard-stop.mjs', "timedOut": True, "timeoutMs": 5000})
attach({"type": "hook_cancelled", "hookName": "PostToolUse:Read", "hookEvent": "PostToolUse"})
attach({"type": "hook_blocking_error", "hookName": "Stop", "hookEvent": "Stop", "blockingError": {"blockingError": "You are stopping with an active goal still open."}})
attach({"type": "hook_success", "hookName": "PostToolUse:Bash", "hookEvent": "PostToolUse", "exitCode": 0, "command": "command hook 6"})
open(sys.argv[1], "w").write("\n".join(json.dumps(r) for r in out) + "\n")
PY
python3 -B - "${LIB}" "${TMP}/claude/proj/c1.jsonl" <<'PY' && ok "claude extractor reads guard blocks, broken hooks, and hook timeouts from the transcript" || no "claude extractor reads guard blocks, broken hooks, and hook timeouts from the transcript"
import sys
sys.path.insert(0, sys.argv[1])
import debrief_extract_claude as C

meta, digest = C.extract_session(sys.argv[2], 1.0)
hh = meta["hook_health"]
assert hh["blocked"] == {"skill-nudge.sh": 3, "PreToolUse:Bash hook": 1, "Stop hook": 1}, hh
assert hh["retry_loops"] == {"skill-nudge.sh": 1}, hh
assert hh["failed"] == {"git-ai": 1, "pre-tool-guard.sh": 1}, hh
assert hh["reasons"] == {"git-ai": {"missing_script": 1}, "pre-tool-guard.sh": {"invalid_output": 1}}, hh
# A cancel without timedOut is a user interrupt, not a slow hook.
assert hh["timed_out"] == {"context-guard-stop.mjs": 1}, hh
ec = meta["error_categories"]
assert "Hook Blocked" not in ec and ec.get("Hook Failed") == 2 and ec.get("Hook Timeout") == 1 and ec.get("Command Failed") == 1, ec
# Only the genuine shell failure counts as a tool error.
assert meta["errors"] == {"Bash": 1}, meta["errors"]
assert digest["hook_health"] == {"failed": 2, "timed_out": 1, "blocked": 5, "retry_loops": 1}, digest["hook_health"]
ct = hh["times"]
assert meta["first_epoch"] < ct["skill-nudge.sh"]["blocked"][0] < ct["skill-nudge.sh"]["blocked"][1] < ct["git-ai"]["failed"][0] <= meta["last_epoch"], ct
assert ct["context-guard-stop.mjs"]["timed_out"][0] > ct["git-ai"]["failed"][1], ct
PY

# --- 5. Aggregation: per-hook verdicts, alias merge, legacy fallback ---
python3 -B - "${LIB}" <<'PY' && ok "aggregate ranks hooks by verdict: broken, friction, slow, guarding" || no "aggregate ranks hooks by verdict: broken, friction, slow, guarding"
import sys
sys.path.insert(0, sys.argv[1])
from debrief_hook_health import aggregate_hook_health

D16, D19, D26 = 1794787200.0, 1795046400.0, 1795651200.0  # 2026-11-16, -19, -26 (UTC)
metas = [
    {"first_epoch": D16, "last_epoch": D16, "hook_health": {
        "failed": {"pre_tool_use:def-7202dadb": 40}, "aliases": {"pre_tool_use:def-7202dadb": "guard-live-gate.sh"},
        "reasons": {"pre_tool_use:def-7202dadb": {"missing_script": 40}}}},
    {"first_epoch": D19, "last_epoch": D19, "hook_health": {
        "failed": {"pre_tool_use:def-7202dadb": 10}, "reasons": {"pre_tool_use:def-7202dadb": {"missing_script": 10}},
        "blocked": {"pre_tool_use:def-7202dadb": 2, "skill-nudge.sh": 9}, "retry_loops": {"skill-nudge.sh": 2}}},
    {"first_epoch": D26, "last_epoch": D26, "hook_health": {
        "blocked": {"branch-guard.sh": 30, "guard-live-gate.sh": 1}, "timed_out": {"context-guard-stop.mjs": 4}, "failed": {"flaky.sh": 1}}},
    # Extracted by a harness without hook detail: only the old error category is available.
    {"first_epoch": D26, "last_epoch": D26, "error_categories": {"Hook Blocked": 5}},
    {"first_epoch": D26, "last_epoch": D26},
]
h = aggregate_hook_health(metas)
t = h["totals"]
assert t["failed"] == 51 and t["timed_out"] == 4 and t["blocked"] == 47 and t["retry_loops"] == 2, t
assert t["sessions_failed"] == 3 and t["sessions_blocked"] == 3 and t["sessions_looped"] == 1, t
rows = {r["hook"]: r for r in h["hooks"]}
gate = rows["guard-live-gate.sh"]
assert gate["failed"] == 50 and gate["blocked"] == 3 and gate["verdict"] == "broken" and gate["top_reason"] == "missing_script", gate
# The repaired hook still blocks on the 26th; its failures are dated to when they happened.
assert gate["first_seen"] == "2026-11-16" and gate["last_seen"] == "2026-11-19" and gate["sessions"] == 3, gate
assert "pre_tool_use:def-7202dadb" not in rows, rows.keys()
assert rows["skill-nudge.sh"]["verdict"] == "friction" and rows["skill-nudge.sh"]["retry_loops"] == 2, rows["skill-nudge.sh"]
assert rows["context-guard-stop.mjs"]["verdict"] == "slow", rows
assert rows["branch-guard.sh"]["verdict"] == "guarding" and rows["branch-guard.sh"]["blocked"] == 30, rows
assert rows["flaky.sh"]["verdict"] == "flaky", rows
assert rows["(unnamed hook)"]["blocked"] == 5 and rows["(unnamed hook)"]["verdict"] == "guarding", rows
order = [r["verdict"] for r in h["hooks"]]
assert order == sorted(order, key=["broken", "friction", "slow", "flaky", "guarding"].index), order
assert aggregate_hook_health([{"first_epoch": D26}])["hooks"] == []
# Ongoing = the problem was still happening within 2 days of the end of the window (the 26th).
assert gate["ongoing"] is False and rows["flaky.sh"]["ongoing"] is True and rows["context-guard-stop.mjs"]["ongoing"] is True, rows
assert rows["skill-nudge.sh"]["ongoing"] is False and rows["branch-guard.sh"]["ongoing"] is None, rows
summ = " ".join(h["summary"])
assert "1 broken hook exceeded the failure threshold (50 failures): guard-live-gate.sh" in summ, summ
assert "None are still failing; the last failure was on 2026-11-19" in summ, summ
assert "skill-nudge.sh" in summ and "retry loop" in summ, summ
assert "1 unresolved hook timed out 3+ times (4 timeouts): context-guard-stop.mjs" in summ, summ
assert "2 hooks only blocked actions and agents complied (35 blocks)" in summ, summ
still = aggregate_hook_health([{"first_epoch": D26, "last_epoch": D26, "hook_health": {"failed": {"a.sh": 9, "b.sh": 4}}},
                               {"first_epoch": D16, "last_epoch": D16, "hook_health": {"failed": {"c.sh": 5}}}])
assert "2 are still failing at the end of the window: a.sh, b.sh" in " ".join(still["summary"]), still["summary"]
assert aggregate_hook_health([{"first_epoch": D26}])["summary"] == []

# A multi-day session: the hook failed only on the first day. Dates come from the hook events.
long_sess = aggregate_hook_health([{"first_epoch": D16, "last_epoch": D26, "hook_health": {
    "failed": {"x.sh": 5}, "times": {"x.sh": {"failed": [D16 + 60, D16 + 120]}}}}])
x = long_sess["hooks"][0]
assert x["last_seen"] == "2026-11-16" and x["last_failed"] == "2026-11-16" and x["ongoing"] is False and x["failing"] is False, x
assert "None are still failing; the last failure was on 2026-11-16" in " ".join(long_sess["summary"]), long_sess["summary"]

# A repaired hook that later loops (or times out) has a recent problem but is not still failing.
mix = aggregate_hook_health([
    {"first_epoch": D16, "last_epoch": D16, "hook_health": {"failed": {"mix.sh": 5}}},
    {"first_epoch": D26, "last_epoch": D26, "hook_health": {"blocked": {"mix.sh": 6}, "retry_loops": {"mix.sh": 2}, "timed_out": {"mix.sh": 1}}},
])
m = mix["hooks"][0]
assert m["verdict"] == "broken" and m["ongoing"] is True and m["last_seen"] == "2026-11-26", m
assert m["failing"] is False and m["last_failed"] == "2026-11-16", m
msum = " ".join(mix["summary"])
assert "still failing" not in msum.replace("None are still failing", "") and "the last failure was on 2026-11-16" in msum, msum
assert gate["failing"] is False and gate["last_failed"] == "2026-11-19" and rows["flaky.sh"]["failing"] is True, (gate, rows["flaky.sh"])
assert rows["skill-nudge.sh"]["failing"] is None and rows["skill-nudge.sh"]["last_failed"] is None, rows["skill-nudge.sh"]
PY

# --- 6. Coaching: guard blocks alone are not friction; broken hooks and loops are named ---
python3 -B - "${LIB}" <<'PY' && ok "coaching only raises hook cards for broken hooks, slow hooks, and retry loops" || no "coaching only raises hook cards for broken hooks, slow hooks, and retry loops"
import sys
sys.path.insert(0, sys.argv[1])
from debrief_coaching import build_coaching_playbook
from debrief_hook_health import aggregate_hook_health

def cards(metas, friction=None):
    agg = {"charts": {"tool_error_categories": {}, "primary_friction_types": friction or {}}, "meta": {}, "hook_health": aggregate_hook_health(metas)}
    return build_coaching_playbook(agg, {})["for_agents"]

guard_only = [{"first_epoch": 1795651200.0, "hook_health": {"blocked": {"branch-guard.sh": 800, "skill-nudge.sh": 300}}}]
got = cards(guard_only, {"hook_or_env_retry": 40})
assert not any("hook" in c["title"].lower() for c in got), got

broken = [{"first_epoch": 1794787200.0, "last_epoch": 1794787200.0, "hook_health": {
    "failed": {"guard-live-gate.sh": 5359, "issue-capture.sh": 5268}, "blocked": {"skill-nudge.sh": 405},
    "reasons": {"guard-live-gate.sh": {"missing_script": 5359}, "issue-capture.sh": {"missing_script": 5268}}}}]
got = cards(broken)
fix = [c for c in got if c["title"] == "Repair hooks that are failing to run"]
assert len(fix) == 1, got
assert "10,627" in fix[0]["evidence"] and "guard-live-gate.sh" in fix[0]["evidence"] and "issue-capture.sh" in fix[0]["evidence"], fix
assert "2026-11-16" in fix[0]["evidence"], fix
assert "not protecting" in fix[0]["action"], fix
assert "Still failing at the end of the window: guard-live-gate.sh, issue-capture.sh" in fix[0]["evidence"], fix
# Historical hooks that stopped failing (failing=False) stay out of active "Repair hooks" coaching cards,
# while later retry loops still emit the active retry-loop card and summary keeps the stopped-failure date.
relooped = broken + [{"first_epoch": 1795651200.0, "last_epoch": 1795651200.0, "hook_health": {
    "blocked": {"guard-live-gate.sh": 9}, "retry_loops": {"guard-live-gate.sh": 2}}}]
relooped_cards = cards(relooped)
assert not any(c["title"] == "Repair hooks that are failing to run" for c in relooped_cards), relooped_cards
assert any(c["title"] == "Break retry loops into guard hooks" and "guard-live-gate.sh" in c["evidence"] for c in relooped_cards), relooped_cards
assert "None are still failing; the last failure was on 2026-11-16" in " ".join(aggregate_hook_health(relooped)["summary"])
stopped = broken + [{"first_epoch": 1795651200.0, "last_epoch": 1795651200.0}]
stopped_cards = cards(stopped)
assert not any(c["title"] == "Repair hooks that are failing to run" for c in stopped_cards), stopped_cards
assert "None are still failing; the last failure was on 2026-11-16" in " ".join(aggregate_hook_health(stopped)["summary"])
assert not any("retry" in c["title"].lower() for c in got), got

looping = [{"first_epoch": 1795651200.0, "last_epoch": 1795651200.0, "hook_health": {
    "blocked": {"skill-nudge.sh": 60, "branch-guard.sh": 12}, "retry_loops": {"skill-nudge.sh": 7}}}]
got = cards(looping)
loop = [c for c in got if c["title"] == "Break retry loops into guard hooks"]
assert len(loop) == 1 and "skill-nudge.sh" in loop[0]["evidence"] and "7" in loop[0]["evidence"], got
assert "branch-guard.sh" not in loop[0]["evidence"], loop

slow = [{"first_epoch": 1795651200.0, "last_epoch": 1795651200.0, "hook_health": {"timed_out": {"context-guard-stop.mjs": 33}}}]
got = cards(slow)
assert any(c["title"] == "Speed up hooks that time out" and "context-guard-stop.mjs" in c["evidence"] for c in got), got
PY

# --- 7. Report card: verdicts render, hook names are escaped, guard blocks stay out of the error chart ---
python3 -B - "${LIB}" <<'PY' && ok "report renders the Hook Health table and keeps guard blocks out of tool errors" || no "report renders the Hook Health table and keeps guard blocks out of tool errors"
import sys
sys.path.insert(0, sys.argv[1])
from debrief_hook_health import aggregate_hook_health, tool_error_chart
from debrief_hook_report import render_hook_health_card
from debrief_render_skills import render_friction_cards

metas = [{"first_epoch": 1795651200.0, "last_epoch": 1795651200.0, "hook_health": {
    "failed": {"<img src=x>.sh": 9}, "reasons": {"<img src=x>.sh": {"missing_script": 9}},
    "blocked": {"branch-guard.sh": 30}}}]
agg = {"hook_health": aggregate_hook_health(metas), "charts": {}}
card = render_hook_health_card(agg)
assert "Hook Health" in card and "BROKEN" in card and "GUARDING" in card and "script missing" in card, card
assert "(ongoing)" in card and "still failing at the end of the window" in card, card
assert "script missing, last 2026-11-26, still failing" in card, card
assert "<img" not in card and "&lt;img src=x&gt;.sh" in card, card
assert render_hook_health_card({"hook_health": {"hooks": []}}) == "" and render_hook_health_card({}) == ""
_, fric_html = render_friction_cards(agg, {})
assert 'id="section-hook-health"' in fric_html, fric_html
assert tool_error_chart({"Hook Blocked": 500, "Hook Failed": 9, "Edit Failed": 3}) == {"Hook Failed": 9, "Edit Failed": 3}
PY

# --- 8. not_tracked reflects content-free privacy boundary, never stale 'Per-hook firing counts' claim ---
(
	TMP_NT="$(mktemp -d)"
	trap 'rm -rf "${TMP_NT}"' EXIT
	mkdir -p "${TMP_NT}/cache" "${TMP_NT}/skills"
	: >"${TMP_NT}/hooks.jsonl"
	HOME="${TMP_NT}" DEBRIEF_DATA_DIR="${TMP_NT}/data" XDG_DATA_HOME="${TMP_NT}/xdg-data" XDG_CONFIG_HOME="${TMP_NT}/xdg-config" \
		bash "${KIT_DIR}/scripts/debrief.sh" aggregate --days 30 --cache-dir "${TMP_NT}/cache" --log "${TMP_NT}/hooks.jsonl" \
		--skills-dir "${TMP_NT}/skills" --no-auto-repos --no-github-cache --out "${TMP_NT}/agg.json" >/dev/null
	python3 -B - "${TMP_NT}/agg.json" "${LIB}" <<'PY'
import json, sys
sys.path.insert(0, sys.argv[2])
from debrief_demo_fixture import build_demo_aggregate

agg = json.load(open(sys.argv[1], encoding="utf-8"))
demo_agg = build_demo_aggregate()
for label, doc in (("aggregate", agg), ("demo_fixture", demo_agg)):
    nt = doc.get("not_tracked") or []
    joined = " ".join(str(x) for x in nt)
    assert "per-hook firing counts" not in joined.lower(), f"{label}: stale claim in {nt}"
    assert "content-free" in joined.lower(), f"{label}: missing content-free privacy note in {nt}"
PY
) && ok "not_tracked omits stale per-hook firing claim and documents content-free privacy boundary" || no "not_tracked omits stale per-hook firing claim and documents content-free privacy boundary"

echo ""
echo "hook-health: ${pass} passed, ${fail} failed"
[ "${fail}" -eq 0 ]
