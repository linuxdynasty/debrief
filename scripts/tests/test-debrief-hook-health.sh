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

# --- 8. not_tracked reflects accurate privacy boundary (never stale per-hook claim or false content-free-report claim) ---
(
	TMP_NT="$(mktemp -d)"
	trap 'rm -rf "${TMP_NT}"' EXIT
	mkdir -p "${TMP_NT}/cache/meta" "${TMP_NT}/cache/digests" "${TMP_NT}/cache/facets" "${TMP_NT}/skills" "${TMP_NT}/reports"
	: >"${TMP_NT}/hooks.jsonl"
	python3 -B - "${TMP_NT}/cache" <<'PY'
import json, os, sys, time
cdir = sys.argv[1]
now = time.time()
meta = {
    "id": "nt-outlier-1",
    "harness": "claude",
    "project": "/tmp/demo-proj",
    "first_epoch": now - 600,
    "last_epoch": now - 60,
    "prompts": 4,
    "tool_calls": 10,
    "errors": {"Command Failed": 25},
    "meta_version": 13,
}
with open(os.path.join(cdir, "meta", "claude__nt-outlier-1.json"), "w", encoding="utf-8") as fh:
    json.dump(meta, fh)
digest = {
    "id": "nt-outlier-1",
    "harness": "claude",
    "user_prompts": ["CONFIDENTIAL-E2E-MARKER-PROMPT check deploy"],
    "error_samples": ["CONFIDENTIAL-FAIL-MARKER command exited 1"],
}
with open(os.path.join(cdir, "digests", "claude__nt-outlier-1.json"), "w", encoding="utf-8") as fh:
    json.dump(digest, fh)
facet = {
    "session_id": "nt-outlier-1",
    "harness": "claude",
    "brief_summary": "CONFIDENTIAL-GOAL-MARKER fix prod migration",
}
with open(os.path.join(cdir, "facets", "claude__nt-outlier-1.json"), "w", encoding="utf-8") as fh:
    json.dump(facet, fh)
PY
	HOME="${TMP_NT}" DEBRIEF_DATA_DIR="${TMP_NT}/data" XDG_DATA_HOME="${TMP_NT}/xdg-data" XDG_CONFIG_HOME="${TMP_NT}/xdg-config" \
		bash "${KIT_DIR}/scripts/debrief.sh" aggregate --days 30 --cache-dir "${TMP_NT}/cache" --log "${TMP_NT}/hooks.jsonl" \
		--skills-dir "${TMP_NT}/skills" --no-auto-repos --no-github-cache --out "${TMP_NT}/agg.json" >/dev/null
	HOME="${TMP_NT}" DEBRIEF_DATA_DIR="${TMP_NT}/data" XDG_DATA_HOME="${TMP_NT}/xdg-data" XDG_CONFIG_HOME="${TMP_NT}/xdg-config" \
		bash "${KIT_DIR}/scripts/debrief.sh" render --aggregate "${TMP_NT}/agg.json" --reports-dir "${TMP_NT}/reports" \
		--out "${TMP_NT}/report.html" --snapshot-out "${TMP_NT}/snap.json" >/dev/null
	python3 -B - "${TMP_NT}/agg.json" "${TMP_NT}/report.html" "${TMP_NT}/snap.json" "${LIB}" <<'PY'
import json, sys
sys.path.insert(0, sys.argv[4])
from debrief_demo_fixture import build_demo_aggregate

agg = json.load(open(sys.argv[1], encoding="utf-8"))
report_html = open(sys.argv[2], encoding="utf-8").read()
snap_txt = open(sys.argv[3], encoding="utf-8").read()
demo_agg = build_demo_aggregate()
assert agg.get("meta", {}).get("total_sessions") == 1, f"expected 1 seeded session, got {agg.get('meta')}"
assert agg.get("session_health", {}).get("outliers"), "expected seeded outlier session to enter session_health"
for marker in ("CONFIDENTIAL-E2E-MARKER-PROMPT", "CONFIDENTIAL-GOAL-MARKER", "CONFIDENTIAL-FAIL-MARKER"):
    assert marker in report_html, f"outlier drill-down path must surface {marker} in report.html"
    assert marker not in snap_txt, f"snapshot must stay content-free (found {marker})"
for label, doc in (("aggregate", agg), ("demo_fixture", demo_agg)):
    nt = doc.get("not_tracked") or []
    joined = " ".join(str(x) for x in nt).lower()
    assert "per-hook firing counts" not in joined, f"{label}: stale claim in {nt}"
    assert "reports, and snapshots stay content-free" not in joined, f"{label}: false content-free-report claim in {nt}"
    assert "only bounded, redacted prompt snippets" not in joined, f"{label}: understatement of drill-down content in {nt}"
    assert "full transcript contents, file contents, and secrets" in joined, f"{label}: missing listed privacy categories in {nt}"
    assert "telemetry logs and snapshots stay content-free" in joined, f"{label}: missing accurate privacy note in {nt}"
    assert "redacted prompt snippets" in joined and "goal summaries" in joined and "sanitized failure samples" in joined, f"{label}: missing drill-down disclosures in {nt}"
PY
) && ok "not_tracked omits stale per-hook claim and accurately states snapshot/log vs HTML drill-down boundary" || no "not_tracked omits stale per-hook claim and accurately states snapshot/log vs HTML drill-down boundary"

# --- 9. 07 Next renders deterministic On the Horizon cards when --synthesis is omitted ---
python3 -B - "${LIB}" <<'PY' && ok "07 Next auto-populates grounded On the Horizon cards without --synthesis and passes audit" || no "07 Next auto-populates grounded On the Horizon cards without --synthesis and passes audit"
import copy, html as html_mod, sys
sys.path.insert(0, sys.argv[1])
from debrief_audit import audit_report
from debrief_coaching import build_coaching_playbook
from debrief_render import render_html

agg = {
    "meta": {
        "from": "2026-11-03",
        "to": "2026-12-03",
        "days_active": 10,
        "harnesses": ["claude"],
        "prompts": 40,
        "tool_calls": 120,
        "top_level_sessions": 8,
        "total_sessions": 8,
        "facets_analyzed": 8,
        "repos": [],
    },
    "by_harness": {"claude": {"sessions": 8, "top_sessions": 8, "prompts": 40, "tool_calls": 120, "errors": 4, "facets": 8}},
    "charts": {},
    "interjections": {"prompt_bearing_sessions": 8, "zero_prompt_sessions": 0, "follow_up_rate_pct": 25.0, "reasons": {}},
    "review_escapes": {
        "prs_reviewed": 6,
        "prs_with_real_escapes": 3,
        "escape_rate_pct": 50.0,
        "real_p0": 0,
        "real_p1": 2,
        "real_p2": 2,
        "by_category": [
            {"category": "missing-edge-test", "p0": 0, "p1": 2, "p2": 2, "repos": ["acme/api", "acme/web", "acme/cli"], "hint": "Require a failing boundary test before pushing."}
        ],
    },
    "hook_health": {
        "hooks": [
            {"hook": "skill-nudge.sh", "verdict": "friction", "blocked": 12, "retry_loops": 3, "failed": 0, "timed_out": 0, "ongoing": True}
        ],
        "summary": ["1 hook caused 3 retry loops: skill-nudge.sh."],
    },
    "model_routing": {
        "recommendations": [
            {"action": "ADD_CHECK", "priority": "P1", "model": "flash-mini", "harness": "agy", "task_shape": "irreversible_side_effect"}
        ],
    },
    "skill_recommendations": [
        {"action": "remove", "skill": "unused-skill", "reason": "0 loads across this 14-day window"},
    ],
    "not_tracked": [
        "Full transcript contents, file contents, and secrets (telemetry logs and snapshots stay content-free by design; outlier drill-downs show bounded, redacted prompt snippets, goal summaries, and sanitized failure samples).",
    ],
}
agg["coaching_playbook"] = build_coaching_playbook(agg, {})
html_no_syn = render_html(agg, syn={})
assert 'id="section-horizon"' in html_no_syn, "missing #section-horizon when syn is empty"
horizon_no_syn = html_no_syn.split('id="section-horizon"', 1)[1].split("</details>", 1)[0]
horizon_no_syn_txt = html_mod.unescape(horizon_no_syn)
assert "missing-edge-test" in horizon_no_syn_txt and "horizon-card" in horizon_no_syn, "missing review-escape horizon card in #section-horizon"
assert "4 post-push PR review catches in 'missing-edge-test' (0 P0, 2 P1, 2 P2)" in horizon_no_syn_txt, horizon_no_syn_txt
assert "acme/api, acme/web +1 more" in horizon_no_syn_txt, "missing top repos summary in horizon card"
assert "Break retry loops on skill-nudge.sh" in horizon_no_syn_txt, "missing hook-health horizon card in #section-horizon"
assert "skill-nudge.sh triggered 3 retry loop(s)" in horizon_no_syn_txt, horizon_no_syn_txt
assert "Gate irreversible actions on flash-mini" in horizon_no_syn_txt, "missing model-routing horizon card in #section-horizon"
assert "Fast-tier" not in horizon_no_syn_txt and "without a verification check" not in horizon_no_syn_txt, horizon_no_syn_txt
assert "ran irreversible actions without passing verification checks" in horizon_no_syn_txt, horizon_no_syn_txt
assert "executes irreversible actions, and verify it blocks unverified runs." in horizon_no_syn_txt, horizon_no_syn_txt
assert "pushes" not in horizon_no_syn_txt.lower(), horizon_no_syn_txt
assert "Prune 1 unused skill(s) to cut prompt overhead" in horizon_no_syn_txt and "unused-skill" in horizon_no_syn_txt, "missing unused-skill horizon card in #section-horizon"
aud = audit_report(agg, html=html_no_syn)
assert aud["ok"] and aud["checks_failed"] == 0, aud
# Slow hook + ESCALATE and broken hook + DOWNGRADE fallback branches pin titles, counts, and verbs
agg_slow_esc = copy.deepcopy(agg)
agg_slow_esc["hook_health"]["hooks"] = [
    {"hook": "slow-lint.sh", "verdict": "slow", "blocked": 0, "retry_loops": 0, "failed": 1, "timed_out": 4, "ongoing": True}
]
agg_slow_esc["model_routing"]["recommendations"] = [
    {"action": "ESCALATE", "priority": "P1", "model": "flash-mini", "harness": "agy", "task_shape": "complex_debug", "reason": "High retry rate on complex debug."}
]
horizon_slow_esc = html_mod.unescape(render_html(agg_slow_esc, syn={}).split('id="section-horizon"', 1)[1].split("</details>", 1)[0])
assert "Eliminate timeouts in slow-lint.sh" in horizon_slow_esc and "slow-lint.sh timed out 4 time(s)" in horizon_slow_esc and "timed out 4 times" in horizon_slow_esc, horizon_slow_esc
assert "Route harder tasks up for complex debug in agy" in horizon_slow_esc and "High retry rate on complex debug." in horizon_slow_esc, horizon_slow_esc
agg_brk_down = copy.deepcopy(agg)
agg_brk_down["hook_health"]["hooks"] = [
    {"hook": "broken-guard.sh", "verdict": "broken", "blocked": 0, "retry_loops": 0, "failed": 6, "timed_out": 2, "ongoing": True}
]
agg_brk_down["model_routing"]["recommendations"] = [
    {"action": "DOWNGRADE", "priority": "P2", "model": "opus-max", "harness": "claude", "task_shape": "doc_edit", "reason": "Routine doc edits over-provisioned."}
]
horizon_brk_down = html_mod.unescape(render_html(agg_brk_down, syn={}).split('id="section-horizon"', 1)[1].split("</details>", 1)[0])
assert "Repair failing hook broken-guard.sh" in horizon_brk_down and "broken-guard.sh failed 6 time(s)" in horizon_brk_down, horizon_brk_down
assert "Save spend on routine tasks for doc edit in claude" in horizon_brk_down and "Routine doc edits over-provisioned." in horizon_brk_down, horizon_brk_down
# Heuristic ADD_CHECK with failing-check reason and non-push action_counts must render grounded reason, suggestion, and prompt
agg_heur = copy.deepcopy(agg)
agg_heur["model_routing"]["recommendations"] = [
    {
        "action": "ADD_CHECK",
        "priority": "P1",
        "model": "flash-mini",
        "harness": "agy",
        "task_shape": "irreversible_side_effect",
        "tier_source": "heuristic",
        "action_counts": {"npm publish": 2, "db migration": 1},
        "reason": "2 flash-mini session(s) in agy ran remote/non-temp irreversible side effects (npm publish=2, db migration=1) with 3 check failure(s) and no stronger-tier gate.",
        "suggestion": "Add a pre-action check within agy before flash-mini executes npm publish, db migration.",
    },
]
html_heur = render_html(agg_heur, syn={})
horizon_heur = html_mod.unescape(html_heur.split('id="section-horizon"', 1)[1].split("</details>", 1)[0])
assert "3 check failure(s)" in horizon_heur and "Add a pre-action check within agy" in horizon_heur, horizon_heur
assert "before flash-mini in agy executes npm publish, db migration, and verify it blocks unverified runs." in horizon_heur, horizon_heur
assert "Fast-tier" not in horizon_heur and "without a verification check" not in horizon_heur and "pushes" not in horizon_heur.lower(), horizon_heur
# Non-zero-load action=remove (e.g. eval-underperforming skill) must NOT claim "0 loads" or "unused"
agg_eval_rm = copy.deepcopy(agg)
agg_eval_rm["skill_recommendations"] = [
    {
        "action": "remove",
        "target": "heavily-used-skill",
        "reason": "Blind A/B eval win rate 20% (±10% noise) underperformed stripped baseline.",
        "suggestion": "Rewrite from scratch or retire this skill and re-run scripts/replay-eval.sh.",
    },
]
html_eval_rm = render_html(agg_eval_rm, syn={})
horizon_eval_rm = html_eval_rm.split('id="section-horizon"', 1)[1].split("</details>", 1)[0]
assert "heavily-used-skill" in horizon_eval_rm and "Blind A/B eval win rate 20%" in horizon_eval_rm, horizon_eval_rm
assert "0 loads" not in horizon_eval_rm and "unused skill" not in horizon_eval_rm.lower(), horizon_eval_rm
# Multi-candidate selection: single P0 surfaces immediately; 1-P2 skipped for later eligible category; INVESTIGATE skipped for later DOWNGRADE
agg_p0 = copy.deepcopy(agg)
agg_p0["review_escapes"]["by_category"] = [
    {"category": "critical-security", "p0": 1, "p1": 0, "p2": 0, "repos": ["acme/api"]},
    {"category": "missing-edge-test", "p0": 0, "p1": 0, "p2": 4, "repos": ["acme/web"]},
]
agg_p0["model_routing"]["recommendations"] = [
    {"action": "INVESTIGATE", "priority": "P1", "model": "opus-max", "harness": "claude", "task_shape": "debug", "reason": "Investigate outliers."},
    {"action": "DOWNGRADE", "priority": "P2", "model": "opus-max", "harness": "claude", "task_shape": "doc_edit", "reason": "Routine doc edits over-provisioned."},
]
horizon_p0 = html_mod.unescape(render_html(agg_p0, syn={}).split('id="section-horizon"', 1)[1].split("</details>", 1)[0])
assert "Catch 'critical-security' defects before push" in horizon_p0 and "1 post-push PR review catch in 'critical-security' (1 P0, 0 P1, 0 P2)" in horizon_p0, horizon_p0
assert "Save spend on routine tasks for doc edit in claude" in horizon_p0 and "Routine doc edits over-provisioned." in horizon_p0, horizon_p0
agg_skip = copy.deepcopy(agg)
agg_skip["review_escapes"]["by_category"] = [
    {"category": "single-p2-noise", "p0": 0, "p1": 0, "p2": 1, "repos": ["acme/api"]},
    {"category": "exact-two-catches", "p0": 0, "p1": 1, "p2": 1, "repos": ["acme/web"]},
]
horizon_skip = html_mod.unescape(render_html(agg_skip, syn={}).split('id="section-horizon"', 1)[1].split("</details>", 1)[0])
assert "single-p2-noise" not in horizon_skip, horizon_skip
assert "Catch 'exact-two-catches' defects before push" in horizon_skip and "2 post-push PR review catches in 'exact-two-catches' (0 P0, 1 P1, 1 P2)" in horizon_skip, horizon_skip
# Override-tier ADD_CHECK with no reason preserves Fast-tier label
agg_override = copy.deepcopy(agg)
agg_override["model_routing"]["recommendations"] = [
    {"action": "ADD_CHECK", "priority": "P1", "model": "flash-mini", "harness": "agy", "task_shape": "irreversible_side_effect", "tier_source": "override"},
]
horizon_override = html_mod.unescape(render_html(agg_override, syn={}).split('id="section-horizon"', 1)[1].split("</details>", 1)[0])
assert "Fast-tier flash-mini in agy ran irreversible actions without passing verification checks" in horizon_override, horizon_override
# General category with P0 >= 1 surfaces; general category with P0 == 0 stays filtered
agg_gen_p0 = copy.deepcopy(agg)
agg_gen_p0["review_escapes"]["by_category"] = [
    {"category": "general", "p0": 1, "p1": 0, "p2": 0, "repos": ["acme/api"]},
]
horizon_gen_p0 = html_mod.unescape(render_html(agg_gen_p0, syn={}).split('id="section-horizon"', 1)[1].split("</details>", 1)[0])
assert "Catch 'general' defects before push" in horizon_gen_p0 and "1 post-push PR review catch in 'general' (1 P0, 0 P1, 0 P2)" in horizon_gen_p0, horizon_gen_p0
agg_gen_p2 = copy.deepcopy(agg)
agg_gen_p2["review_escapes"]["by_category"] = [
    {"category": "general", "p0": 0, "p1": 0, "p2": 5, "repos": ["acme/api"]},
]
horizon_gen_p2 = html_mod.unescape(render_html(agg_gen_p2, syn={}).split('id="section-horizon"', 1)[1].split("</details>", 1)[0])
assert "Catch 'general'" not in horizon_gen_p2, horizon_gen_p2
# Resolved/inactive hooks (testing each gate independently plus combined production shape) and healthy/guarding hooks emit no card
agg_resolved = copy.deepcopy(agg)
agg_resolved["hook_health"]["hooks"] = [
    {"hook": "recovered-hook.sh", "verdict": "broken", "blocked": 0, "retry_loops": 0, "failed": 6, "timed_out": 4, "ongoing": False, "failing": False},
    {"hook": "stale-slow.sh", "verdict": "slow", "blocked": 0, "retry_loops": 0, "failed": 0, "timed_out": 4, "ongoing": False, "resolved_historical": False},
    {"hook": "resolved-guard.sh", "verdict": "friction", "blocked": 8, "retry_loops": 2, "failed": 0, "timed_out": 0, "ongoing": True, "resolved_historical": True},
    {"hook": "stopped-failing.sh", "verdict": "broken", "blocked": 0, "retry_loops": 0, "failed": 3, "timed_out": 0, "ongoing": True, "failing": False},
]
horizon_resolved = html_mod.unescape(render_html(agg_resolved, syn={}).split('id="section-horizon"', 1)[1].split("</details>", 1)[0])
for inactive_h in ("recovered-hook.sh", "stale-slow.sh", "resolved-guard.sh", "stopped-failing.sh"):
    assert inactive_h not in horizon_resolved, f"inactive hook {inactive_h} must not appear in #section-horizon:\n{horizon_resolved}"
assert "Repair failing hook" not in horizon_resolved and "Break retry loops" not in horizon_resolved and "Eliminate timeouts" not in horizon_resolved, horizon_resolved
html_guarding = render_html({"hook_health": {"hooks": [{"hook": "healthy-guard.sh", "verdict": "guarding", "blocked": 10, "failed": 0, "timed_out": 0, "retry_loops": 0}]}}, syn={})
assert 'id="section-horizon"' not in html_guarding and "Repair failing hook" not in html_guarding, "guarding hook must not emit repair card"
html_empty = render_html({}, syn={})
assert 'id="section-horizon"' not in html_empty and "Recommended next workflow improvements" not in html_empty, "evidence-free aggregate must omit #section-horizon"
# Explicit synthesis still overrides fallback verbatim
html_with_syn = render_html(agg, syn={"horizon_intro": "Custom intro.", "horizon_workflows": [{"title": "Custom Play", "possible": "Custom impact."}]})
horizon_blk = html_with_syn.split('id="section-horizon"', 1)[1].split("</details>", 1)[0]
assert "Custom Play" in horizon_blk and "missing-edge-test" not in horizon_blk, horizon_blk
PY

echo ""
echo "hook-health: ${pass} passed, ${fail} failed"
[ "${fail}" -eq 0 ]
