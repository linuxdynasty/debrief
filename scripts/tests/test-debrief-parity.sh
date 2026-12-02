#!/usr/bin/env bash
# scripts/tests/test-debrief-parity.sh — Wave 1 behavioral test suite for
# shared session topology (debrief_topology.py) and Phase 1 harness parity
# across Claude Code, Codex, Antigravity, Muse, OpenCode, and Pi.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
LIB="${ROOT}/scripts/lib"
HOOKS="${ROOT}/hooks"
DEBRIEF="${ROOT}/scripts/debrief.sh"
CLI="${ROOT}/bin/debrief.mjs"

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

export HOME="${WORK}/home"
export XDG_DATA_HOME="${WORK}/xdg-data"
export XDG_CONFIG_HOME="${WORK}/xdg-config"
mkdir -p "${HOME}" "${XDG_DATA_HOME}" "${XDG_CONFIG_HOME}"
unset DEBRIEF_TELEMETRY_OFF DEBRIEF_HARNESS KIT_HARNESS DEBRIEF_DATA_DIR DEBRIEF_APP_NAME DEBRIEF_ALIASES_FILE

PASS=0
ok() {
	PASS=$((PASS + 1))
	printf 'ok - %s\n' "$1"
}

# 1. Shared topology: symmetric parent/child, transitive descendants, team_id,
#    cycle guards, deduplication, and zero mutation / zero token double-counting.
python3 -B - "${LIB}" <<'PY'
import copy
import sys

sys.path.insert(0, sys.argv[1])
from debrief_skill_costs import attribute_skill_costs
from debrief_topology import build_session_tree, rollup_skills_for_root, skill_load_split

metas = {
    # Root linked via child_sessions + child linked via parent_session + transitive grandchild
    "claude__root1": {
        "id": "root1", "harness": "claude", "first_epoch": 100,
        "skill_loads": ["main-skill"], "child_sessions": ["child1"],
        "tokens_in": 1000, "tokens_out": 200, "errors": {},
    },
    "claude__child1": {
        "id": "child1", "harness": "claude", "first_epoch": 110,
        "parent_session": "root1", "skill_loads": ["sub-skill-a"],
        "tokens_in": 500, "tokens_out": 100, "errors": {},
    },
    "claude__grand1": {
        "id": "grand1", "harness": "claude", "first_epoch": 120,
        "parent_session": "child1", "skill_loads": ["sub-skill-b"],
        "tokens_in": 300, "tokens_out": 50, "errors": {},
    },
    # Team linkage: lead + two teammates sharing team_id (one with parent_session, one without)
    "claude__lead1": {
        "id": "lead1", "harness": "claude", "first_epoch": 200,
        "team_id": "team-alpha", "skill_loads": [],
        "tokens_in": 400, "tokens_out": 80, "errors": {},
    },
    "claude__mate1": {
        "id": "mate1", "harness": "claude", "first_epoch": 210,
        "team_id": "team-alpha", "parent_session": "lead1", "skill_loads": ["team-skill-1"],
        "tokens_in": 250, "tokens_out": 50, "errors": {},
    },
    "claude__mate2": {
        "id": "mate2", "harness": "claude", "first_epoch": 220,
        "team_id": "team-alpha", "skill_loads": ["team-skill-2"],
        "tokens_in": 250, "tokens_out": 50, "errors": {},
    },
    # 2-node cycle A <-> B and 3-node cycle X -> Y -> Z -> X
    "codex__cycA": {
        "id": "cycA", "harness": "codex", "first_epoch": 300,
        "parent_session": "cycB", "skill_loads": ["cyc-skill"],
        "tokens_in": 100, "tokens_out": 20, "errors": {},
    },
    "codex__cycB": {
        "id": "cycB", "harness": "codex", "first_epoch": 310,
        "parent_session": "cycA", "skill_loads": [],
        "tokens_in": 100, "tokens_out": 20, "errors": {},
    },
    "codex__cycX": {
        "id": "cycX", "harness": "codex", "first_epoch": 400,
        "parent_session": "cycZ", "skill_loads": [],
        "tokens_in": 50, "tokens_out": 10, "errors": {},
    },
    "codex__cycY": {
        "id": "cycY", "harness": "codex", "first_epoch": 410,
        "parent_session": "cycX", "skill_loads": [],
        "tokens_in": 50, "tokens_out": 10, "errors": {},
    },
    "codex__cycZ": {
        "id": "cycZ", "harness": "codex", "first_epoch": 420,
        "parent_session": "cycY", "skill_loads": [],
        "tokens_in": 50, "tokens_out": 10, "errors": {},
    },
}
snapshot = copy.deepcopy(metas)

tree = build_session_tree(metas)
assert metas == snapshot, "build_session_tree mutated metas!"

# Transitive descendants & deduplication
assert tree["descendants_of"]["claude__root1"] == ["claude__child1", "claude__grand1"], tree["descendants_of"]
assert tree["root_of"]["claude__grand1"] == "claude__root1"

# Team linkage resolved symmetrically without cycles
assert tree["parent_of"]["claude__mate1"] == "claude__lead1"
assert tree["parent_of"]["claude__mate2"] == "claude__lead1"
assert set(tree["descendants_of"]["claude__lead1"]) == {"claude__mate1", "claude__mate2"}
assert "claude__lead1" in tree["roots"]

# Cycle guards keep deterministic roots and never drop all nodes into children
assert "codex__cycA" in tree["roots"] and tree["parent_of"]["codex__cycB"] == "codex__cycA"
assert "codex__cycX" in tree["roots"]
assert set(tree["descendants_of"]["codex__cycX"]) == {"codex__cycY", "codex__cycZ"}

# Rollup skills without mutating parent metas
r_root = rollup_skills_for_root("claude__root1", metas, tree=tree)
assert r_root["main_skills"] == ["main-skill"]
assert r_root["subagent_skills"] == ["sub-skill-a", "sub-skill-b"]
assert r_root["all_skills"] == ["main-skill", "sub-skill-a", "sub-skill-b"]
assert r_root["child_count"] == 2
assert metas == snapshot, "rollup_skills_for_root mutated metas!"

r_lead = rollup_skills_for_root("claude__lead1", metas, tree=tree)
assert r_lead["main_skills"] == []
assert r_lead["subagent_skills"] == ["team-skill-1", "team-skill-2"]
assert r_lead["child_count"] == 2

# Zero token double-counting in debrief_skill_costs.py
sc = attribute_skill_costs(metas.values())
attr_in = sum(r["attributed_tokens_in"] for r in sc["per_skill"])
attr_out = sum(r["attributed_tokens_out"] for r in sc["per_skill"])
assert abs((attr_in + sc["unattributed"]["tokens_in"]) - sc["totals"]["tokens_in"]) < 0.01, sc
assert abs((attr_out + sc["unattributed"]["tokens_out"]) - sc["totals"]["tokens_out"]) < 0.01, sc
by_sk = {r["skill"]: r for r in sc["per_skill"]}
assert by_sk["main-skill"]["attributed_tokens_in"] == 1000.0
assert by_sk["sub-skill-a"]["attributed_tokens_in"] == 500.0
assert by_sk["sub-skill-b"]["attributed_tokens_in"] == 300.0
assert by_sk["team-skill-1"]["attributed_tokens_in"] == 250.0

# main_loads + subagent_loads == mined_skills for every skill
main_l, sub_l = skill_load_split(metas, tree=tree)
for sk, total in sc["mined_skills"].items():
    assert main_l[sk] + sub_l[sk] == total, (sk, main_l[sk], sub_l[sk], total)
assert main_l["main-skill"] == 1 and sub_l["main-skill"] == 0
assert main_l["sub-skill-a"] == 0 and sub_l["sub-skill-a"] == 1
assert main_l["team-skill-1"] == 0 and sub_l["team-skill-1"] == 1
PY
ok "symmetric topology, team_id, cycle safety, zero mutation, and zero token double-counting"

# 2. End-to-end prepare/sessions/aggregate/render for non-Muse harness with
#    subagent-only skills, main+subagent skills, Stage 2 digest subagent_skills,
#    skill_table main_loads/subagent_loads, and Session Deep-Dive banner.
CLAUDE_DIR="${WORK}/claude-top/proj-top"
mkdir -p "${CLAUDE_DIR}/parent-subonly/subagents" "${CLAUDE_DIR}/parent-mixed/subagents"
cat >"${CLAUDE_DIR}/parent-subonly.jsonl" <<'EOF'
{"type":"user","gitBranch":"feat/parity-branch","message":{"role":"user","content":[{"type":"text","text":"Run delegated audit"}]},"timestamp":"2026-11-25T10:00:00Z","sessionId":"parent-subonly"}
{"type":"assistant","message":{"role":"assistant","usage":{"input_tokens":500,"output_tokens":100},"content":[{"type":"tool_use","id":"a1","name":"Agent","input":{"subagent_type":"auditor","description":"Run skill in subagent"}}]},"timestamp":"2026-11-25T10:00:05Z","sessionId":"parent-subonly"}
{"type":"user","message":{"role":"user","content":[{"type":"text","text":"Thanks"}]},"timestamp":"2026-11-25T10:00:25Z","sessionId":"parent-subonly"}
EOF
cat >"${CLAUDE_DIR}/parent-subonly/subagents/agent-sub1.jsonl" <<'EOF'
{"type":"assistant","message":{"role":"assistant","usage":{"input_tokens":300,"output_tokens":50},"content":[{"type":"tool_use","id":"r1","name":"Read","input":{"file_path":"/repo/skills/postgres-rigor/SKILL.md"}}]},"timestamp":"2026-11-25T10:00:10Z","sessionId":"parent-subonly"}
{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"r1","is_error":false,"content":"skill content"}]},"timestamp":"2026-11-25T10:00:11Z","sessionId":"parent-subonly"}
{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"Audit done."}]},"timestamp":"2026-11-25T10:00:15Z","sessionId":"parent-subonly"}
EOF
cat >"${CLAUDE_DIR}/parent-mixed.jsonl" <<'EOF'
{"type":"user","gitBranch":"main","message":{"role":"user","content":[{"type":"text","text":"Check release"}]},"timestamp":"2026-11-25T11:00:00Z","sessionId":"parent-mixed"}
{"type":"assistant","message":{"role":"assistant","usage":{"input_tokens":400,"output_tokens":80},"content":[{"type":"tool_use","id":"s1","name":"Skill","input":{"skill":"code-review"}},{"type":"tool_use","id":"t1","name":"Task","input":{"subagent_type":"legacy-worker","description":"Check tests"}}]},"timestamp":"2026-11-25T11:00:05Z","sessionId":"parent-mixed"}
{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"s1","is_error":false,"content":"ok"}]},"timestamp":"2026-11-25T11:00:06Z","sessionId":"parent-mixed"}
{"type":"user","message":{"role":"user","content":[{"type":"text","text":"Looks good"}]},"timestamp":"2026-11-25T11:00:20Z","sessionId":"parent-mixed"}
EOF
cat >"${CLAUDE_DIR}/parent-mixed/subagents/agent-sub2.jsonl" <<'EOF'
{"type":"assistant","message":{"role":"assistant","usage":{"input_tokens":200,"output_tokens":40},"content":[{"type":"tool_use","id":"r2","name":"Read","input":{"file_path":"/repo/skills/code-review/SKILL.md"}}]},"timestamp":"2026-11-25T11:00:10Z","sessionId":"parent-mixed"}
{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"r2","is_error":false,"content":"ok"}]},"timestamp":"2026-11-25T11:00:11Z","sessionId":"parent-mixed"}
EOF

CACHE_TOP="${WORK}/cache-top"
BATCH_TOP="${WORK}/batch-top"
PREP_TOP="${WORK}/prep-top.json"
SESS_TOP="${WORK}/sess-top.json"
AGG_ALL="${WORK}/agg-all.json"
AGG_ONE="${WORK}/agg-one.json"
AGG_MIX="${WORK}/agg-mix.json"
SYN_TOP="${WORK}/syn-top.json"
printf '{"at_a_glance":{"working":"ok"}}\n' >"${SYN_TOP}"

bash "${DEBRIEF}" prepare --all-time --harness claude --no-claude-import \
	--cache-dir "${CACHE_TOP}" --out-dir "${BATCH_TOP}" \
	--transcript-root "${WORK}/claude-top" >"${PREP_TOP}"

bash "${DEBRIEF}" sessions --all-time --harness claude --json \
	--cache-dir "${CACHE_TOP}" --transcript-root "${WORK}/claude-top" >"${SESS_TOP}"

bash "${DEBRIEF}" aggregate --all-time --harness claude \
	--cache-dir "${CACHE_TOP}" --log "${WORK}/no-log.jsonl" --out "${AGG_ALL}" >/dev/null

bash "${DEBRIEF}" aggregate --session parent-subonly --harness claude \
	--cache-dir "${CACHE_TOP}" --log "${WORK}/no-log.jsonl" --out "${AGG_ONE}" >/dev/null

bash "${DEBRIEF}" aggregate --session parent-mixed --harness claude \
	--cache-dir "${CACHE_TOP}" --log "${WORK}/no-log.jsonl" --out "${AGG_MIX}" >/dev/null

HTML_ALL="${WORK}/all.html"
HTML_ONE="${WORK}/one.html"
HTML_MIX="${WORK}/mix.html"
bash "${DEBRIEF}" render --aggregate "${AGG_ALL}" --synthesis "${SYN_TOP}" --out "${HTML_ALL}" --no-snapshot >/dev/null
bash "${DEBRIEF}" render --aggregate "${AGG_ONE}" --synthesis "${SYN_TOP}" --out "${HTML_ONE}" --no-snapshot >/dev/null
bash "${DEBRIEF}" render --aggregate "${AGG_MIX}" --synthesis "${SYN_TOP}" --out "${HTML_MIX}" --no-snapshot >/dev/null

python3 -B - "${PREP_TOP}" "${SESS_TOP}" "${AGG_ALL}" "${AGG_ONE}" "${HTML_ALL}" "${HTML_ONE}" "${HTML_MIX}" <<'PY'
import json, sys

prep = json.load(open(sys.argv[1]))
sess = json.load(open(sys.argv[2]))
agg_all = json.load(open(sys.argv[3]))
agg_one = json.load(open(sys.argv[4]))
html_all = open(sys.argv[5], encoding="utf-8").read()
html_one = open(sys.argv[6], encoding="utf-8").read()
html_mix = open(sys.argv[7], encoding="utf-8").read()

# Stage 2 parent digests carry subagent_skills and per-child skills
digests = {d["session_id"]: d for bf in prep["batch_files"] for d in json.load(open(bf))["digests"]}
d_sub = digests["parent-subonly"]
assert d_sub["rolled_up_children"] == 1, d_sub
assert d_sub["subagent_skills"] == ["postgres-rigor"], d_sub
assert d_sub["child_summaries"][0]["skills"] == ["postgres-rigor"], d_sub["child_summaries"]
assert d_sub["branch"] == "feat/parity-branch", d_sub

# debrief sessions reports accurate child_count and subagent_skills for non-Muse harnesses
by_sid = {r["session_id"]: r for r in sess["sessions"]}
assert by_sid["parent-subonly"]["child_count"] == 1, by_sid["parent-subonly"]
assert by_sid["parent-subonly"]["skills"] == [], by_sid["parent-subonly"]
assert by_sid["parent-subonly"]["subagent_skills"] == ["postgres-rigor"], by_sid["parent-subonly"]
assert by_sid["parent-subonly"]["all_skills"] == ["postgres-rigor"], by_sid["parent-subonly"]
assert by_sid["parent-mixed"]["child_count"] == 1, by_sid["parent-mixed"]
assert by_sid["parent-mixed"]["skills"] == ["code-review"], by_sid["parent-mixed"]
assert by_sid["parent-mixed"]["subagent_skills"] == ["code-review"], by_sid["parent-mixed"]

# Aggregate skill_table satisfies main_loads + subagent_loads == mined_loads
for row in agg_all["skill_table"]:
    assert row["main_loads"] + row["subagent_loads"] == row["mined_loads"], row
by_sk = {r["skill"]: r for r in agg_all["skill_table"]}
assert by_sk["postgres-rigor"]["main_loads"] == 0 and by_sk["postgres-rigor"]["subagent_loads"] == 1, by_sk
assert by_sk["code-review"]["main_loads"] == 1 and by_sk["code-review"]["subagent_loads"] == 1, by_sk

# Rendered scorecard shows main / sub split
assert "(0 main / 1 sub)" in html_all, "missing subagent-only split in rendered skill table"
assert "(1 main / 1 sub)" in html_all, "missing mixed main/sub split in rendered skill table"

# Single-session deep-dive banner shows accurate subagent count and NEVER says 'Skills: none' when subagent loaded skills
assert agg_one["sessions_detail"][0]["child_count"] == 1
assert "1 subagents" in html_one
assert "Skills:</strong> none" not in html_one, "subagent-only session wrongly rendered Skills: none!"
assert "subagents: postgres-rigor" in html_one

# Mixed main + subagent deep-dive banner shows both
assert "main: code-review" in html_mix and "subagents: code-review" in html_mix
PY
ok "Stage 2 digest subagent_skills, sessions child_count, skill_table main/sub split, and deep-dive banner"

# 3. Claude Code extractor parity: Read SKILL.md (+ negative), Base directory,
#    <command-name> non-builtin (+ builtin negative + excluded from prompts),
#    legacy Task alongside Agent, gitBranch.
CLAUDE_PARITY="${WORK}/claude-parity.jsonl"
cat >"${CLAUDE_PARITY}" <<'EOF'
{"type":"user","gitBranch":"feat/wave1-branch","message":{"role":"user","content":[{"type":"text","text":"Please audit this module"}]},"timestamp":"2026-11-25T12:00:00Z"}
{"type":"user","message":{"role":"user","content":[{"type":"text","text":"Base directory for this skill: /Users/dev/.claude/skills/alpha-injected"},{"type":"text","text":"Follow-up block text that must not bleed onto path"}]},"timestamp":"2026-11-25T12:00:01Z"}
{"type":"user","message":{"role":"user","content":[{"type":"text","text":"<command-name>/beta-slash</command-name>"}]},"timestamp":"2026-11-25T12:00:02Z"}
{"type":"user","message":{"role":"user","content":[{"type":"text","text":"<command-name>/my-plugin:gamma-plugin</command-name>"}]},"timestamp":"2026-11-25T12:00:03Z"}
{"type":"user","message":{"role":"user","content":[{"type":"text","text":"<command-name>/compact</command-name>"}]},"timestamp":"2026-11-25T12:00:04Z"}
{"type":"user","message":{"role":"user","content":[{"type":"text","text":"<command-name>/clear</command-name>"}]},"timestamp":"2026-11-25T12:00:05Z"}
{"type":"user","message":{"role":"user","content":[{"type":"text","text":"<command-name>/review</command-name>"}]},"timestamp":"2026-11-25T12:00:06Z"}
{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"u1","name":"Read","input":{"file_path":"/repo/skills/delta-read/SKILL.md"}},{"type":"tool_use","id":"u2","name":"Read","input":{"file_path":"/repo/src/normal.py"}},{"type":"tool_use","id":"u3","name":"Edit","input":{"file_path":"/repo/skills/no-edit/SKILL.md"}},{"type":"tool_use","id":"u4","name":"Write","input":{"file_path":"/repo/skills/no-write/SKILL.md"}},{"type":"tool_use","id":"u5","name":"MultiEdit","input":{"file_path":"/repo/skills/no-multi/SKILL.md"}},{"type":"tool_use","id":"u6","name":"Read","input":{"file_path":"/repo/skills/SKILL.md"}},{"type":"tool_use","id":"u7","name":"Task","input":{"subagent_type":"explorer","description":"Inspect logs"}},{"type":"tool_use","id":"u8","name":"Agent","input":{"subagent_type":"reviewer","description":"Review diff"}}]},"timestamp":"2026-11-25T12:00:10Z"}
{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"u1","is_error":false,"content":"skill text"},{"type":"tool_result","tool_use_id":"u2","is_error":false,"content":"code"}]},"timestamp":"2026-11-25T12:00:11Z"}
EOF
python3 -B - "${LIB}" "${CLAUDE_PARITY}" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
from debrief_extract_claude import extract_session

meta, dig = extract_session(sys.argv[2], 1795500000.0)
assert meta["branch"] == "feat/wave1-branch", meta["branch"]
assert meta["prompts"] == 1, f"boilerplate/commands leaked into prompts: {meta['prompts']} {dig['user_prompts']}"
assert dig["user_prompts"] == ["Please audit this module"], dig["user_prompts"]
assert meta["skill_loads"] == ["alpha-injected", "beta-slash", "delta-read", "gamma-plugin"], meta["skill_loads"]
for neg in ("compact", "clear", "review", "no-edit", "no-write", "no-multi", "skills"):
    assert neg not in meta["skill_loads"], (neg, meta["skill_loads"])
assert meta["subagents"] == 2, meta["subagents"]
assert meta["subagent_roles"] == {"explorer": 1, "reviewer": 1}, meta["subagent_roles"]
assert len(dig["subagent_runs"]) == 2, dig["subagent_runs"]
PY
ok "Claude Code extractor: Read SKILL.md, Base directory, non-builtin commands, Task+Agent, gitBranch"

# 4. Claude Code hooks: Skill|Read matcher in hooks/hooks.json & installer.mjs,
#    and hooks/skill-loaded.sh positive + negative filtering.
HOOK_LOG="${XDG_DATA_HOME}/debrief/skills-usage.jsonl"
rm -f "${HOOK_LOG}"
python3 -B - "${ROOT}" <<'PY'
import json, os, sys
root = sys.argv[1]
hj = json.load(open(os.path.join(root, "hooks", "hooks.json")))
assert hj["hooks"]["PostToolUse"][0]["matcher"] == "Skill|Read", hj
PY
mkdir -p "${HOME}/.claude"
node "${CLI}" install --harness claude --with-hooks --copy >/dev/null
python3 -B - "${HOME}/.claude/settings.json" <<'PY'
import json, sys
s = json.load(open(sys.argv[1]))
matchers = [e.get("matcher") for e in s["hooks"]["PostToolUse"]]
assert "Skill|Read" in matchers, s["hooks"]["PostToolUse"]
PY

# Positive: Skill tool logs skill-load (and strips plugin prefix)
printf '{"hook_event_name":"PostToolUse","tool_name":"Skill","session_id":"clskill00001","tool_input":{"skill":"kit:postgres-rigor"}}' |
	bash "${HOOKS}/skill-loaded.sh"
# Positive: Read on SKILL.md logs skill-load (and sanitizes whitespace in session_id)
printf '%s' '{"hook_event_name":"PostToolUse","tool_name":"Read","session_id":"cl\tread0001","tool_input":{"file_path":"/repo/skills/code-review/SKILL.md"}}' |
	bash "${HOOKS}/skill-loaded.sh"
# Negative: Read on normal source file logs nothing
printf '{"hook_event_name":"PostToolUse","tool_name":"Read","session_id":"clread000002","tool_input":{"file_path":"/repo/src/main.py","name":"should-ignore"}}' |
	bash "${HOOKS}/skill-loaded.sh"
# Negative: Read on bare skills/SKILL.md logs nothing
printf '{"hook_event_name":"PostToolUse","tool_name":"Read","session_id":"clread000003","tool_input":{"file_path":"/repo/skills/SKILL.md"}}' |
	bash "${HOOKS}/skill-loaded.sh"
# Negative: Edit on SKILL.md logs nothing
printf '{"hook_event_name":"PostToolUse","tool_name":"Edit","session_id":"clread000004","tool_input":{"file_path":"/repo/skills/code-review/SKILL.md"}}' |
	bash "${HOOKS}/skill-loaded.sh"

python3 -B - "${HOOK_LOG}" <<'PY'
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
assert len(rows) == 2, rows
assert rows[0]["type"] == "skill-load" and rows[0]["session"] == "clskill00001"
assert rows[0]["detail"]["skill"] == "postgres-rigor", rows[0]
assert rows[1]["type"] == "skill-load" and rows[1]["session"] == "cl-read0001"
assert rows[1]["detail"]["skill"] == "code-review", rows[1]
PY
ok "Claude hooks: Skill|Read matcher in hooks.json + installer.mjs and Skill/Read SKILL.md-only filtering"

# 5. Codex parity: <skill> boilerplate extraction (excluded from prompts) +
#    read-only SKILL.md mining vs apply_patch/write/edit/diff negatives.
CODEX_PARITY="${WORK}/rollout-2026-11-25T10-00-00-22222222-3333-4444-5555-666666666666.jsonl"
cat >"${CODEX_PARITY}" <<'EOF'
{"timestamp":"2026-11-25T10:00:00Z","type":"session_meta","payload":{"id":"22222222-3333-4444-5555-666666666666","cwd":"/repo/app"}}
{"timestamp":"2026-11-25T10:00:01Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"<skill>\n<name>codex-injected</name>\n<path>/Users/dev/.codex/skills/codex-injected/SKILL.md</path>\nBody text\n</skill>"}]}}
{"timestamp":"2026-11-25T10:00:02Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"<skill name=\"codex-attr\">Body</skill>"}]}}
{"timestamp":"2026-11-25T10:00:03Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"Fix the parser bug with <skill-name><name>not-a-skill</name></skill-name>"}]}}
{"timestamp":"2026-11-25T10:00:04Z","type":"response_item","payload":{"type":"custom_tool_call","call_id":"c1","name":"exec","input":"cat /repo/skills/codex-cat-read/SKILL.md && sed -n '1,50p' /repo/skills/codex-sed-read/SKILL.md"}}
{"timestamp":"2026-11-25T10:00:05Z","type":"response_item","payload":{"type":"function_call","call_id":"c2","name":"read_file","arguments":"{\"path\":\"/repo/skills/codex-rf-read/SKILL.md\"}"}}
{"timestamp":"2026-11-25T10:00:06Z","type":"response_item","payload":{"type":"custom_tool_call","call_id":"c3","name":"apply_patch","input":"*** Begin Patch\n*** Update File: /repo/skills/no-patch/SKILL.md\n@@\n-old\n+new\n*** End Patch"}}
{"timestamp":"2026-11-25T10:00:07Z","type":"response_item","payload":{"type":"function_call","call_id":"c4","name":"write_file","arguments":"{\"path\":\"/repo/skills/no-write/SKILL.md\",\"content\":\"x\"}"}}
{"timestamp":"2026-11-25T10:00:08Z","type":"response_item","payload":{"type":"function_call","call_id":"c5","name":"edit_file","arguments":"{\"path\":\"/repo/skills/no-edit/SKILL.md\"}"}}
{"timestamp":"2026-11-25T10:00:09Z","type":"response_item","payload":{"type":"custom_tool_call","call_id":"c6","name":"exec","input":"git diff /repo/skills/no-gitdiff/SKILL.md && diff -u a /repo/skills/no-diff/SKILL.md"}}
{"timestamp":"2026-11-25T10:00:10Z","type":"response_item","payload":{"type":"custom_tool_call","call_id":"c7","name":"exec","input":"sed -i 's/a/b/' /repo/skills/no-sedi/SKILL.md && cat x > /repo/skills/no-redir/SKILL.md && tee /repo/skills/no-tee/SKILL.md"}}
EOF
python3 -B - "${LIB}" "${CODEX_PARITY}" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
from debrief_extract_codex import extract_session

meta, dig = extract_session(sys.argv[2], 1795500000.0)
assert meta["prompts"] == 1, (meta["prompts"], dig["user_prompts"])
assert dig["user_prompts"] == ["Fix the parser bug with <skill-name><name>not-a-skill</name></skill-name>"], dig["user_prompts"]
assert meta["skill_loads"] == ["codex-attr", "codex-cat-read", "codex-injected", "codex-rf-read", "codex-sed-read"], meta["skill_loads"]
for neg in ("not-a-skill", "no-patch", "no-write", "no-edit", "no-gitdiff", "no-diff", "no-sedi", "no-redir", "no-tee"):
    assert neg not in meta["skill_loads"], (neg, meta["skill_loads"])
PY
# Codex hook adapter: read-only tools log skill-load; write/edit/apply_patch/diff log nothing.
CX_HOOK_DATA="${WORK}/codex-hook-data"
mkdir -p "${CX_HOOK_DATA}"
printf '{"hook_event_name":"PostToolUse","tool_name":"exec","session_id":"cxhook000001","tool_input":{"cmd":"cat /repo/skills/cx-cat/SKILL.md"}}' |
	DEBRIEF_DATA_DIR="${CX_HOOK_DATA}" bash "${HOOKS}/codex/skill-loaded.sh"
printf '{"hook_event_name":"PostToolUse","tool_name":"read_file","session_id":"cxhook000002","tool_input":{"path":"/repo/skills/cx-read/SKILL.md"}}' |
	DEBRIEF_DATA_DIR="${CX_HOOK_DATA}" bash "${HOOKS}/codex/skill-loaded.sh"
printf '{"hook_event_name":"PostToolUse","tool_name":"apply_patch","session_id":"cxhook000003","tool_input":{"raw":"*** Update File: /repo/skills/cx-no-patch/SKILL.md"}}' |
	DEBRIEF_DATA_DIR="${CX_HOOK_DATA}" bash "${HOOKS}/codex/skill-loaded.sh"
printf '{"hook_event_name":"PostToolUse","tool_name":"write_file","session_id":"cxhook000004","tool_input":{"path":"/repo/skills/cx-no-write/SKILL.md"}}' |
	DEBRIEF_DATA_DIR="${CX_HOOK_DATA}" bash "${HOOKS}/codex/skill-loaded.sh"
printf '{"hook_event_name":"PostToolUse","tool_name":"exec","session_id":"cxhook000005","tool_input":{"cmd":"git diff /repo/skills/cx-no-diff/SKILL.md && sed -i s/a/b/ /repo/skills/cx-no-sedi/SKILL.md"}}' |
	DEBRIEF_DATA_DIR="${CX_HOOK_DATA}" bash "${HOOKS}/codex/skill-loaded.sh"
python3 -B - "${CX_HOOK_DATA}/skills-usage.jsonl" <<'PY'
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
assert [r["detail"]["skill"] for r in rows] == ["cx-cat", "cx-read"], rows
assert all(r["harness"] == "codex" for r in rows), rows
PY
ok "Codex extractor & hook: <skill> boilerplate (excluded from prompts) and read-only SKILL.md filtering"

# 6. Antigravity parity: read_file/view_file positive vs edit_file/write_file negative +
#    fixed agy_hook_caveats command text.
AGY_PARITY="${WORK}/agy/brain/conv-parity/.system_generated/logs/transcript.jsonl"
mkdir -p "$(dirname "${AGY_PARITY}")"
cat >"${AGY_PARITY}" <<'EOF'
{"created_at":"2026-11-25T10:00:00Z","type":"USER_INPUT","content":"Update skills"}
{"created_at":"2026-11-25T10:00:05Z","type":"PLANNER_RESPONSE","model":"gemini","tool_calls":[{"name":"read_file","args":{"Path":"/repo/skills/agy-read/SKILL.md"}},{"name":"view_file","args":{"AbsolutePath":"/repo/skills/agy-view/SKILL.md"}},{"name":"edit_file","args":{"Path":"/repo/skills/agy-no-edit/SKILL.md"}},{"name":"write_file","args":{"Path":"/repo/skills/agy-no-write/SKILL.md"}}],"response":"Done."}
EOF
python3 -B - "${LIB}" "${AGY_PARITY}" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
from debrief_extract_agy import extract_session
from debrief_hooks import agy_hook_caveats

meta, _ = extract_session(sys.argv[2], 1795500000.0, {})
assert meta["skill_loads"] == ["agy-read", "agy-view"], meta["skill_loads"]
assert "agy-no-edit" not in meta["skill_loads"] and "agy-no-write" not in meta["skill_loads"]

cav = agy_hook_caveats({"sessions": 2, "hook_events": 0, "sessions_with_hook_events": 0})
assert len(cav) == 1
assert "--hooks --repo" not in cav[0] and "--hooks --global" not in cav[0], cav[0]
assert "debrief install --harness agy --with-hooks" in cav[0], cav[0]
assert "./install.sh --harness agy --with-hooks" in cav[0], cav[0]
assert agy_hook_caveats({"sessions": 2, "hook_events": 1, "sessions_with_hook_events": 1}) == []
PY
ok "Antigravity extractor: read_file/view_file only + fixed agy_hook_caveats command"

# 6b. Antigravity hook adapter: real nested toolCall.args with JSON-quoted Path,
#     view_file, legacy fallback, sid sanitization, and error/edit/write/bare negatives.
AGY_HOOK_DATA="${WORK}/agy-hook-data"
mkdir -p "${AGY_HOOK_DATA}"
agy_out1="$(printf '%s' '{"conversationId":"agy\tconv0001","toolCall":{"name":"read_file","args":{"Path":"\"/repo/skills/agy-hook-quoted/SKILL.md\""}}}' |
	DEBRIEF_DATA_DIR="${AGY_HOOK_DATA}" bash "${HOOKS}/agy/skill-loaded.sh")"
test "${agy_out1}" = "{}"
agy_out2="$(printf '%s' '{"conversationId":"agyconv00002","toolCall":{"name":"VIEW_FILE","args":{"AbsolutePath":"\"/repo/skills/agy-hook-view/SKILL.md\""}}}' |
	DEBRIEF_DATA_DIR="${AGY_HOOK_DATA}" bash "${HOOKS}/agy/skill-loaded.sh")"
test "${agy_out2}" = "{}"
agy_out3="$(printf '%s' '{"sessionId":"agyconv00003","toolInput":{"Path":"/repo/skills/agy-hook-legacy/SKILL.md"}}' |
	DEBRIEF_DATA_DIR="${AGY_HOOK_DATA}" bash "${HOOKS}/agy/skill-loaded.sh")"
test "${agy_out3}" = "{}"
# Negatives: failed read (error truthy), edit_file, write_file, bare SKILL.md / skills/SKILL.md / ../SKILL.md / ./SKILL.md
for neg_payload in \
	'{"conversationId":"agyneg000001","error":"not found","toolCall":{"name":"read_file","args":{"Path":"\"/repo/skills/agy-no-err/SKILL.md\""}}}' \
	'{"conversationId":"agyneg000002","toolCall":{"name":"edit_file","args":{"Path":"\"/repo/skills/agy-no-edit/SKILL.md\""}}}' \
	'{"conversationId":"agyneg000003","toolCall":{"name":"write_file","args":{"Path":"\"/repo/skills/agy-no-write/SKILL.md\""}}}' \
	'{"conversationId":"agyneg000004","toolCall":{"name":"read_file","args":{"Path":"\"/repo/skills/SKILL.md\""}}}' \
	'{"conversationId":"agyneg000005","toolCall":{"name":"read_file","args":{"Path":"\"SKILL.md\""}}}' \
	'{"conversationId":"agyneg000006","toolCall":{"name":"read_file","args":{"Path":"\"../SKILL.md\""}}}' \
	'{"conversationId":"agyneg000007","toolCall":{"name":"read_file","args":{"Path":"\"./SKILL.md\""}}}'; do
	neg_out="$(printf '%s' "${neg_payload}" | DEBRIEF_DATA_DIR="${AGY_HOOK_DATA}" bash "${HOOKS}/agy/skill-loaded.sh")"
	test "${neg_out}" = "{}"
done
python3 -B - "${AGY_HOOK_DATA}/skills-usage.jsonl" <<'PY'
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
assert [r["detail"]["skill"] for r in rows] == ["agy-hook-quoted", "agy-hook-view", "agy-hook-legacy"], rows
assert [r["session"] for r in rows] == ["agy-conv0001", "agyconv00002", "agyconv00003"], rows
assert all(r["harness"] == "agy" and r["type"] == "skill-load" for r in rows), rows
PY
ok "Antigravity hook adapter: nested toolCall.args JSON-quoted Path positive + error/edit/write/bare negatives"

# 7. Muse parity: read_file on SKILL.md positive vs edit_file/write_file negative.
MUSE_PARITY="${WORK}/muse-parity/session.jsonl"
mkdir -p "$(dirname "${MUSE_PARITY}")"
cat >"${MUSE_PARITY}" <<'EOF'
{"record_type":"event","payload_type":"runtime.session","recorded_at":1795500000000000,"stream":{"id":"muse-p1","kind":"x"},"payload":{"event":{"kind":"assistant_tool_calls_committed","tool_calls":[{"call_id":"m1","name":"read_file","args":"{\"path\":\"/repo/skills/muse-read/SKILL.md\"}"},{"call_id":"m2","name":"edit_file","args":"{\"path\":\"/repo/skills/muse-no-edit/SKILL.md\"}"},{"call_id":"m3","name":"write_file","args":"{\"path\":\"/repo/skills/muse-no-write/SKILL.md\"}"}]}}}
{"record_type":"event","payload_type":"tool_batch.effect.started","recorded_at":1795500001000000,"stream":{"id":"muse-p1","kind":"x"},"payload":{"record":{"kind":"started","call_id":"m1","tool_name":"read_file"}}}
{"record_type":"event","payload_type":"tool_batch.effect.terminal","recorded_at":1795500002000000,"stream":{"id":"muse-p1","kind":"x"},"payload":{"record":{"kind":"terminal","call_id":"m1","outcome":{"kind":"completed"}}}}
EOF
python3 -B - "${LIB}" "${MUSE_PARITY}" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
from debrief_extract_muse import extract_session

meta, _ = extract_session(sys.argv[2], 1795500000.0)
assert meta["skill_loads"] == ["muse-read"], meta["skill_loads"]
assert "muse-no-edit" not in meta["skill_loads"] and "muse-no-write" not in meta["skill_loads"]
PY
ok "Muse extractor: read_file on SKILL.md positive vs edit_file/write_file negative"

# 7b. Muse hook adapter & hooks/muse/hooks.json: read_skill + read_file on SKILL.md positive vs non-SKILL.md/edit_file negative.
python3 -B - "${HOOKS}/muse/hooks.json" <<'PY'
import json, sys
doc = json.load(open(sys.argv[1]))
matchers = [e.get("matcher") for e in doc["hooks"]["PostToolUse"]]
assert "read_skill" in matchers and "read_file" in matchers, doc["hooks"]["PostToolUse"]
assert len(doc["hooks"]["StopFailure"]) == 1, doc["hooks"]["StopFailure"]
PY
MUSE_HOOK_DATA="${WORK}/muse-hook-data"
mkdir -p "${MUSE_HOOK_DATA}"
printf '{"hook_event_name":"PostToolUse","tool_name":"read_skill","session_id":"musehook0001","tool_input":{"name":"muse-hk-skill"}}' |
	DEBRIEF_DATA_DIR="${MUSE_HOOK_DATA}" bash "${HOOKS}/muse/skill-loaded.sh"
printf '{"hook_event_name":"PostToolUse","tool_name":"read_file","session_id":"musehook0002","tool_input":{"path":"/repo/skills/muse-hk-read/SKILL.md"}}' |
	DEBRIEF_DATA_DIR="${MUSE_HOOK_DATA}" bash "${HOOKS}/muse/skill-loaded.sh"
printf '{"hook_event_name":"PostToolUse","tool_name":"read_file","session_id":"musehook0003","tool_input":{"path":"/repo/src/app.py","name":"must-ignore"}}' |
	DEBRIEF_DATA_DIR="${MUSE_HOOK_DATA}" bash "${HOOKS}/muse/skill-loaded.sh"
printf '{"hook_event_name":"PostToolUse","tool_name":"edit_file","session_id":"musehook0004","tool_input":{"path":"/repo/skills/muse-no-edit/SKILL.md"}}' |
	DEBRIEF_DATA_DIR="${MUSE_HOOK_DATA}" bash "${HOOKS}/muse/skill-loaded.sh"
python3 -B - "${MUSE_HOOK_DATA}/skills-usage.jsonl" <<'PY'
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
assert [r["detail"]["skill"] for r in rows] == ["muse-hk-skill", "muse-hk-read"], rows
assert all(r["harness"] == "muse" and r["type"] == "skill-load" for r in rows), rows
PY
ok "Muse hooks: read_skill & read_file in hooks/muse/hooks.json and read_file SKILL.md-only filtering"

# 8. OpenCode parity: read/read_file/view_file positive vs write/edit/patch negative.
OC_DB="${WORK}/opencode-parity.db"
python3 -B - "${LIB}" "${OC_DB}" <<'PY'
import json, sqlite3, sys
sys.path.insert(0, sys.argv[1])
from debrief_extract_opencode import extract_session

db = sys.argv[2]
con = sqlite3.connect(db)
con.execute("CREATE TABLE session_v2 (id TEXT, parent_id TEXT, directory TEXT, model TEXT, time_created INTEGER, time_updated INTEGER, tokens_input INTEGER, tokens_output INTEGER, tokens_cache_read INTEGER, tokens_cache_write INTEGER)")
con.execute("CREATE TABLE session_message (id TEXT, session_id TEXT, type TEXT, seq INTEGER, time_created INTEGER, data TEXT)")
t0 = 1795500000000
con.execute("INSERT INTO session_v2 VALUES (?,?,?,?,?,?,?,?,?,?)", ("oc-p1", None, "/repo/app", "m", t0, t0 + 10000, 100, 20, 0, 0))
con.execute("INSERT INTO session_message VALUES (?,?,?,?,?,?)", ("msg1", "oc-p1", "assistant", 1, t0 + 1000, json.dumps({
    "content": [
        {"type": "tool", "name": "read", "state": {"status": "completed", "input": {"filePath": "/home/u/.config/opencode/skill/oc-read/SKILL.md"}}},
        {"type": "tool", "name": "read_file", "state": {"status": "completed", "input": {"path": "/repo/skills/oc-rf/SKILL.md"}}},
        {"type": "tool", "name": "view_file", "state": {"status": "completed", "input": {"Path": "/repo/skills/oc-vf/SKILL.md"}}},
        {"type": "tool", "name": "write", "state": {"status": "completed", "input": {"filePath": "/repo/skills/oc-no-write/SKILL.md"}}},
        {"type": "tool", "name": "edit", "state": {"status": "completed", "input": {"filePath": "/repo/skills/oc-no-edit/SKILL.md"}}},
        {"type": "tool", "name": "patch", "state": {"status": "completed", "input": {"path": "/repo/skills/oc-no-patch/SKILL.md"}}},
    ]
})))
con.commit()
con.close()

meta, _ = extract_session(f"{db}#v2:oc-p1", 1795500000.0)
assert meta["skill_loads"] == ["oc-read", "oc-rf", "oc-vf"], meta["skill_loads"]
for neg in ("oc-no-write", "oc-no-edit", "oc-no-patch"):
    assert neg not in meta["skill_loads"], (neg, meta["skill_loads"])
PY
ok "OpenCode extractor: read/read_file/view_file positive vs write/edit/patch negative"

# 9. Pi parity: read-only SKILL.md, extension subagent tools, debrief-telemetry.ts
#    (no model-failure on tool_execution_end; yes on turn_end error), and DECIDER_RANK.
PI_PARITY="${WORK}/2026-11-25T10-00-00-000Z_pi-parity-1.jsonl"
cat >"${PI_PARITY}" <<'EOF'
{"type":"session","version":3,"id":"pi-parity-1","timestamp":"2026-11-25T10:00:00.000Z","cwd":"/repo/pi-app"}
{"type":"message","id":"p1","parentId":null,"timestamp":"2026-11-25T10:00:01.000Z","message":{"role":"user","content":"Audit and spawn workers"}}
{"type":"message","id":"p2","parentId":"p1","timestamp":"2026-11-25T10:00:02.000Z","message":{"role":"assistant","model":"m","content":[{"type":"toolCall","id":"c1","name":"read","arguments":{"path":"/repo/skills/pi-read/SKILL.md"}},{"type":"toolCall","id":"c2","name":"write","arguments":{"path":"/repo/skills/pi-no-write/SKILL.md"}},{"type":"toolCall","id":"c3","name":"edit","arguments":{"path":"/repo/skills/pi-no-edit/SKILL.md"}},{"type":"toolCall","id":"c4","name":"subagent","arguments":{"agent":"scout","task":"Find call sites"}},{"type":"toolCall","id":"c5","name":"Task","arguments":{"role":"reviewer","prompt":"Check diff"}},{"type":"toolCall","id":"c6","name":"spawn_agent","arguments":{"agent_type":"tester","description":"Run suite"}}]}}
{"type":"message","id":"p3","parentId":"p2","timestamp":"2026-11-25T10:00:03.000Z","message":{"role":"toolResult","toolCallId":"c1","toolName":"read","isError":false,"content":[{"type":"text","text":"ok"}]}}
EOF
python3 -B - "${LIB}" "${PI_PARITY}" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
from debrief_extract_pi import extract_session
from debrief_triggers import DECIDER_NOTES, DECIDER_RANK, render_trigger_card

meta, dig = extract_session(sys.argv[2], 1795500000.0)
assert meta["skill_loads"] == ["pi-read"], meta["skill_loads"]
assert "pi-no-write" not in meta["skill_loads"] and "pi-no-edit" not in meta["skill_loads"]
assert meta["subagents"] == 3, meta["subagents"]
assert meta["subagent_roles"] == {"scout": 1, "reviewer": 1, "tester": 1}, meta["subagent_roles"]
assert meta["max_depth"] == 1, meta["max_depth"]
assert len(dig["subagent_runs"]) == 3, dig["subagent_runs"]

# Pi in DECIDER_RANK and live-decider notes
assert DECIDER_RANK.get("pi") == 2 and DECIDER_RANK["pi"] > DECIDER_RANK["cmd"] > DECIDER_RANK["rubric"]
assert "pi" in DECIDER_NOTES["live"]
card = render_trigger_card({
    "skill_table": [{"skill": "pi-read", "forced_pct": 10}],
    "trigger_evals": {
        "per_skill": {
            "pi-read": {
                "pi": {"decider": "pi", "precision": 0.9, "recall": 0.8, "f1": 0.85, "fp": 1, "fn": 2, "recorded_at": "2026-11-25T10:00:00Z"},
                "rubric": {"decider": "rubric", "precision": 0.5, "recall": 0.5, "f1": 0.5, "fp": 5, "fn": 5, "recorded_at": "2026-11-25T11:00:00Z"},
            }
        }
    },
})
assert "<code>pi</code>" in card and "claude/agy/muse/codex/opencode/pi" in card, card
PY

# Execute hooks/pi/debrief-telemetry.ts via Node.js with a minimal Pi API shim to
# prove tool_execution_end errors NEVER emit model-failure while turn_end model errors DO.
PI_TEL_DATA="${WORK}/pi-tel-data"
mkdir -p "${PI_TEL_DATA}"
node - "${HOOKS}/pi/debrief-telemetry.ts" "${HOOKS}" "${PI_TEL_DATA}" <<'NODE'
import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";

const [srcPath, hooksDir, dataDir] = process.argv.slice(2);
const tsSrc = fs.readFileSync(srcPath, "utf8");

// Static guarantee: tool_execution_end is not registered to emit stop-failure.
assert.ok(!tsSrc.includes('pi.on("tool_execution_end"'), "tool_execution_end must not be hooked for model-failure");

// Transpile tiny TypeScript annotations cleanly so Node >= 18 executes the real handler code.
const jsBody = tsSrc
  .replace(/import\s+\{[^}]*\}\s+from\s+"@earendil-works\/pi-coding-agent";\s*/g, "")
  .replace("%%HOOKS_DIR%%", hooksDir)
  .replace(/export default function\s*\(pi:\s*ExtensionAPI\):\s*void/, "export default function (pi)")
  .replace(/\b(\w+):\s*(?:string|number|unknown|void|boolean|ReturnType<[^>]+>)(?:\s*\|\s*undefined)?/g, "$1")
  .replace(/\):\s*(?:Promise<void>|string|number|void)\s*\{/g, ") {")
  .replace(/\):\s*(?:Promise<void>|string|number|void)\s*=>/g, ") =>")
  .replace(/\s+as\s+(?:unknown\s+as\s+)?Record<string,\s*unknown>/g, "");

const tmpMod = path.join(dataDir, "debrief-telemetry-test.mjs");
fs.writeFileSync(tmpMod, jsBody, "utf8");

process.env.DEBRIEF_DATA_DIR = dataDir;
process.env.DEBRIEF_HOOKS_DIR = hooksDir;
const mod = await import(`file://${tmpMod}`);

const handlers = new Map();
const fakePi = {
  on(eventName, fn) {
    handlers.set(eventName, fn);
  },
};
mod.default(fakePi);

assert.ok(!handlers.has("tool_execution_end"), "must not listen to tool_execution_end");
assert.ok(!handlers.has("tool_call"), "must not log pre-execution tool_call as skill load");
assert.ok(handlers.has("tool_result"), "must listen to post-execution tool_result");
assert.ok(handlers.has("turn_end"), "must listen to turn_end");

const ctx = { sessionManager: { getSessionId: () => "pi-sess-9999" } };

// Positive succeeded skill read
await handlers.get("tool_result")({ toolName: "read", isError: false, input: { path: "/repo/skills/pi-live/SKILL.md" } }, ctx);
// Negative reads/writes/errored/blocked
await handlers.get("tool_result")({ toolName: "read", isError: true, input: { path: "/repo/skills/pi-failed/SKILL.md" } }, ctx);
await handlers.get("tool_result")({ toolName: "read", blocked: true, input: { path: "/repo/skills/pi-blocked/SKILL.md" } }, ctx);
await handlers.get("tool_result")({ toolName: "read", isError: false, input: { path: "/repo/src/app.ts" } }, ctx);
await handlers.get("tool_result")({ toolName: "write", isError: false, input: { path: "/repo/skills/pi-no-write/SKILL.md" } }, ctx);
await handlers.get("tool_result")({ toolName: "read", isError: false, input: { path: "/repo/skills/SKILL.md" } }, ctx);

// Normal completed turn -> NO model-failure
await handlers.get("turn_end")({ message: { role: "assistant", stopReason: "stop" } }, ctx);
// User abort -> NO model-failure
await handlers.get("turn_end")({ message: { role: "assistant", stopReason: "aborted" } }, ctx);
// True model failure -> content-free model-failure (no secret body!)
await handlers.get("turn_end")({
  message: { role: "assistant", stopReason: "error", errorMessage: "HTTP 429 rate limit exceeded secret-key-xyz" },
}, ctx);
// Top-level error with empty stopReason falls through to model_error
await handlers.get("turn_end")({
  error: "unexpected failure",
  message: { role: "assistant", stopReason: "" },
}, ctx);

// Poll up to 3s for expected events, then briefly settle to confirm no spurious writes.
const logPath = path.join(dataDir, "skills-usage.jsonl");
const readEvents = () =>
  fs.existsSync(logPath)
    ? fs.readFileSync(logPath, "utf8").trim().split("\n").filter(Boolean).map((l) => JSON.parse(l))
    : [];
const deadline = Date.now() + 3000;
let lines = [];
while (Date.now() < deadline) {
  lines = readEvents();
  if (lines.length >= 3) break;
  await new Promise((r) => setTimeout(r, 40));
}
await new Promise((r) => setTimeout(r, 150));
lines = readEvents();

assert.equal(lines.length, 3, JSON.stringify(lines));
assert.ok(lines.every((e) => e.harness === "pi"));
const skEv = lines.find((e) => e.type === "skill-load");
const mfCats = lines.filter((e) => e.type === "model-failure").map((e) => e.detail?.category).sort();
assert.equal(skEv?.detail?.skill, "pi-live");
assert.deepEqual(mfCats, ["model_error", "rate_limit"]);
assert.ok(!JSON.stringify(lines).includes("secret-key-xyz"), "raw error message leaked!");
NODE
ok "Pi parity: read-only SKILL.md, subagent tools, telemetry turn_end-only model-failure, and DECIDER_RANK"

printf 'PASS test-debrief-parity: %d checks green\n' "${PASS}"
