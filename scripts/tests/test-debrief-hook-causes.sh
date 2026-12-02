#!/usr/bin/env bash
# scripts/tests/test-debrief-hook-causes.sh — Verify debrief explains WHY a guard
# hook fired: where in the session (cold start, after compaction, mid-session),
# main agent or subagent, what the guard demanded, and what triggered it, so the
# report can suggest the upstream fix that makes the hook fire less.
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

# --- 1. Block messages reduce to a path-free reason plus the skills demanded ---
python3 -B - "${LIB}" <<'PY' && ok "block messages parse into a path-free reason, demanded skills, and a trigger family" || no "block messages parse into a path-free reason, demanded skills, and a trigger family"
import sys
sys.path.insert(0, sys.argv[1])
from debrief_hook_causes import command_families, command_family, parse_block_message as P, pick_trigger

r, d = P("PreToolUse:Edit hook error: [${CLAUDE_PROJECT_DIR}/.claude/hooks/skill-nudge.sh]: BLOCKED (auto-hook): /Users/x/repo/go/internal/a.go\nThat surface is governed by project skill(s) not loaded in this context: golang-engineering, eshu-correlation-truth\nInvoke each via the Skill tool, then retry.")
assert d == ["golang-engineering", "eshu-correlation-truth"], d
assert "/Users" not in r and "a.go" not in r and "golang-engineering" not in r, r
assert "governed by project skill(s) not loaded in this context: <skills>" in r, r
r, d = P("BLOCKED (auto-hook): /home/u/r/x.go\nThat surface is governed by project skill(s) not loaded in this context: eshu-folder-doc-keeper")
assert d == ["eshu-folder-doc-keeper"] and "/home" not in r, (r, d)
r, d = P("PreToolUse:Bash hook error: \U0001F6AB BLOCKED: Cannot commit/merge directly on 'main'. You are on a protected branch.\n\nDO THIS INSTEAD:\n  make a feature branch")
assert d == [] and r == "BLOCKED: Cannot commit/merge directly on 'main'. You are on a protected branch.", r
# Prose after a colon is not a skill list.
r, d = P("BLOCKED: load the skill first: then retry the edit")
assert d == [], d
assert P("") == ("", [])

assert command_family("git merge-base HEAD main") == "git merge-base"
assert command_family("cd ~/w && FOO=1 git commit -m x") == "git commit"
assert command_family("rtk proxy go test ./...") == "go test"
assert command_family("python3 - <<'PY'\nprint(1)\nPY") == "python3"
assert command_family("/usr/local/bin/make build") == "make build"
assert command_family("git -C /w status") == "git status"
assert command_family("") == ""
# Every command in a shell line, heredoc bodies excluded.
fams = command_families("cd ~/w && cat notes.md; git merge-base HEAD main | head -1\npython3 - <<'PY'\nimport os\nPY")
assert fams == ["cat", "git merge-base", "head", "python3"], fams
# The trigger is the command the hook's message is about; unmatched compound lines return "".
assert pick_trigger(fams, "BLOCKED: Cannot commit/merge directly on 'main'.") == "git merge-base"
assert pick_trigger(["cat", "rg"], "BLOCKED: a gate run is already in flight.") == ""
assert pick_trigger("Edit", "anything") == "Edit" and pick_trigger([], "x") == ""

# A harness that does not report skill loads cannot tell "never loaded" from "loaded and lost":
# the cause is recorded as a demand with unknown load state, never guessed.
from debrief_hook_health import HookTracker
MSG = "BLOCKED: /r/x.go is governed by skill(s) not loaded in this context: golang-engineering"
blind = HookTracker()
assert blind.tool_error("PreToolUse:Edit hook error: " + MSG, tool="Edit") is True
c = blind.to_meta()["causes"]["PreToolUse:Edit hook"]
assert c["kind"] == {"skill_demanded": 1} and c["demand_state"] == {"unknown": 1} and c["trigger"] == {"Edit": 1}, c
seeing = HookTracker()
seeing.tracks_skill_loads = True
seeing.tool_error("PreToolUse:Edit hook error: " + MSG, tool="Edit")
assert seeing.to_meta()["causes"]["PreToolUse:Edit hook"]["kind"] == {"never_loaded": 1}
PY

# --- 2. Claude extractor: phase, demanded skills (reload vs never loaded), trigger ---
mkdir -p "${TMP}/claude/proj"
python3 -B - "${TMP}/claude/proj/c1.jsonl" <<'PY'
import json, sys
out = []
n = [0]
def ts():
    n[0] += 1
    return "2026-11-20T10:%02d:%02d.000Z" % (n[0] // 60, n[0] % 60)
def use(uid, name, inp=None):
    out.append({"type": "assistant", "sessionId": "c1", "timestamp": ts(), "message": {"role": "assistant", "content": [{"type": "tool_use", "id": uid, "name": name, "input": inp or {}}]}})
def result(uid, text=None, err=False):
    blk = {"type": "tool_result", "tool_use_id": uid, "content": text or "ok"}
    if err:
        blk["is_error"] = True
    out.append({"type": "user", "sessionId": "c1", "timestamp": ts(), "message": {"role": "user", "content": [blk]}})
def nudge(skill):
    return ("PreToolUse:Edit hook error: [${CLAUDE_PROJECT_DIR}/.claude/hooks/skill-nudge.sh]: BLOCKED (auto-hook): /r/go/x.go\n"
            "That surface is governed by project skill(s) not loaded in this context: " + skill)
BRANCH = "PreToolUse:Bash hook error: BLOCKED: Cannot commit/merge directly on 'main'. You are on a protected branch."
out.append({"type": "user", "sessionId": "c1", "timestamp": ts(), "message": {"role": "user", "content": [{"type": "text", "text": "Fix the reducer"}]}})
# Cold start: second tool call is blocked, skill never loaded.
use("r0", "Read"); result("r0")
use("e0", "Edit"); result("e0", nudge("golang-engineering"), err=True)
use("s0", "Skill", {"skill": "golang-engineering"}); result("s0")
use("e1", "Edit"); result("e1")
# Mid-session: plenty of tool calls later, a branch guard fires on a read-only git command.
for i in range(14):
    use(f"m{i}", "Read"); result(f"m{i}")
use("g0", "Bash", {"command": "cat notes.md; git merge-base HEAD main"}); result("g0", BRANCH, err=True)
for i in range(3):
    use(f"k{i}", "Read"); result(f"k{i}")
# Compaction drops the loaded skill; the next edit is blocked for a skill loaded earlier.
out.append({"type": "system", "subtype": "compact_boundary", "sessionId": "c1", "timestamp": ts(), "compactMetadata": {"trigger": "auto"}})
use("p0", "Read"); result("p0")
use("e2", "Edit"); result("e2", nudge("golang-engineering"), err=True)
use("e3", "Edit"); result("e3")
# A skill load that errors is not a load: the later demand is "never loaded", not context loss.
use("s9", "Skill", {"skill": "postgres-rigor"}); result("s9", "Unknown skill: postgres-rigor", err=True)
use("e4", "Edit"); result("e4", nudge("postgres-rigor"), err=True)
open(sys.argv[1], "w").write("\n".join(json.dumps(r) for r in out) + "\n")
PY
python3 -B - "${LIB}" "${TMP}/claude/proj/c1.jsonl" <<'PY' && ok "claude extractor records why each guard fired: phase, demands, reload state, trigger" || no "claude extractor records why each guard fired: phase, demands, reload state, trigger"
import sys
sys.path.insert(0, sys.argv[1])
import debrief_extract_claude as C

meta, _ = C.extract_session(sys.argv[2], 1.0)
why = meta["hook_health"]["causes"]
n = why["skill-nudge.sh"]
assert n["phase"] == {"cold_start": 1, "post_compaction": 2}, n
# The first block is for a skill the session never had; the second for one it had and lost;
# the third for a skill whose only load attempt failed.
assert n["kind"] == {"never_loaded": 2, "context_lost": 1}, n
assert n["demands"] == {"golang-engineering": 2, "postgres-rigor": 1}, n
assert n["demand_state"] == {"never_loaded": 2, "reload": 1}, n
assert n["trigger"] == {"Edit": 3}, n
assert list(n["reason"].values()) == [3] and "<skills>" in list(n["reason"])[0] and "/r/go" not in list(n["reason"])[0], n
b = why["PreToolUse:Bash hook"]
assert b["phase"] == {"mid_session": 1} and b["kind"] == {"mid_session": 1} and b["trigger"] == {"git merge-base": 1}, b
assert "Cannot commit/merge directly" in list(b["reason"])[0], b
assert meta["hook_health"]["compactions"] == 1, meta["hook_health"]

# Parallel calls: a Read and a Skill go out in one assistant message. The Read result must not
# confirm the Skill load, so a block that arrives before the Skill result is "never loaded".
# A tool result with no matching tool call must not crash extraction.
import json, os
par = os.path.join(os.path.dirname(sys.argv[2]), "par.jsonl")
NUDGE = ("PreToolUse:Edit hook error: [${CLAUDE_PROJECT_DIR}/.claude/hooks/skill-nudge.sh]: BLOCKED (auto-hook): /r/go/x.go\n"
         "That surface is governed by project skill(s) not loaded in this context: golang-engineering")
def ts(i):
    return "2026-11-20T11:00:%02d.000Z" % i
recs = [
    {"type": "user", "sessionId": "par", "timestamp": ts(1), "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": "orphan", "content": "ok"}]}},
    {"type": "user", "sessionId": "par", "timestamp": ts(2), "message": {"role": "user", "content": [{"type": "text", "text": "Fix it"}]}},
    {"type": "assistant", "sessionId": "par", "timestamp": ts(3), "message": {"role": "assistant", "id": "m1", "content": [
        {"type": "tool_use", "id": "r1", "name": "Read", "input": {}},
        {"type": "tool_use", "id": "s1", "name": "Skill", "input": {"skill": "golang-engineering"}}]}},
    {"type": "user", "sessionId": "par", "timestamp": ts(4), "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": "r1", "content": "ok"}]}},
    {"type": "assistant", "sessionId": "par", "timestamp": ts(5), "message": {"role": "assistant", "id": "m2", "content": [{"type": "tool_use", "id": "e1", "name": "Edit", "input": {}}]}},
    {"type": "user", "sessionId": "par", "timestamp": ts(6), "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": "e1", "content": NUDGE, "is_error": True}]}},
    {"type": "user", "sessionId": "par", "timestamp": ts(7), "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": "s1", "content": "loaded"}]}},
    {"type": "assistant", "sessionId": "par", "timestamp": ts(8), "message": {"role": "assistant", "id": "m3", "content": [{"type": "tool_use", "id": "e2", "name": "Edit", "input": {}}]}},
    {"type": "user", "sessionId": "par", "timestamp": ts(9), "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": "e2", "content": NUDGE, "is_error": True}]}},
]
open(par, "w").write("\n".join(json.dumps(r) for r in recs) + "\n")
pm, _ = C.extract_session(par, 1.0)
pk = pm["hook_health"]["causes"]["skill-nudge.sh"]
# First block: the Skill result had not arrived. Second block: it had, with 0 compactions -> re_demanded (not context_lost).
assert pk["kind"] == {"never_loaded": 1, "re_demanded": 1}, pk
PY

# --- 3. Muse extractor: compaction + tool that was held by the hook ---
mkdir -p "${TMP}/muse/s1"
python3 -B - "${TMP}/muse/s1/session.jsonl" <<'PY'
import json, sys
out = []
t = [1795168800000000]
def rec(pt, payload):
    t[0] += 1000000
    out.append({"record_type": "event", "payload_type": pt, "recorded_at": t[0], "stream": {"id": "s1", "kind": "x"}, "payload": payload})
def ev(e):
    rec("runtime.session", {"event": e})
def tool_ok(cid, name="bash"):
    rec("tool_batch.effect.started", {"record": {"kind": "started", "call_id": cid, "tool_name": name}})
    rec("tool_batch.effect.terminal", {"record": {"kind": "terminal", "call_id": cid, "outcome": {"kind": "completed"}}})
NUDGE = "/r/.muse/hooks.json:pre_tool_use:def-b9d38e2f7e3ea319"
def blocked(cid, i, skill):
    ev({"kind": "assistant_tool_calls_committed", "tool_calls": [{"call_id": cid, "name": "edit_file", "args": "{\"path\":\"go/x.go\"}"}]})
    ev({"kind": "hook_run_started", "event": "PreToolUse", "hook_key": NUDGE, "run_id": f"{NUDGE}:{i}", "held_call": {"tool_call_id": cid}})
    ev({"kind": "hook_run_terminal", "event": "PreToolUse", "hook_key": NUDGE, "run_id": f"{NUDGE}:{i}", "status": "blocked", "exit_code": 2,
        "stderr": "BLOCKED (auto-hook): /r/go/x.go\nThat surface is governed by project skill(s) not loaded in this context: " + skill})
rec("runtime.user_intent.accepted", {})
ev({"kind": "model_user_messages", "messages": ["Fix the reducer"]})
blocked("c1", 1, "golang-engineering")
ev({"kind": "skill_read_observed", "skill_id": "golang-engineering"})
for i in range(12):
    tool_ok(f"t{i}")
ev({"kind": "context_compaction_installed", "install_id": "install-1"})
tool_ok("u1")
blocked("c2", 2, "golang-engineering")
# A read_skill call that fails is not a load.
ev({"kind": "assistant_tool_calls_committed", "tool_calls": [{"call_id": "rs1", "name": "read_skill", "args": "{\"name\":\"postgres-rigor\"}"}]})
rec("tool_batch.effect.started", {"record": {"kind": "started", "call_id": "rs1", "tool_name": "read_skill"}})
rec("tool_batch.effect.terminal", {"record": {"kind": "terminal", "call_id": "rs1", "outcome": {"kind": "failed", "error": "skill not found"}}})
blocked("c3", 3, "postgres-rigor")
# A compaction hook that fails to run.
ev({"kind": "hook_run_terminal", "event": "PreCompact", "hook_key": "/r/.muse/hooks.json:pre_compact:def-1353cac1f48e992c", "status": "failed", "exit_code": 0,
    "error": "`hookSpecificOutput.hookEventName` must be `PreCompact`"})
open(sys.argv[1], "w").write("\n".join(json.dumps(r) for r in out) + "\n")
PY
python3 -B - "${LIB}" "${TMP}/muse/s1/session.jsonl" <<'PY' && ok "muse extractor records compactions, the held tool, and which event a failing hook runs on" || no "muse extractor records compactions, the held tool, and which event a failing hook runs on"
import sys
sys.path.insert(0, sys.argv[1])
import debrief_extract_muse as M

meta, _ = M.extract_session(sys.argv[2], 1.0)
hh = meta["hook_health"]
n = hh["causes"]["pre_tool_use:def-b9d38e2f"]
assert n["phase"] == {"cold_start": 1, "post_compaction": 2}, n
assert n["kind"] == {"never_loaded": 2, "context_lost": 1}, n
assert n["demands"] == {"golang-engineering": 2, "postgres-rigor": 1}, n
assert n["demand_state"] == {"never_loaded": 2, "reload": 1}, n
assert n["trigger"] == {"edit_file": 3}, n
assert hh["compactions"] == 1, hh
assert hh["events"]["pre_compact:def-1353cac1"] == {"PreCompact": 1}, hh["events"]
PY

# --- 4. Aggregation: where x phase, leading causes, compaction-hook cross-reference ---
python3 -B - "${LIB}" <<'PY' && ok "aggregate explains each guard: subagent cold start, post-compaction, demands, and a failing compaction hook" || no "aggregate explains each guard: subagent cold start, post-compaction, demands, and a failing compaction hook"
import sys
sys.path.insert(0, sys.argv[1])
from debrief_hook_health import aggregate_hook_health

D = 1795651200.0
R = "BLOCKED (auto-hook): <path> governed by project skill(s) not loaded in this context: <skills>"
def sess(parent, blocked, causes, extra=None):
    hh = {"blocked": {"skill-nudge.sh": blocked}, "causes": {"skill-nudge.sh": causes}}
    hh.update(extra or {})
    return {"first_epoch": D, "last_epoch": D, "parent_session": parent, "hook_health": hh}
metas = [
    # 3 subagent sessions blocked on their first steps for a skill they never loaded.
    *[sess("parent-1", 4, {"phase": {"cold_start": 4}, "kind": {"never_loaded": 4}, "demands": {"golang-engineering": 3, "postgres-rigor": 1},
                            "demand_state": {"never_loaded": 4}, "trigger": {"Edit": 3, "Write": 1}, "reason": {R: 4}}) for _ in range(3)],
    # A main session that lost a loaded skill at compaction.
    sess(None, 6, {"phase": {"post_compaction": 5, "mid_session": 1}, "kind": {"context_lost": 5, "never_loaded": 1}, "demands": {"golang-engineering": 6},
                   "demand_state": {"reload": 5, "never_loaded": 1}, "trigger": {"Edit": 6}, "reason": {R: 6}},
         {"compactions": 2, "failed": {"on-compact.sh": 7}, "events": {"on-compact.sh": {"PreCompact": 7}}, "reasons": {"on-compact.sh": {"invalid_output": 7}}}),
    # Old meta without causes: counted as blocks, not explained.
    {"first_epoch": D, "last_epoch": D, "hook_health": {"blocked": {"skill-nudge.sh": 2}}},
]
h = aggregate_hook_health(metas)
rows = {r["hook"]: r for r in h["hooks"]}
row = rows["skill-nudge.sh"]
why = row["why"]
assert row["blocked"] == 20 and why["explained"] == 18, (row["blocked"], why)
assert why["where"] == {"subagent": 12, "main": 6}, why
assert why["phase"] == {"cold_start": 12, "post_compaction": 5, "mid_session": 1}, why
assert why["causes"][0] == {"cause": "subagent_without_skill", "count": 12, "share": 0.67}, why["causes"]
assert why["causes"][1] == {"cause": "context_lost", "count": 5, "share": 0.28}, why["causes"]
assert why["causes"][2] == {"cause": "skill_not_triggered", "count": 1, "share": 0.06}, why["causes"]
assert list(why["demands"].items())[:2] == [("golang-engineering", 15), ("postgres-rigor", 3)], why
assert why["demand_state"] == {"never_loaded": 13, "reload": 5}, why
assert why["trigger"] == {"Edit": 15, "Write": 3}, why
assert list(why["reason"].values()) == [18], why
assert h["compaction"] == {"compactions": 2, "failing_hooks": ["on-compact.sh"]}, h["compaction"]
# Hooks with no blocks carry no explanation.
assert rows["on-compact.sh"]["why"] is None
PY

# --- 5. Report: the explanation and upstream suggestions are written out ---
python3 -B - "${LIB}" <<'PY' && ok "report says why guards fired and suggests the upstream fix for each cause" || no "report says why guards fired and suggests the upstream fix for each cause"
import sys
sys.path.insert(0, sys.argv[1])
from debrief_coaching import build_coaching_playbook
from debrief_hook_health import aggregate_hook_health
from debrief_hook_report import hook_explanations, render_hook_health_card

D = 1795651200.0
R = "BLOCKED (auto-hook): <path> governed by project skill(s) not loaded in this context: <skills>"
def sess(parent, blocked, causes, extra=None, hook="skill-nudge.sh"):
    hh = {"blocked": {hook: blocked}, "causes": {hook: causes}}
    hh.update(extra or {})
    return {"first_epoch": D, "last_epoch": D, "parent_session": parent, "hook_health": hh}
metas = [
    *[sess("p", 4, {"phase": {"cold_start": 4}, "kind": {"never_loaded": 4}, "demands": {"golang-engineering": 3, "postgres-rigor": 1},
                    "demand_state": {"never_loaded": 4}, "trigger": {"Edit": 4}, "reason": {R: 4}}) for _ in range(3)],
    sess(None, 6, {"phase": {"post_compaction": 5, "mid_session": 1}, "kind": {"context_lost": 5, "never_loaded": 1}, "demands": {"golang-engineering": 6},
                   "demand_state": {"reload": 5, "never_loaded": 1}, "trigger": {"Edit": 6}, "reason": {R: 6}},
         {"compactions": 2, "failed": {"on-compact.sh": 7}, "events": {"on-compact.sh": {"PreCompact": 7}}}),
    sess(None, 40, {"phase": {"mid_session": 40}, "kind": {"mid_session": 40}, "trigger": {"git merge-base": 30, "git commit": 10},
                    "reason": {"BLOCKED: Cannot commit/merge directly on 'main'. You are on a protected branch.": 40}}, hook="branch-guard.sh"),
    sess(None, 3, {"phase": {"mid_session": 3}, "kind": {"mid_session": 3}, "trigger": {"Bash": 3}, "reason": {"BLOCKED: tiny": 3}}, hook="rare.sh"),
    sess(None, 12, {"phase": {"mid_session": 12}, "kind": {"skill_demanded": 12}, "demands": {"api-review": 12},
                    "demand_state": {"unknown": 12}, "trigger": {"apply_patch": 12}, "reason": {R: 12}}, hook="codex-nudge.sh"),
]
agg = {"hook_health": aggregate_hook_health(metas), "charts": {}, "meta": {}}
ex = {e["hook"]: e for e in hook_explanations(agg["hook_health"])}
assert "rare.sh" not in ex, ex.keys()          # too few blocks to explain
n = ex["skill-nudge.sh"]
assert "blocked 18 actions" in n["because"] and "67% were subagents that had not loaded the demanded skill when the guard fired" in n["because"], n["because"]
assert "28% demanded a skill that had already been loaded earlier in the session" in n["because"], n["because"]
assert "golang-engineering (15)" in n["because"] and "5 blocks came within 15 tool calls of a compaction" in n["because"], n["because"]
sug = " ".join(n["suggestions"])
assert "brief" in sug and "golang-engineering" in sug, sug
assert "after compaction" in sug and "on-compact.sh" in sug and "failed to run in this window" in sug, sug
# A failed compaction hook is a lead to check, not a stated cause: it may run in another harness.
assert "likely reason" not in sug and "first thing to check" in sug, sug
u = ex["codex-nudge.sh"]
assert "100% demanded a skill, and this harness does not record whether it had been loaded" in u["because"], u["because"]
assert any("api-review" in s and "before this work starts" in s for s in u["suggestions"]), u["suggestions"]
assert not any("never" in s or "compaction" in s for s in u["suggestions"]), u["suggestions"]
b = ex["branch-guard.sh"]
assert "75% of blocks were triggered by `git merge-base`" in b["because"], b["because"]
assert any("matcher" in s and "git merge-base" in s for s in b["suggestions"]), b["suggestions"]
# Sessions extracted without block context still count toward the total the sentence states.
mixed = aggregate_hook_health(metas + [{"first_epoch": D, "last_epoch": D, "hook_health": {"blocked": {"skill-nudge.sh": 2}}}])
mx = {e["hook"]: e for e in hook_explanations(mixed)}["skill-nudge.sh"]
assert "blocked 20 actions (context recorded for 18)" in mx["because"], mx["because"]
# A shell trigger is a best guess, and the suggestion says so.
assert any("appears" in s and "verify" in s.lower() for s in b["suggestions"]), b["suggestions"]
# Trigger shares are of all explained blocks, not of the few top triggers that are kept.
row = {"hook": "g.sh", "blocked": 100, "why": {"explained": 100, "causes": [{"cause": "mid_session", "count": 100, "share": 1.0}],
       "phase": {"mid_session": 100}, "trigger": {"git merge-base": 30, "cat": 10}, "reason": {"BLOCKED: no": 100}}}
part = hook_explanations({}, rows=[row])[0]
assert any("`git merge-base` appears to have triggered 30% of blocks" in s for s in part["suggestions"]), part["suggestions"]
assert "% of blocks were triggered by" not in part["because"], part["because"]
card = render_hook_health_card(agg)
assert "Why the guards fired" in card and "67% were subagents that had not loaded" in card and "&lt;path&gt;" in card, card
cards = build_coaching_playbook(agg, {})["for_agents"]
top = [c for c in cards if c["title"].startswith("Make ") and "fire less" in c["title"]]
assert len(top) == 1 and "branch-guard.sh" in top[0]["title"] and "git merge-base" in top[0]["evidence"], cards
PY

echo ""
echo "hook-causes: ${pass} passed, ${fail} failed"
[ "${fail}" -eq 0 ]
