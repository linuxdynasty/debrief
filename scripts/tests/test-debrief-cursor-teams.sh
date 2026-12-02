#!/usr/bin/env bash
# Hermetic tests for Wave 3:
# - Claude Agent Teams (TeamCreate, teamName, ~/.claude/teams/<team>/config.json, path-traversal guard)
# - AGY swarm (action=="add" default/n/tasks + non-add negative) and run_workflow
# - Auto skill-dir discovery (global harness dirs + repo-local dirs) + strict explicit override
# - Generalized per-harness hook caveats + backward-compatible hooks_summary["agy"]
# - Cursor JSONL transcript extractor + strict _looks_like_cursor() guard + full CLI pipeline
# - hooks/cursor/skill-loaded.sh positive & negative filtering
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
LIB="${ROOT}/scripts/lib"
DEBRIEF="${ROOT}/scripts/debrief.sh"
CURSOR_HOOK="${ROOT}/hooks/cursor/skill-loaded.sh"

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

PASS=0
FAIL=0
ok() { echo "ok - $1"; PASS=$((PASS + 1)); }
no() { echo "FAIL - $1"; FAIL=$((FAIL + 1)); }

# ---------------------------------------------------------------------------
# 1. Claude Agent Teams: TeamCreate, teamName, config.json linkage & traversal safety
# ---------------------------------------------------------------------------
CL_CFG="${work}/claude-cfg"
mkdir -p "${CL_CFG}/projects/proj-team" "${CL_CFG}/teams/alpha-team" "${work}/outside-secret"

cat >"${CL_CFG}/teams/alpha-team/config.json" <<'EOF'
{
  "name": "alpha-team",
  "leadSessionId": "lead-sess-001",
  "members": [
    {"agentId": "lead-a", "role": "lead", "sessionId": "lead-sess-001"},
    {"agentId": "mate-a", "role": "worker", "sessionId": "mate-sess-002"}
  ]
}
EOF
# Decoy config outside teams/ to prove path traversal cannot read it.
cat >"${work}/outside-secret/config.json" <<'EOF'
{"leadSessionId": "leaked-lead-999"}
EOF
# Malformed team config to prove graceful fallback.
mkdir -p "${CL_CFG}/teams/broken-team"
printf '{not valid json' >"${CL_CFG}/teams/broken-team/config.json"

cat >"${CL_CFG}/projects/proj-team/lead-sess-001.jsonl" <<'EOF'
{"type":"user","timestamp":"2026-11-26T10:00:00Z","message":{"role":"user","content":"Coordinate team work"}}
{"type":"assistant","timestamp":"2026-11-26T10:00:05Z","message":{"id":"m1","model":"claude-sonnet-4-5","usage":{"input_tokens":200,"output_tokens":50},"content":[{"type":"tool_use","id":"tc1","name":"TeamCreate","input":{"team_name":"alpha-team"}}]}}
{"type":"user","timestamp":"2026-11-26T10:00:06Z","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"tc1","content":"created"}]}}
EOF

cat >"${CL_CFG}/projects/proj-team/mate-sess-002.jsonl" <<'EOF'
{"type":"user","teamName":"alpha-team","timestamp":"2026-11-26T10:01:00Z","message":{"role":"user","content":"Implement part A"}}
{"type":"assistant","teamName":"alpha-team","timestamp":"2026-11-26T10:01:05Z","message":{"id":"m2","model":"claude-haiku-4-5","usage":{"input_tokens":150,"output_tokens":40},"content":[{"type":"tool_use","id":"r1","name":"Read","input":{"file_path":"/repo/skills/team-skill/SKILL.md"}}]}}
{"type":"user","teamName":"alpha-team","timestamp":"2026-11-26T10:01:06Z","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"r1","content":"ok"}]}}
EOF

cat >"${CL_CFG}/projects/proj-team/traversal-sess.jsonl" <<'EOF'
{"type":"user","teamName":"../../outside-secret","timestamp":"2026-11-26T10:02:00Z","message":{"role":"user","content":"Try traversal"}}
{"type":"assistant","timestamp":"2026-11-26T10:02:05Z","message":{"id":"m3","model":"claude-sonnet-4-5","usage":{"input_tokens":10,"output_tokens":5},"content":[{"type":"text","text":"done"}]}}
EOF

cat >"${CL_CFG}/projects/proj-team/fallback-lead.jsonl" <<'EOF'
{"type":"user","timestamp":"2026-11-26T10:03:00Z","message":{"role":"user","content":"Broken config lead"}}
{"type":"assistant","timestamp":"2026-11-26T10:03:05Z","message":{"id":"m4","model":"claude-sonnet-4-5","usage":{"input_tokens":10,"output_tokens":5},"content":[{"type":"tool_use","id":"tc2","name":"TeamCreate","input":{"name":"broken-team"}}]}}
EOF

cat >"${CL_CFG}/projects/proj-team/fallback-mate.jsonl" <<'EOF'
{"type":"user","team_name":"broken-team","timestamp":"2026-11-26T10:03:30Z","message":{"role":"user","content":"Broken config mate"}}
{"type":"assistant","timestamp":"2026-11-26T10:03:35Z","message":{"id":"m5","model":"claude-haiku-4-5","usage":{"input_tokens":10,"output_tokens":5},"content":[{"type":"text","text":"ok"}]}}
EOF

CLAUDE_CONFIG_DIR="${CL_CFG}" python3 -B - "${LIB}" "${CL_CFG}/projects/proj-team" <<'PY' && ok "Claude Agent Teams: TeamCreate, teamName, config.json topology linkage, and path-traversal safety" || no "Claude Agent Teams"
import os, sys
sys.path.insert(0, sys.argv[1])
from debrief_common import safe_key
from debrief_extract_claude import extract_session
from debrief_topology import build_session_tree, rollup_skills_for_root, skill_load_split

pdir = sys.argv[2]
lead_m, _ = extract_session(os.path.join(pdir, "lead-sess-001.jsonl"), 1795600000.0)
mate_m, _ = extract_session(os.path.join(pdir, "mate-sess-002.jsonl"), 1795600060.0)
trav_m, _ = extract_session(os.path.join(pdir, "traversal-sess.jsonl"), 1795600120.0)
fb_lead, _ = extract_session(os.path.join(pdir, "fallback-lead.jsonl"), 1795600180.0)
fb_mate, _ = extract_session(os.path.join(pdir, "fallback-mate.jsonl"), 1795600210.0)

assert lead_m["team_id"] == "alpha-team", lead_m
assert lead_m["team_lead"] == "lead-sess-001" and lead_m["is_team_lead"] is True, lead_m
assert lead_m["parent_session"] is None, lead_m

assert mate_m["team_id"] == "alpha-team", mate_m
assert mate_m["team_lead"] == "lead-sess-001" and mate_m["is_team_lead"] is False, mate_m
assert mate_m["parent_session"] == "lead-sess-001", mate_m

# Path traversal must NOT read decoy config.json outside teams/
assert trav_m["team_lead"] == "" and trav_m["parent_session"] is None, trav_m

# Malformed config falls back gracefully: TeamCreate marks lead, topology links teammate
assert fb_lead["team_id"] == "broken-team" and fb_lead["is_team_lead"] is True, fb_lead
assert fb_mate["team_id"] == "broken-team" and fb_mate["is_team_lead"] is False, fb_mate

metas = {
    safe_key("claude", m["id"]): m
    for m in (lead_m, mate_m, fb_lead, fb_mate)
}
tree = build_session_tree(metas)
lk = safe_key("claude", "lead-sess-001")
mk = safe_key("claude", "mate-sess-002")
flk = safe_key("claude", "fallback-lead")
fmk = safe_key("claude", "fallback-mate")

assert tree["parent_of"][mk] == lk and mk in tree["children_of"][lk], tree
assert tree["parent_of"][fmk] == flk and fmk in tree["children_of"][flk], tree
assert tree["teams"]["claude:alpha-team"]["lead"] == lk, tree["teams"]
assert tree["teams"]["claude:broken-team"]["lead"] == flk, tree["teams"]

rollup = rollup_skills_for_root(lk, metas, tree=tree)
assert rollup["subagent_skills"] == ["team-skill"], rollup
main_l, sub_l = skill_load_split(metas, tree=tree)
assert main_l["team-skill"] == 0 and sub_l["team-skill"] == 1, (main_l, sub_l)
PY

# ---------------------------------------------------------------------------
# 2. AGY swarm (action=="add" + non-add negative) and run_workflow
# ---------------------------------------------------------------------------
AGY_T="${work}/agy/brain/conv-swarm/.system_generated/logs/transcript.jsonl"
mkdir -p "$(dirname "${AGY_T}")"
cat >"${AGY_T}" <<'EOF'
{"created_at":"2026-11-26T11:00:00Z","type":"USER_INPUT","content":"Run swarm and workflow"}
{"created_at":"2026-11-26T11:00:05Z","type":"PLANNER_RESPONSE","model":"gemini-2.5-pro","input_tokens":500,"output_tokens":100,"tool_calls":[{"name":"run_workflow","args":{"workflow":"release-check","prompt":"verify release"}},{"name":"invoke_subagent","args":{"TypeName":"reviewer","Prompt":"check diff"}},{"name":"swarm","args":{"action":"add","tasks":[{"role":"tester","prompt":"run unit tests"},{"role":"linter","prompt":"run lint"},{"prompt":"check docs"}]}},{"name":"swarm","args":{"action":"\"add\"","tasks":"\"[{\\\"role\\\":\\\"dq-worker\\\",\\\"prompt\\\":\\\"double quoted\\\"},{\\\"prompt\\\":\\\"second\\\"}]\""}},{"name":"swarm","args":{"action":"add","n":4,"role":"worker","prompt":"parallel shard"}},{"name":"swarm","args":{"action":"add","prompt":"single default"}},{"name":"swarm","args":{"action":"add","n":0,"tasks":[]}},{"name":"swarm","args":{"action":"status"}},{"name":"swarm","args":{"action":"models"}},{"name":"swarm","args":{"action":"model"}},{"name":"swarm","args":{"action":"kill"}},{"name":"swarm","args":{"action":"title","title":"rename"}}],"response":"Dispatched."}
EOF

python3 -B - "${LIB}" "${AGY_T}" <<'PY' && ok "AGY extractor: swarm add (tasks/double-quoted/n/default), non-add negative, and run_workflow" || no "AGY swarm/workflow"
import sys
sys.path.insert(0, sys.argv[1])
from debrief_extract_agy import extract_session

meta, dig = extract_session(sys.argv[2], 1795604400.0, {})
# Expected subagents: 3 (tasks) + 2 (double-quoted tasks) + 4 (n=4) + 1 (default) + 1 (n=0/empty tasks -> 1) + 1 (run_workflow) + 1 (invoke_subagent) = 13
# Non-add swarm actions (status/models/model/kill/title) contribute 0.
assert meta["subagents"] == 13, meta["subagents"]
assert meta["max_depth"] == 1, meta["max_depth"]
roles = meta["subagent_roles"]
assert roles["tester"] == 1 and roles["linter"] == 1 and roles["dq-worker"] == 1, roles
assert roles["worker"] == 4, roles
assert roles["swarm"] == 4, roles  # 1 from untyped task + 1 from double-quoted untyped task + 1 default + 1 from n=0/empty tasks
assert roles["release-check"] == 1 and roles["reviewer"] == 1, roles
assert len(dig["subagent_runs"]) > 0, dig["subagent_runs"]
assert any(r["role"] == "release-check" for r in dig["subagent_runs"]), dig["subagent_runs"]
PY

# ---------------------------------------------------------------------------
# 3. Auto skill-dir discovery + strict explicit override (--skills-dir / DEBRIEF_SKILLS_DIRS)
# ---------------------------------------------------------------------------
FAKE_HOME="${work}/fake-home"
FAKE_XDG="${work}/fake-xdg"
REPO_DIR="${work}/my-repo"
OVERRIDE_DIR="${work}/explicit-skills"

mkdir -p \
	"${FAKE_HOME}/.claude/skills/gl-claude" \
	"${FAKE_HOME}/.codex/skills/gl-codex" \
	"${FAKE_XDG}/opencode/skill/gl-opencode" \
	"${FAKE_HOME}/.gemini/config/skills/gl-agy" \
	"${FAKE_HOME}/.agents/skills/gl-muse" \
	"${FAKE_HOME}/.cursor/skills/gl-cursor" \
	"${FAKE_HOME}/.pi/agent/skills/gl-pi" \
	"${FAKE_HOME}/.claude/skills/shared-skill" \
	"${REPO_DIR}/.claude/skills/rp-claude" \
	"${REPO_DIR}/.agents/skills/rp-agents" \
	"${REPO_DIR}/.cursor/skills/rp-cursor" \
	"${REPO_DIR}/skills/rp-root" \
	"${REPO_DIR}/skills/shared-skill" \
	"${OVERRIDE_DIR}/only-explicit"

printf 'claude skill body' >"${FAKE_HOME}/.claude/skills/gl-claude/SKILL.md"
printf 'codex skill body' >"${FAKE_HOME}/.codex/skills/gl-codex/SKILL.md"
printf 'opencode skill body' >"${FAKE_XDG}/opencode/skill/gl-opencode/SKILL.md"
printf 'agy skill body' >"${FAKE_HOME}/.gemini/config/skills/gl-agy/SKILL.md"
printf 'muse skill body' >"${FAKE_HOME}/.agents/skills/gl-muse/SKILL.md"
printf 'cursor skill body' >"${FAKE_HOME}/.cursor/skills/gl-cursor/SKILL.md"
printf 'pi skill body' >"${FAKE_HOME}/.pi/agent/skills/gl-pi/SKILL.md"
printf 'short' >"${FAKE_HOME}/.claude/skills/shared-skill/SKILL.md"
printf 'repo claude skill' >"${REPO_DIR}/.claude/skills/rp-claude/SKILL.md"
printf 'repo agents skill' >"${REPO_DIR}/.agents/skills/rp-agents/SKILL.md"
printf 'repo cursor skill' >"${REPO_DIR}/.cursor/skills/rp-cursor/SKILL.md"
printf 'repo root skill' >"${REPO_DIR}/skills/rp-root/SKILL.md"
printf 'repo overrides global size!!' >"${REPO_DIR}/skills/shared-skill/SKILL.md"
printf 'explicit override only' >"${OVERRIDE_DIR}/only-explicit/SKILL.md"

HOME="${FAKE_HOME}" XDG_CONFIG_HOME="${FAKE_XDG}" DEBRIEF_SKILLS_DIRS="" \
python3 -B - "${LIB}" "${REPO_DIR}" "${OVERRIDE_DIR}" <<'PY' && ok "Auto skill-dir discovery covers all 7 global + 4 repo-local dirs and respects strict overrides" || no "Auto skill-dir discovery"
import os, sys
sys.path.insert(0, sys.argv[1])
from debrief_skill_costs import load_skill_sizes

repo_dir, override_dir = sys.argv[2], sys.argv[3]

# Auto-discovery (no explicit skills_dirs or DEBRIEF_SKILLS_DIRS)
auto = load_skill_sizes(repo_paths=[repo_dir])
for k in (
    "gl-claude", "gl-codex", "gl-opencode", "gl-agy", "gl-muse", "gl-cursor", "gl-pi",
    "rp-claude", "rp-agents", "rp-cursor", "rp-root", "shared-skill",
):
    assert k in auto and auto[k] > 0, (k, auto)
assert "only-explicit" not in auto, auto
# Repo-local overrides global size on collision
assert auto["shared-skill"] == len("repo overrides global size!!"), auto["shared-skill"]

# Explicit skills_dirs strictly overrides auto-discovery (never merges globals or repo)
explicit = load_skill_sizes(skills_dirs=[override_dir], repo_paths=[repo_dir])
assert set(explicit.keys()) == {"only-explicit"}, explicit

# DEBRIEF_SKILLS_DIRS strictly overrides auto-discovery
os.environ["DEBRIEF_SKILLS_DIRS"] = override_dir
env_only = load_skill_sizes(repo_paths=[repo_dir])
assert set(env_only.keys()) == {"only-explicit"}, env_only
PY

# ---------------------------------------------------------------------------
# 4. Generalized per-harness hook caveats + backward-compatible hooks_summary["agy"]
# ---------------------------------------------------------------------------
python3 -B - "${LIB}" <<'PY' && ok "Generalized per-harness hook caveats + backward-compatible hooks_summary['agy']" || no "Per-harness hook caveats"
import sys
sys.path.insert(0, sys.argv[1])
from debrief_hooks import _aggregate_hooks, agy_hook_caveats, harness_hook_caveats

metas = {
    "agy__a1": {"id": "a1", "harness": "agy", "skill_loads": ["s1"]},
    "cursor__c1": {"id": "c1", "harness": "cursor", "skill_loads": ["s1"]},
    "codex__x1": {"id": "x1", "harness": "codex", "skill_loads": ["s1"]},
    "claude__cl1": {"id": "cl1", "harness": "claude", "skill_loads": ["s1"]},
}
events = [
    {"ts": "2026-11-26T10:00:00Z", "session": "cl1", "harness": "claude", "type": "skill-load", "detail": {"skill": "s1"}},
]
_, summary = _aggregate_hooks(events, {"s1": 4}, metas=metas)
assert summary["agy"] == {"sessions": 1, "hook_events": 0, "sessions_with_hook_events": 0}, summary
assert set(summary["by_harness"].keys()) == {"agy", "claude", "codex", "cursor"}, summary["by_harness"]
assert summary["by_harness"]["claude"]["hook_events"] == 1, summary["by_harness"]

cavs = harness_hook_caveats(summary)
assert len(cavs) == 3, cavs
assert any("Antigravity (agy)" in c and "debrief install --harness agy --with-hooks" in c for c in cavs), cavs
assert any("Codex (codex)" in c and "debrief install --harness codex --with-hooks" in c for c in cavs), cavs
assert any("Cursor (cursor)" in c and "debrief install --harness cursor --with-hooks" in c for c in cavs), cavs
assert not any("Claude Code (claude)" in c for c in cavs), cavs

# Legacy agy_hook_caveats stays 100% backward compatible
agy_only = agy_hook_caveats(summary["agy"])
assert len(agy_only) == 1 and "Antigravity (agy)" in agy_only[0], agy_only
assert agy_hook_caveats({"sessions": 1, "hook_events": 2, "sessions_with_hook_events": 1}) == []
PY

# ---------------------------------------------------------------------------
# 5. Cursor JSONL extractor + strict _looks_like_cursor() negative checks
# ---------------------------------------------------------------------------
CUR_PROJ="${work}/cursor-projects"
CUR_DIR="${CUR_PROJ}/my-cursor-app/agent-transcripts"
mkdir -p "${CUR_DIR}"

cat >"${CUR_DIR}/cur-sess-001.jsonl" <<'EOF'
{"role":"user","timestamp":"2026-11-26T12:00:00Z","cwd":"/repo/my-cursor-app","gitBranch":"feat/cursor","message":{"content":[{"type":"text","text":"<user_query>Load skill and implement feature</user_query>"}]}}
{"role":"assistant","timestamp":"2026-11-26T12:00:10Z","model":"claude-sonnet-4-5","usage":{"input_tokens":1000,"output_tokens":200,"cache_read_input_tokens":300,"cache_creation_input_tokens":100},"message":{"content":[{"type":"text","text":"Reading skill now."},{"type":"tool_use","id":"cu1","name":"Read","input":{"path":"/repo/skills/rp-cursor/SKILL.md"}},{"type":"tool_use","id":"cu2","name":"Write","input":{"path":"/repo/skills/not-a-load/SKILL.md"}},{"type":"tool_use","id":"cu3","name":"StrReplace","input":{"path":"/repo/skills/also-not-a-load/SKILL.md"}},{"type":"tool_use","id":"cu4","name":"Shell","input":{"command":"cat /repo/skills/shell-read-sk/SKILL.md && sed -i s/a/b/ /repo/skills/sed-inplace-no/SKILL.md"}},{"type":"tool_use","id":"cu5","name":"Edit","input":{"file_path":"/repo/my-cursor-app/src/app.py"}},{"type":"tool_use","id":"cu6","name":"Task","input":{"subagent_type":"explorer","description":"inspect tests"}}]}}
{"role":"user","timestamp":"2026-11-26T12:00:15Z","message":{"content":[{"type":"tool_result","tool_use_id":"cu1","content":"ok"},{"type":"tool_result","tool_use_id":"cu5","is_error":true,"content":"file not found"}]}}
{"role":"user","timestamp":"2026-11-26T12:01:00Z","message":{"content":[{"type":"text","text":"Why did edit fail? Also push the branch."}]}}
{"role":"assistant","timestamp":"2026-11-26T12:01:10Z","model":"claude-sonnet-4-5","usage":{"input_tokens":800,"output_tokens":150},"message":{"content":[{"type":"tool_use","id":"cu7","name":"Shell","input":{"command":"git commit -m 'fix' && git push origin feat/cursor"}},{"type":"text","text":"Pushed successfully."}]}}
EOF

# Negative fixtures for _looks_like_cursor():
# a) Binary SQLite state.vscdb (and disguised .jsonl copy)
python3 -B - "${CUR_DIR}/state.vscdb" "${CUR_DIR}/fake-sqlite.jsonl" <<'PY'
import sys
hdr = b"SQLite format 3\x00" + b"\x00" * 84
for p in sys.argv[1:]:
    open(p, "wb").write(hdr)
PY
# b) Foreign-harness JSONL files
printf '{"type":"user","message":{"role":"user","content":"claude"}}\n' >"${CUR_DIR}/foreign-claude.jsonl"
printf '{"type":"session_meta","payload":{"id":"cx1"}}\n' >"${CUR_DIR}/foreign-codex.jsonl"
printf '{"type":"USER_INPUT","content":"agy"}\n' >"${CUR_DIR}/foreign-agy.jsonl"
printf '{"record_type":"event","payload_type":"runtime.session"}\n' >"${CUR_DIR}/foreign-muse.jsonl"
printf '{"type":"session","version":3,"id":"pi1"}\n' >"${CUR_DIR}/foreign-pi.jsonl"
printf '{"foo":"bar","baz":123}\n' >"${CUR_DIR}/unrelated.jsonl"

CURSOR_PROJECTS_DIR="${CUR_PROJ}" python3 -B - "${LIB}" "${CUR_DIR}" <<'PY' && ok "Cursor extractor: v9 meta parity, read-only SKILL.md guard, and strict _looks_like_cursor() rejection" || no "Cursor extractor"
import os, sys
sys.path.insert(0, sys.argv[1])
import debrief_extract_cursor as EX

cdir = sys.argv[2]
assert EX.default_roots() == [os.path.dirname(os.path.dirname(cdir))], EX.default_roots()
assert EX._looks_like_cursor(os.path.join(cdir, "cur-sess-001.jsonl")) is True

for bad in (
    "state.vscdb",
    "fake-sqlite.jsonl",
    "foreign-claude.jsonl",
    "foreign-codex.jsonl",
    "foreign-agy.jsonl",
    "foreign-muse.jsonl",
    "foreign-pi.jsonl",
    "unrelated.jsonl",
):
    assert EX._looks_like_cursor(os.path.join(cdir, bad)) is False, f"should reject {bad}"

found = EX.discover(EX.default_roots(), 0)
assert [os.path.basename(p) for p, _ in found] == ["cur-sess-001.jsonl"], found

meta, dig = EX.extract_session(os.path.join(cdir, "cur-sess-001.jsonl"), 1795608070.0)
assert meta["meta_version"] == 13, meta["meta_version"]
assert meta["harness"] == "cursor", meta["harness"]
assert meta["id"] == "cur-sess-001", meta["id"]
assert meta["project"] == "/repo/my-cursor-app", meta["project"]
assert meta["branch"] == "feat/cursor", meta["branch"]
assert meta["prompts"] == 2 and meta["assistant_messages"] == 2, meta
assert meta["skill_loads"] == ["rp-cursor", "shell-read-sk"], meta["skill_loads"]
assert "not-a-load" not in meta["skill_loads"]
assert "also-not-a-load" not in meta["skill_loads"]
assert "sed-inplace-no" not in meta["skill_loads"]
assert meta["errors"] == {"Edit": 1}, meta["errors"]
assert meta["subagents"] == 1 and meta["subagent_roles"] == {"explorer": 1}, meta
assert meta["git_commits"] == 1 and meta["git_pushes"] == 1, meta
assert meta["tokens_in"] == 2200 and meta["tokens_out"] == 350, meta
assert meta["tokens_cache_read"] == 300 and meta["tokens_cache_write"] == 100, meta
assert "rp-cursor" in meta["post_load_attribution"], meta["post_load_attribution"]
# v9 routing fields
assert meta["primary_model"] == "claude-sonnet-4-5", meta["primary_model"]
assert meta["model_tier"] == "standard", meta["model_tier"]
assert meta["task_shape"] == "debugging" and meta["has_side_effects"] is True, meta
assert any(se["kind"] == "git_push" for se in meta["side_effects"]), meta["side_effects"]
assert dig["harness"] == "cursor" and dig["session_id"] == "cur-sess-001", dig
PY

# 5b. Cursor edge cases: top-level rec["text"], role=="tool" msg["is_error"],
#     and per-command turn/tier side-effect verification (fast push before frontier stays unchecked).
CUR_EDGE_DIR="${work}/cursor-edge/proj/agent-transcripts"
mkdir -p "${CUR_EDGE_DIR}"
cat >"${CUR_EDGE_DIR}/cur-fast-before-frontier.jsonl" <<'EOF'
{"role":"user","timestamp":"2026-11-26T13:00:00Z","text":"Push this fix quickly"}
{"role":"assistant","timestamp":"2026-11-26T13:00:05Z","model":"claude-haiku-4-5","usage":{"input_tokens":500,"output_tokens":100},"tool_calls":[{"id":"t1","name":"Shell","arguments":{"command":"git push origin main"}}],"text":"Pushing now."}
{"role":"tool","timestamp":"2026-11-26T13:00:06Z","tool_call_id":"t1","message":{"name":"Shell","is_error":true,"error":"permission denied"}}
{"role":"assistant","timestamp":"2026-11-26T13:00:15Z","model":"claude-opus-4-5","usage":{"input_tokens":200,"output_tokens":50},"text":"Reviewing after the push already happened."}
EOF

cat >"${CUR_EDGE_DIR}/cur-escalated-push.jsonl" <<'EOF'
{"role":"user","timestamp":"2026-11-26T13:10:00Z","text":"Prep on fast, then escalate to frontier to push"}
{"role":"assistant","timestamp":"2026-11-26T13:10:05Z","model":"claude-haiku-4-5","usage":{"input_tokens":500,"output_tokens":100},"text":"Prepared diff."}
{"role":"assistant","timestamp":"2026-11-26T13:10:10Z","model":"claude-opus-4-5","usage":{"input_tokens":200,"output_tokens":50},"tool_calls":[{"id":"t2","name":"Shell","arguments":{"command":"git push origin main"}}],"text":"Pushed on frontier tier."}
EOF

python3 -B - "${LIB}" "${CUR_EDGE_DIR}" <<'PY' && ok "Cursor edge cases: rec['text'], role=='tool' msg['is_error'], and turn-bound side-effect tier check" || no "Cursor edge cases"
import os, sys
sys.path.insert(0, sys.argv[1])
import debrief_extract_cursor as EX

edir = sys.argv[2]
p_un = os.path.join(edir, "cur-fast-before-frontier.jsonl")
p_ck = os.path.join(edir, "cur-escalated-push.jsonl")
assert EX._looks_like_cursor(p_un) is True
assert EX._looks_like_cursor(p_ck) is True

m_un, d_un = EX.extract_session(p_un, 1795611615.0)
assert m_un["prompts"] == 1 and d_un["user_prompts"] == ["Push this fix quickly"], (m_un["prompts"], d_un["user_prompts"])
assert m_un["errors"] == {"Shell": 1}, m_un["errors"]
assert m_un["error_categories"].get("Permission/Sandbox") == 1, m_un["error_categories"]
assert any(se["kind"] == "git_push" and se.get("tier") == "fast" and se.get("turn") == 1 for se in m_un["side_effects"]), m_un["side_effects"]
assert m_un["checked_by_stronger_tier"] is False, m_un

m_ck, _ = EX.extract_session(p_ck, 1795612210.0)
assert m_ck["model_tier"] == "fast", m_ck["model_tier"]
assert any(se["kind"] == "git_push" and se.get("tier") == "frontier" and se.get("turn") == 2 for se in m_ck["side_effects"]), m_ck["side_effects"]
assert m_ck["checked_by_stronger_tier"] is True, m_ck
PY

# 5c. Cursor embedded <timestamp> tags (no top-level timestamps)
cat >"${CUR_EDGE_DIR}/cur-embedded-ts.jsonl" <<'EOF'
{"role":"user","message":{"content":[{"type":"text","text":"<timestamp>2026-11-26T14:00:00Z</timestamp>\n<user_query>Fix embedded timestamp parsing</user_query>"}]}}
{"role":"assistant","model":"claude-sonnet-4-5","usage":{"input_tokens":300,"output_tokens":80},"message":{"content":[{"type":"text","text":"<timestamp>2026-11-26T14:00:30Z</timestamp> Working on the fix."}]}}
{"role":"user","message":{"content":[{"type":"text","text":"<TIMESTAMP>2026-11-26T14:02:00Z</TIMESTAMP> Looks great, run tests"}]}}
{"role":"assistant","model":"claude-sonnet-4-5","usage":{"input_tokens":200,"output_tokens":60},"message":{"content":[{"type":"text","text":"All tests pass."}]}}
EOF

python3 -B - "${LIB}" "${CUR_EDGE_DIR}/cur-embedded-ts.jsonl" <<'PY' && ok "Cursor embedded <timestamp> tags populate timestamps, duration, hours, gaps, and strip boilerplate" || no "Cursor embedded <timestamp>"
import sys
sys.path.insert(0, sys.argv[1])
import debrief_extract_cursor as EX

meta, dig = EX.extract_session(sys.argv[2], 1795615320.0)
assert meta["first_ts"] == "2026-11-26T14:00:00+00:00", meta["first_ts"]
assert meta["last_ts"] == "2026-11-26T14:02:00+00:00", meta["last_ts"]
assert meta["duration_minutes"] == 2.0, meta["duration_minutes"]
assert meta["message_hours"] == {"14": 2}, meta["message_hours"]
assert meta["response_gaps"] == [90.0], meta["response_gaps"]
assert dig["user_prompts"] == ["Fix embedded timestamp parsing", "Looks great, run tests"], dig["user_prompts"]
assert all("<timestamp" not in p.lower() for p in dig["user_prompts"]), dig["user_prompts"]
PY

# ---------------------------------------------------------------------------
# 6. Full CLI pipeline: prepare -> sessions -> aggregate -> render for Cursor
# ---------------------------------------------------------------------------
CLI_CACHE="${work}/cli-cache"
CLI_REPORTS="${work}/cli-reports"
CLI_DATA="${work}/cli-data"
mkdir -p "${CLI_CACHE}" "${CLI_REPORTS}" "${CLI_DATA}"

HOME="${FAKE_HOME}" XDG_CONFIG_HOME="${FAKE_XDG}" DEBRIEF_DATA_DIR="${CLI_DATA}" \
	CURSOR_PROJECTS_DIR="${CUR_PROJ}" \
	bash "${DEBRIEF}" prepare --harness cursor --all-time --cache-dir "${CLI_CACHE}" >/dev/null

sess_json="$(HOME="${FAKE_HOME}" XDG_CONFIG_HOME="${FAKE_XDG}" DEBRIEF_DATA_DIR="${CLI_DATA}" \
	CURSOR_PROJECTS_DIR="${CUR_PROJ}" \
	bash "${DEBRIEF}" sessions --harness cursor --all-time --cache-dir "${CLI_CACHE}" --json)"

HOME="${FAKE_HOME}" XDG_CONFIG_HOME="${FAKE_XDG}" DEBRIEF_DATA_DIR="${CLI_DATA}" \
	CURSOR_PROJECTS_DIR="${CUR_PROJ}" \
	bash "${DEBRIEF}" aggregate --harness cursor --all-time --cache-dir "${CLI_CACHE}" \
	--repo "${REPO_DIR}" --out "${work}/cursor-agg.json" >/dev/null

cat >"${work}/cursor-syn.json" <<'EOF'
{
  "headline": "Cursor session debrief",
  "at_a_glance": {"whats_working": "Cursor transcripts mined cleanly.", "whats_hindering": "None.", "quick_wins": "Install cursor hooks.", "ambitious_workflows": "Multi-agent."},
  "narrative": "Cursor end-to-end verification.",
  "recommendations": []
}
EOF

render_out="$(HOME="${FAKE_HOME}" DEBRIEF_DATA_DIR="${CLI_DATA}" \
	bash "${DEBRIEF}" render --aggregate "${work}/cursor-agg.json" --synthesis "${work}/cursor-syn.json" --out "${CLI_REPORTS}/cursor.html" --no-snapshot --json)"

python3 -B - "${sess_json}" "${work}/cursor-agg.json" "${CLI_REPORTS}/cursor.html" "${render_out}" <<'PY' && ok "Full CLI prepare -> sessions -> aggregate -> render works end-to-end for Cursor" || no "Cursor CLI pipeline"
import json, os, sys
sess = json.loads(sys.argv[1])
agg = json.loads(open(sys.argv[2]).read())
html = open(sys.argv[3]).read()
ren = json.loads(sys.argv[4])

assert len(sess["sessions"]) == 1 and sess["sessions"][0]["harness"] == "cursor", sess
assert agg["by_harness"]["cursor"]["sessions"] == 1, agg["by_harness"]
# Auto-discovered repo-local .cursor/skills/rp-cursor/SKILL.md gave context tax > 0
rp_row = next(r for r in agg["skill_table"] if r["skill"] == "rp-cursor")
assert rp_row["estimated_context_tax_tokens"] > 0, rp_row
# Generalized caveat present because no cursor hook events were logged
assert any("Cursor (cursor)" in c and "--harness cursor --with-hooks" in c for c in agg["not_tracked"]), agg["not_tracked"]
assert os.path.isfile(ren["report"]) and "Cursor (cursor)" in html
PY

# ---------------------------------------------------------------------------
# 7. hooks/cursor/skill-loaded.sh positive + negative tests
# ---------------------------------------------------------------------------
CUR_HOOK_DATA="${work}/cursor-hook-data"
mkdir -p "${CUR_HOOK_DATA}"

# Positive: Read SKILL.md
printf '{"hook_event_name":"postToolUse","conversation_id":"cur-conv 001/abc","tool_name":"Read","tool_input":{"path":"/repo/skills/cur-read-sk/SKILL.md"}}' |
	DEBRIEF_DATA_DIR="${CUR_HOOK_DATA}" bash "${CURSOR_HOOK}"
# Positive: Shell cat SKILL.md
printf '{"hook_event_name":"postToolUse","session_id":"cur-conv-002","tool_name":"Shell","tool_input":{"command":"head -n 20 ~/.cursor/skills/cur-shell-sk/SKILL.md"}}' |
	DEBRIEF_DATA_DIR="${CUR_HOOK_DATA}" bash "${CURSOR_HOOK}"
# Negative: Read non-SKILL.md
printf '{"hook_event_name":"postToolUse","conversation_id":"cur-conv-003","tool_name":"Read","tool_input":{"path":"/repo/README.md"}}' |
	DEBRIEF_DATA_DIR="${CUR_HOOK_DATA}" bash "${CURSOR_HOOK}"
# Negative: Write/Edit/StrReplace on SKILL.md
printf '{"hook_event_name":"postToolUse","conversation_id":"cur-conv-004","tool_name":"Write","tool_input":{"path":"/repo/skills/no-write/SKILL.md"}}' |
	DEBRIEF_DATA_DIR="${CUR_HOOK_DATA}" bash "${CURSOR_HOOK}"
printf '{"hook_event_name":"postToolUse","conversation_id":"cur-conv-005","tool_name":"StrReplace","tool_input":{"path":"/repo/skills/no-edit/SKILL.md"}}' |
	DEBRIEF_DATA_DIR="${CUR_HOOK_DATA}" bash "${CURSOR_HOOK}"
# Negative: Shell sed -i and redirect write to SKILL.md
printf '{"hook_event_name":"postToolUse","conversation_id":"cur-conv-006","tool_name":"Shell","tool_input":{"command":"sed -i s/x/y/ /repo/skills/no-sedi/SKILL.md && echo hi >> /repo/skills/no-redir/SKILL.md"}}' |
	DEBRIEF_DATA_DIR="${CUR_HOOK_DATA}" bash "${CURSOR_HOOK}"
# Negative: malformed JSON
printf '{bad json' | DEBRIEF_DATA_DIR="${CUR_HOOK_DATA}" bash "${CURSOR_HOOK}"

python3 -B - "${CUR_HOOK_DATA}/skills-usage.jsonl" <<'PY' && ok "hooks/cursor/skill-loaded.sh positive reads vs negative writes/non-SKILL.md/malformed JSON" || no "Cursor hook script"
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
assert len(rows) == 2, rows
assert [r["detail"]["skill"] for r in rows] == ["cur-read-sk", "cur-shell-sk"], rows
assert all(r["harness"] == "cursor" and r["type"] == "skill-load" for r in rows), rows
assert rows[0]["session"] == "cur-conv-001", rows[0]
assert rows[1]["session"] == "cur-conv-002", rows[1]
PY

echo "PASS test-debrief-cursor-teams: ${PASS} passed, ${FAIL} failed"
[ "${FAIL}" -eq 0 ]
