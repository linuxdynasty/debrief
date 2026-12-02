#!/usr/bin/env bash
# Hermetic regression tests for Wave A1:
# Canonical disjoint token & turn accounting across all 7 extractors
# (META_SCHEMA_VERSION == 13), cache-rate bounds, uniform session_models
# turn counting, and Per-Harness Activity total token rendering.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
LIB="${ROOT}/scripts/lib"
DEBRIEF="${ROOT}/scripts/debrief.sh"

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT
export DEBRIEF_DATA_DIR="${work}/data"
mkdir -p "${DEBRIEF_DATA_DIR}"

PASS=0
FAIL=0
ok() {
	echo "ok - $1"
	PASS=$((PASS + 1))
}
no() {
	echo "FAIL - $1"
	FAIL=$((FAIL + 1))
}

# ---------------------------------------------------------------------------
# 1. Claude streaming-chunk deduplication: 3-chunk & 4-chunk messages
# ---------------------------------------------------------------------------
CL_3="${work}/claude-3chunk.jsonl"
cat >"${CL_3}" <<'EOF'
{"type":"user","timestamp":"2026-11-28T10:00:00Z","message":{"role":"user","content":"Audit query performance"}}
{"type":"assistant","timestamp":"2026-11-28T10:00:05Z","message":{"id":"msg_01","model":"claude-sonnet-4-6","usage":{"input_tokens":100,"cache_read_input_tokens":50000,"cache_creation_input_tokens":2000,"output_tokens":10},"content":[{"type":"thinking","thinking":"Inspecting..."}]}}
{"type":"assistant","timestamp":"2026-11-28T10:00:06Z","message":{"id":"msg_01","model":"claude-sonnet-4-6","usage":{"input_tokens":100,"cache_read_input_tokens":50000,"cache_creation_input_tokens":2000,"output_tokens":80},"content":[{"type":"text","text":"Loading skill first."}]}}
{"type":"assistant","timestamp":"2026-11-28T10:00:07Z","message":{"id":"msg_01","model":"claude-sonnet-4-6","usage":{"input_tokens":100,"cache_read_input_tokens":50000,"cache_creation_input_tokens":2000,"output_tokens":150},"content":[{"type":"tool_use","id":"tu1","name":"Skill","input":{"skill":"postgres-rigor"}}]}}
{"type":"user","timestamp":"2026-11-28T10:00:08Z","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"tu1","content":"loaded"}]}}
EOF

CL_4="${work}/claude-4chunk.jsonl"
cat >"${CL_4}" <<'EOF'
{"type":"user","timestamp":"2026-11-28T10:10:00Z","message":{"role":"user","content":"Check config"}}
{"type":"assistant","timestamp":"2026-11-28T10:10:01Z","message":{"id":"msg_99","model":"claude-opus-4-6","usage":{"input_tokens":50,"cache_read_input_tokens":10000,"cache_creation_input_tokens":500,"output_tokens":5},"content":[{"type":"thinking","thinking":"step 1"}]}}
{"type":"assistant","timestamp":"2026-11-28T10:10:02Z","message":{"id":"msg_99","model":"claude-opus-4-6","usage":{"input_tokens":50,"cache_read_input_tokens":10000,"cache_creation_input_tokens":500,"output_tokens":20},"content":[{"type":"text","text":"Reading file"}]}}
{"type":"assistant","timestamp":"2026-11-28T10:10:03Z","message":{"id":"msg_99","model":"claude-opus-4-6","usage":{"input_tokens":50,"cache_read_input_tokens":10000,"cache_creation_input_tokens":500,"output_tokens":45},"content":[{"type":"tool_use","id":"tu2","name":"Read","input":{"file_path":"/repo/config.py"}}]}}
{"type":"assistant","timestamp":"2026-11-28T10:10:04Z","message":{"id":"msg_99","model":"claude-opus-4-6","usage":{"input_tokens":50,"cache_read_input_tokens":10000,"cache_creation_input_tokens":500,"output_tokens":75},"content":[{"type":"text","text":"Done."}]}}
EOF

CL_EDGE="${work}/claude-edge.jsonl"
cat >"${CL_EDGE}" <<'EOF'
{"type":"user","timestamp":"2026-11-28T10:20:00Z","message":{"role":"user","content":"Check skill and edge cases"}}
{"type":"assistant","timestamp":"2026-11-28T10:20:01Z","message":{"id":"msg_mid","usage":{"input_tokens":100,"cache_read_input_tokens":1000,"cache_creation_input_tokens":200,"output_tokens":10},"content":[{"type":"text","text":"Starting..."}]}}
{"type":"assistant","timestamp":"2026-11-28T10:20:02Z","message":{"id":"msg_mid","model":"claude-sonnet-4-6","usage":{"input_tokens":100,"cache_read_input_tokens":1000,"cache_creation_input_tokens":200,"output_tokens":40},"content":[{"type":"tool_use","id":"tu_sk","name":"Read","input":{"file_path":"/repo/skills/query-rigor/SKILL.md"}}]}}
{"type":"assistant","timestamp":"2026-11-28T10:20:03Z","message":{"id":"msg_mid","model":"claude-sonnet-4-6","usage":{"input_tokens":100,"cache_read_input_tokens":1000,"cache_creation_input_tokens":200,"output_tokens":80},"content":[{"type":"text","text":"Loaded skill."}]}}
{"type":"user","timestamp":"2026-11-28T10:20:04Z","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"tu_sk","content":"skill body"}]}}
{"type":"assistant","timestamp":"2026-11-28T10:20:05Z","message":{"id":"msg_int","model":"claude-sonnet-4-6","usage":{"input_tokens":50,"cache_read_input_tokens":2000,"cache_creation_input_tokens":0,"output_tokens":20},"content":[{"type":"tool_use","id":"tu_r","name":"Read","input":{"file_path":"/repo/a.py"}}]}}
{"type":"user","timestamp":"2026-11-28T10:20:06Z","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"tu_r","content":"file contents"}]}}
{"type":"assistant","timestamp":"2026-11-28T10:20:07Z","message":{"id":"msg_int","model":"claude-sonnet-4-6","usage":{"input_tokens":50,"cache_read_input_tokens":2000,"cache_creation_input_tokens":0,"output_tokens":60},"content":[{"type":"text","text":"Read complete."}]}}
{"type":"assistant","timestamp":"2026-11-28T10:20:08Z","message":{"id":null,"model":"claude-sonnet-4-6","usage":{"input_tokens":25,"cache_read_input_tokens":500,"cache_creation_input_tokens":0,"output_tokens":15},"content":[{"type":"text","text":"Unkeyed turn 1."}]}}
{"type":"assistant","timestamp":"2026-11-28T10:20:09Z","message":{"id":null,"model":"claude-sonnet-4-6","usage":{"input_tokens":30,"cache_read_input_tokens":600,"cache_creation_input_tokens":0,"output_tokens":20},"content":[{"type":"text","text":"Unkeyed turn 2."}]}}
EOF

if python3 -B - "${LIB}" "${CL_3}" "${CL_4}" "${CL_EDGE}" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
from debrief_extract_claude import extract_session

m3, _ = extract_session(sys.argv[2], 1000.0)
assert m3["meta_version"] == 13, m3["meta_version"]
assert m3["assistant_messages"] == 1, m3["assistant_messages"]
assert m3["session_models"] == {"claude-sonnet-4-6": 1}, m3["session_models"]
assert m3["tokens_input_fresh"] == 100, m3
assert m3["tokens_cache_read"] == 50000, m3
assert m3["tokens_cache_write"] == 2000, m3
assert m3["tokens_in_total"] == 52100 and m3["tokens_in"] == 52100, m3
assert m3["tokens_out"] == 150, m3
assert m3["turns_after_skill_load"] == {"postgres-rigor": 1}, m3["turns_after_skill_load"]
pla = m3["post_load_attribution"]["postgres-rigor"]
assert pla["tokens_in"] == 52100.0 and pla["tokens_out"] == 150.0, pla
assert pla["tokens_cache_read"] == 50000.0 and pla["tokens_cache_write"] == 2000.0, pla
tbm = m3["tokens_by_model"]["claude-sonnet-4-6"]
assert tbm == {"input": 52100, "output": 150, "cache_read": 50000, "cache_write": 2000, "turns": 1}, tbm

m4, _ = extract_session(sys.argv[3], 1000.0)
assert m4["assistant_messages"] == 1, m4["assistant_messages"]
assert m4["session_models"] == {"claude-opus-4-6": 1}, m4["session_models"]
assert m4["tokens_input_fresh"] == 50 and m4["tokens_in_total"] == 10550 and m4["tokens_out"] == 75, m4

# Mid-message Read SKILL.md + chunk-1 missing model + interleaved tool_result + message.id==None
me, _ = extract_session(sys.argv[4], 1000.0)
# 4 distinct turns: msg_mid (1), msg_int (1 across interleaved tool_result), two id=None turns (2)
assert me["assistant_messages"] == 4, me["assistant_messages"]
assert me["session_models"] == {"claude-sonnet-4-6": 4}, me["session_models"]
# fresh: 100 + 50 + 25 + 30 = 205; cr: 1000 + 2000 + 500 + 600 = 4100; cw: 200; out: 80 + 60 + 15 + 20 = 175
assert me["tokens_input_fresh"] == 205, me
assert me["tokens_cache_read"] == 4100, me
assert me["tokens_cache_write"] == 200, me
assert me["tokens_in_total"] == 4505 and me["tokens_in"] == 4505, me
assert me["tokens_out"] == 175, me
assert me["skill_loads"] == ["query-rigor"], me["skill_loads"]
# Mid-message Read SKILL.md on chunk 2 attributes the full deduplicated msg_mid + subsequent turns
pe = me["post_load_attribution"]["query-rigor"]
assert pe["tokens_in"] == 4505.0 and pe["tokens_out"] == 175.0, pe
assert pe["tokens_cache_read"] == 4100.0 and pe["tokens_cache_write"] == 200.0, pe
PY
then
	ok "Claude streaming chunks deduplicate usage, turns, mid-message SKILL.md, interleaved tool_result, delayed model, and null id"
else
	no "Claude streaming chunks deduplication"
fi

# ---------------------------------------------------------------------------
# 2. Pi inclusive token accounting, attribution order, etype=="usage", cache rates
# ---------------------------------------------------------------------------
PI_1="${work}/2026-11-28T10-00-00Z_pi-canon-1.jsonl"
cat >"${PI_1}" <<'EOF'
{"type":"session","version":3,"id":"pi-canon-1","timestamp":"2026-11-28T10:00:00Z","cwd":"/repo/pi-app"}
{"type":"model_change","id":"e1","timestamp":"2026-11-28T10:00:01Z","provider":"anthropic","modelId":"claude-sonnet-4-6"}
{"type":"message","id":"e2","timestamp":"2026-11-28T10:00:02Z","message":{"role":"user","content":"Review the retry loop"}}
{"type":"message","id":"e3","timestamp":"2026-11-28T10:00:05Z","message":{"role":"assistant","model":"claude-sonnet-4-6","usage":{"input":1000,"cacheRead":90000,"cacheWrite":10000,"output":500},"content":[{"type":"toolCall","id":"c1","name":"read","arguments":{"path":"/repo/skills/retry-rigor/SKILL.md"}}]}}
{"type":"usage","id":"e4","timestamp":"2026-11-28T10:00:08Z","usage":{"input":500,"cacheRead":9500,"cacheWrite":0,"output":200}}
{"type":"message","id":"e5","timestamp":"2026-11-28T10:00:12Z","message":{"role":"assistant","model":"claude-sonnet-4-6","usage":{"input":0,"cacheRead":0,"cacheWrite":0,"output":0},"content":[{"type":"text","text":"Done."}]}}
EOF

PI_PURE="${work}/2026-11-28T10-05-00Z_pi-pure.jsonl"
cat >"${PI_PURE}" <<'EOF'
{"type":"session","version":3,"id":"pi-pure","timestamp":"2026-11-28T10:05:00Z","cwd":"/repo/pi-app"}
{"type":"message","id":"p1","timestamp":"2026-11-28T10:05:01Z","message":{"role":"user","content":"Check"}}
{"type":"message","id":"p2","timestamp":"2026-11-28T10:05:05Z","message":{"role":"assistant","model":"claude-sonnet-4-6","usage":{"input":1000,"cacheRead":90000,"cacheWrite":10000,"output":500},"content":[{"type":"text","text":"Checked."}]}}
EOF

if python3 -B - "${LIB}" "${PI_PURE}" "${PI_1}" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
from debrief_extract_pi import extract_session
from debrief_skill_costs import attribute_skill_costs
from debrief_coaching import session_health_stats

mp, _ = extract_session(sys.argv[2], 1000.0)
assert mp["meta_version"] == 13, mp["meta_version"]
assert mp["tokens_input_fresh"] == 1000, mp
assert mp["tokens_cache_read"] == 90000, mp
assert mp["tokens_cache_write"] == 10000, mp
assert mp["tokens_in_total"] == 101000 and mp["tokens_in"] == 101000, mp
assert mp["tokens_out"] == 500, mp
sc = attribute_skill_costs([mp])
h = session_health_stats([mp], sc)
ch = h["cache_by_harness"]["pi"]
assert ch["cache_hit_pct"] <= 100.0 and ch["cache_write_pct"] <= 100.0, ch
assert ch["cache_hit_pct"] + ch["cache_write_pct"] <= 100.0, ch
assert ch["fresh_pct"] >= 0.0 and abs(ch["cache_hit_pct"] + ch["cache_write_pct"] + ch["fresh_pct"] - 100.0) <= 0.2, ch

# Legacy pre-v11 cached meta where tokens_in was fresh-only (1000 < cr+cw) must NEVER exceed 100%
legacy_meta = {
    "id": "old-pi", "harness": "pi", "tokens_in": 1000, "tokens_out": 500,
    "tokens_cache_read": 90000, "tokens_cache_write": 10000, "skill_loads": [], "errors": {},
}
h_old = session_health_stats([legacy_meta], attribute_skill_costs([legacy_meta]))
ch_old = h_old["cache_by_harness"]["pi"]
assert ch_old["cache_hit_pct"] <= 100.0 and ch_old["cache_hit_pct"] + ch_old["cache_write_pct"] <= 100.0, ch_old

# Skill load before post_tokens + etype=="usage" attribution + 2 assistant turns
m1, _ = extract_session(sys.argv[3], 1000.0)
assert m1["tokens_input_fresh"] == 1500, m1
assert m1["tokens_cache_read"] == 99500, m1
assert m1["tokens_cache_write"] == 10000, m1
assert m1["tokens_in_total"] == 111000 and m1["tokens_in"] == 111000, m1
assert m1["tokens_out"] == 700, m1
assert m1["session_models"] == {"claude-sonnet-4-6": 2}, m1["session_models"]
pla = m1["post_load_attribution"]["retry-rigor"]
assert pla["tokens_in"] == 111000.0 and pla["tokens_out"] == 700.0, pla
assert pla["tokens_cache_read"] == 99500.0 and pla["tokens_cache_write"] == 10000.0, pla
PY
then
	ok "Pi computes canonical inclusive tokens, attributes toolCall+usage turns, and bounds cache rates <= 100%"
else
	no "Pi token accounting and cache-rate bounds"
fi

# ---------------------------------------------------------------------------
# 3. Cursor OpenAI inclusive vs Anthropic exclusive + streaming chunk dedup
# ---------------------------------------------------------------------------
CUR_OAI="${work}/cur-openai.jsonl"
cat >"${CUR_OAI}" <<'EOF'
{"role":"user","timestamp":"2026-11-28T11:00:00Z","message":{"content":"Check API"}}
{"role":"assistant","timestamp":"2026-11-28T11:00:05Z","model":"gpt-5.2","usage":{"prompt_tokens":1000,"cached_tokens":800,"completion_tokens":200},"message":{"content":[{"type":"text","text":"First turn."}]}}
{"role":"assistant","timestamp":"2026-11-28T11:00:10Z","model":"gpt-5.2","usage":{"prompt_tokens":1500,"prompt_tokens_details":{"cached_tokens":1200},"completion_tokens":100},"message":{"content":[{"type":"text","text":"Second turn."}]}}
EOF

CUR_ANT="${work}/cur-anthropic.jsonl"
cat >"${CUR_ANT}" <<'EOF'
{"role":"user","timestamp":"2026-11-28T11:10:00Z","message":{"content":"Check Anthropic"}}
{"role":"assistant","timestamp":"2026-11-28T11:10:05Z","usage":{"input_tokens":200,"cache_read_input_tokens":800,"cache_creation_input_tokens":100,"output_tokens":50},"message":{"id":"cm1","content":[{"type":"text","text":"Chunk 1"}]}}
{"role":"assistant","timestamp":"2026-11-28T11:10:06Z","model":"claude-sonnet-4-6","usage":{"input_tokens":200,"cache_read_input_tokens":800,"cache_creation_input_tokens":100,"output_tokens":90},"message":{"id":"cm1","content":[{"type":"text","text":"Chunk 2"}]}}
EOF

CUR_EDGE="${work}/cur-mixed-proxy.jsonl"
cat >"${CUR_EDGE}" <<'EOF'
{"role":"user","timestamp":"2026-11-28T11:20:00Z","message":{"content":"Check proxy & Responses API"}}
{"role":"assistant","timestamp":"2026-11-28T11:20:01Z","model":"gpt-5.2","usage":{"input_tokens":1000,"input_tokens_details":{"cached_tokens":800},"cache_read_input_tokens":0,"output_tokens":50},"message":{"content":[{"type":"text","text":"Responses API"}]}}
{"role":"assistant","timestamp":"2026-11-28T11:20:02Z","model":"gpt-5.2","usage":{"prompt_tokens":1000,"cached_tokens":800,"cache_creation_input_tokens":0,"completion_tokens":40},"message":{"content":[{"type":"text","text":"Zero-default mixed"}]}}
{"role":"assistant","timestamp":"2026-11-28T11:20:03Z","model":"gpt-5.2","usage":{"prompt_tokens":1000,"cache_read_input_tokens":800,"cache_creation_input_tokens":100,"completion_tokens":30},"message":{"content":[{"type":"text","text":"Proxy inclusive"}]}}
EOF

if python3 -B - "${LIB}" "${CUR_OAI}" "${CUR_ANT}" "${CUR_EDGE}" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
from debrief_extract_cursor import _usage_tuple, extract_session

mo, _ = extract_session(sys.argv[2], 1000.0)
assert mo["meta_version"] == 13, mo["meta_version"]
# Turn 1: fresh=200, cr=800, total=1000; Turn 2: fresh=300, cr=1200, total=1500
assert mo["tokens_input_fresh"] == 500, mo
assert mo["tokens_cache_read"] == 2000, mo
assert mo["tokens_cache_write"] == 0, mo
assert mo["tokens_in_total"] == 2500 and mo["tokens_in"] == 2500, mo
assert mo["tokens_out"] == 300, mo
assert mo["session_models"] == {"gpt-5.2": 2}, mo["session_models"]

# Delayed model on chunk 2 still counts 1 turn on claude-sonnet-4-6
ma, _ = extract_session(sys.argv[3], 1000.0)
assert ma["assistant_messages"] == 1, ma["assistant_messages"]
assert ma["session_models"] == {"claude-sonnet-4-6": 1}, ma["session_models"]
assert ma["tokens_input_fresh"] == 200, ma
assert ma["tokens_cache_read"] == 800, ma
assert ma["tokens_cache_write"] == 100, ma
assert ma["tokens_in_total"] == 1100 and ma["tokens_in"] == 1100, ma
assert ma["tokens_out"] == 90, ma

# Direct unit assertions on zero-default Anthropic keys & OpenAI-compatible proxy dicts
assert _usage_tuple({"input_tokens": 1000, "input_tokens_details": {"cached_tokens": 800}, "cache_read_input_tokens": 0, "output_tokens": 50}) == (200, 50, 800, 0)
assert _usage_tuple({"prompt_tokens": 1000, "cached_tokens": 800, "cache_creation_input_tokens": 0, "completion_tokens": 40}) == (200, 40, 800, 0)
assert _usage_tuple({"prompt_tokens": 1000, "cache_read_input_tokens": 800, "cache_creation_input_tokens": 100, "completion_tokens": 30}) == (100, 30, 800, 100)

me, _ = extract_session(sys.argv[4], 1000.0)
# Turn 1: fresh=200, cr=800, cw=0 (total=1000); Turn 2: fresh=200, cr=800, cw=0 (total=1000); Turn 3: fresh=100, cr=800, cw=100 (total=1000)
assert me["tokens_input_fresh"] == 500, me
assert me["tokens_cache_read"] == 2400, me
assert me["tokens_cache_write"] == 100, me
assert me["tokens_in_total"] == 3000 and me["tokens_in"] == 3000, me
assert me["tokens_out"] == 120, me
assert me["session_models"] == {"gpt-5.2": 3}, me["session_models"]
PY
then
	ok "Cursor separates OpenAI inclusive, Responses API, proxy dicts, Anthropic exclusive, and delayed-model chunks"
else
	no "Cursor schema detection and streaming chunk deduplication"
fi

# ---------------------------------------------------------------------------
# 4. Codex mixed usage + zero-token heartbeat guard, & Muse session-consistent cache handling
# ---------------------------------------------------------------------------
CX_MIX="${work}/rollout-2026-11-28T12-00-00-11111111-1111-1111-1111-111111111111.jsonl"
cat >"${CX_MIX}" <<'EOF'
{"timestamp":"2026-11-28T12:00:00Z","type":"session_meta","payload":{"id":"cx-mix-5","cwd":"/repo/app"}}
{"timestamp":"2026-11-28T12:00:01Z","type":"turn_context","payload":{"model":"gpt-5.4"}}
{"timestamp":"2026-11-28T12:00:01Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":0,"cached_input_tokens":0,"output_tokens":0},"last_token_usage":{"input_tokens":0,"cached_input_tokens":0,"output_tokens":0}}}}
{"timestamp":"2026-11-28T12:00:02Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"Run 5 turns"}]}}
{"timestamp":"2026-11-28T12:00:03Z","type":"token_usage_record","payload":{"usage":{"input_tokens":1000,"cached_input_tokens":400,"output_tokens":100}}}
{"timestamp":"2026-11-28T12:00:04Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":1000,"cached_input_tokens":400,"output_tokens":100},"last_token_usage":{"input_tokens":1000,"cached_input_tokens":400,"output_tokens":100}}}}
{"timestamp":"2026-11-28T12:00:05Z","type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Turn 1"}]}}
{"timestamp":"2026-11-28T12:00:09Z","type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":0,"cached_input_tokens":0,"output_tokens":0}}}}
{"timestamp":"2026-11-28T12:00:10Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":3000,"cached_input_tokens":1900,"output_tokens":250},"last_token_usage":{"input_tokens":2000,"cached_input_tokens":1500,"output_tokens":150}}}}
{"timestamp":"2026-11-28T12:00:11Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":3000,"cached_input_tokens":1900,"output_tokens":250},"last_token_usage":{"input_tokens":2000,"cached_input_tokens":1500,"output_tokens":150}}}}
{"timestamp":"2026-11-28T12:00:12Z","type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Turn 2"}]}}
{"timestamp":"2026-11-28T12:00:20Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":5000,"cached_input_tokens":3500,"output_tokens":350},"last_token_usage":{"input_tokens":2000,"cached_input_tokens":1600,"output_tokens":100}}}}
{"timestamp":"2026-11-28T12:00:25Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":7000,"cached_input_tokens":5200,"output_tokens":450},"last_token_usage":{"input_tokens":2000,"cached_input_tokens":1700,"output_tokens":100}}}}
{"timestamp":"2026-11-28T12:00:30Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":9000,"cached_input_tokens":7000,"output_tokens":550},"last_token_usage":{"input_tokens":2000,"cached_input_tokens":1800,"output_tokens":100}}}}
EOF

CX_INTERLEAVED="${work}/rollout-2026-11-28T12-01-00-22222222-2222-2222-2222-222222222222.jsonl"
cat >"${CX_INTERLEAVED}" <<'EOF'
{"timestamp":"2026-11-28T12:01:00Z","type":"session_meta","payload":{"id":"cx-interleaved-1","cwd":"/repo/app"}}
{"timestamp":"2026-11-28T12:01:01Z","type":"turn_context","payload":{"model":"gpt-5.4"}}
{"timestamp":"2026-11-28T12:01:02Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"Single turn with interleaved mirror"}]}}
{"timestamp":"2026-11-28T12:01:03Z","type":"token_usage_record","payload":{"usage":{"input_tokens":1000,"cached_input_tokens":400,"output_tokens":100}}}
{"timestamp":"2026-11-28T12:01:04Z","type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Interleaved reply"}]}}
{"timestamp":"2026-11-28T12:01:05Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":1000,"cached_input_tokens":400,"output_tokens":100},"last_token_usage":{"input_tokens":1000,"cached_input_tokens":400,"output_tokens":100}}}}
EOF

CX_BOUNDARY="${work}/rollout-2026-11-28T12-02-00-33333333-3333-3333-3333-333333333333.jsonl"
cat >"${CX_BOUNDARY}" <<'EOF'
{"timestamp":"2026-11-28T12:02:00Z","type":"session_meta","payload":{"id":"cx-boundary-2","cwd":"/repo/app"}}
{"timestamp":"2026-11-28T12:02:01Z","type":"turn_context","payload":{"model":"gpt-5.4"}}
{"timestamp":"2026-11-28T12:02:02Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"Turn 1"}]}}
{"timestamp":"2026-11-28T12:02:03Z","type":"token_usage_record","payload":{"usage":{"input_tokens":1000,"cached_input_tokens":400,"output_tokens":100}}}
{"timestamp":"2026-11-28T12:02:04Z","type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Turn 1 done"}]}}
{"timestamp":"2026-11-28T12:02:10Z","type":"turn_context","payload":{"model":"gpt-5.4"}}
{"timestamp":"2026-11-28T12:02:11Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"Turn 2 identical usage"}]}}
{"timestamp":"2026-11-28T12:02:12Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":2000,"cached_input_tokens":800,"output_tokens":200},"last_token_usage":{"input_tokens":1000,"cached_input_tokens":400,"output_tokens":100}}}}
{"timestamp":"2026-11-28T12:02:13Z","type":"response_item","payload":{"type":"function_call","call_id":"fc1","name":"read_file","arguments":"{\"path\":\"/repo/a.py\"}"}}
{"timestamp":"2026-11-28T12:02:14Z","type":"token_usage_record","payload":{"usage":{"input_tokens":1000,"cached_input_tokens":400,"output_tokens":100}}}
{"timestamp":"2026-11-28T12:02:15Z","type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Turn 2 done"}]}}
EOF

MUSE_ANT="${work}/muse-anthropic-1"
mkdir -p "${MUSE_ANT}"
cat >"${MUSE_ANT}/session.jsonl" <<'EOF'
{"recorded_at":"2026-11-28T12:00:00Z","stream":{"id":"muse-anthropic-1"},"payload_type":"run.model.configured","payload":{"record":{"model_id":"claude-sonnet-4-5"}}}
{"recorded_at":"2026-11-28T12:00:01Z","stream":{"id":"muse-anthropic-1"},"payload_type":"runtime.user_intent.accepted","payload":{"record":{"text":"Analyze Anthropic cache"}}}
{"recorded_at":"2026-11-28T12:00:05Z","stream":{"id":"muse-anthropic-1"},"payload_type":"runtime.session","payload":{"event":{"kind":"model_completed","usage":{"input_tokens":2000,"output_tokens":80,"cache_read_tokens":500,"cache_write_tokens":200}}}}
{"recorded_at":"2026-11-28T12:00:10Z","stream":{"id":"muse-anthropic-1"},"payload_type":"runtime.session","payload":{"event":{"kind":"model_completed","usage":{"input_tokens":100,"output_tokens":60,"cache_read_tokens":2500,"cache_write_tokens":100}}}}
EOF

MUSE_INC="${work}/muse-inclusive-1"
mkdir -p "${MUSE_INC}"
cat >"${MUSE_INC}/session.jsonl" <<'EOF'
{"recorded_at":"2026-11-28T12:05:00Z","stream":{"id":"muse-inclusive-1"},"payload_type":"run.model.configured","payload":{"record":{"model_id":"muse-spark-1.3"}}}
{"recorded_at":"2026-11-28T12:05:01Z","stream":{"id":"muse-inclusive-1"},"payload_type":"runtime.user_intent.accepted","payload":{"record":{"text":"Analyze inclusive cache"}}}
{"recorded_at":"2026-11-28T12:05:05Z","stream":{"id":"muse-inclusive-1"},"payload_type":"runtime.session","payload":{"event":{"kind":"model_completed","usage":{"input_tokens":1000,"output_tokens":80,"cache_read_tokens":600,"cache_write_tokens":150}}}}
{"recorded_at":"2026-11-28T12:05:10Z","stream":{"id":"muse-inclusive-1"},"payload_type":"runtime.session","payload":{"event":{"kind":"model_completed","usage":{"prompt_tokens":1200,"completion_tokens":50,"cached_tokens":800}}}}
EOF

MUSE_PROOF="${work}/muse-session-proof-1"
mkdir -p "${MUSE_PROOF}"
cat >"${MUSE_PROOF}/session.jsonl" <<'EOF'
{"recorded_at":"2026-11-28T12:10:00Z","stream":{"id":"muse-session-proof-1"},"payload_type":"run.model.configured","payload":{"record":{"model_id":"muse-wonder"}}}
{"recorded_at":"2026-11-28T12:10:01Z","stream":{"id":"muse-session-proof-1"},"payload_type":"runtime.user_intent.accepted","payload":{"record":{"text":"Check session-level consistency"}}}
{"recorded_at":"2026-11-28T12:10:05Z","stream":{"id":"muse-session-proof-1"},"payload_type":"runtime.session","payload":{"event":{"kind":"model_completed","usage":{"input_tokens":2000,"output_tokens":80,"cache_read_tokens":500,"cache_write_tokens":200}}}}
{"recorded_at":"2026-11-28T12:10:10Z","stream":{"id":"muse-session-proof-1"},"payload_type":"runtime.session","payload":{"event":{"kind":"model_completed","usage":{"input_tokens":100,"output_tokens":60,"cache_read_tokens":4000,"cache_write_tokens":300}}}}
EOF

if python3 -B - "${LIB}" "${CX_MIX}" "${CX_INTERLEAVED}" "${CX_BOUNDARY}" "${MUSE_ANT}/session.jsonl" "${MUSE_INC}/session.jsonl" "${MUSE_PROOF}/session.jsonl" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
from debrief_extract_codex import extract_session as ex_codex
from debrief_extract_muse import _parse_muse_usage, extract_session as ex_muse

cx, _ = ex_codex(sys.argv[2], 1000.0)
assert cx["meta_version"] == 13, cx["meta_version"]
assert cx["tokens_in_total"] == 9000 and cx["tokens_in"] == 9000, cx
assert cx["tokens_cache_read"] == 7000 and cx["tokens_input_fresh"] == 2000 and cx["tokens_cache_write"] == 0, cx
assert cx["tokens_out"] == 550, cx
# Zero-token initial & mid-session token_count heartbeats MUST NOT inflate turns beyond 5
assert cx["session_models"] == {"gpt-5.4": 5}, cx["session_models"]
assert cx["tokens_by_model"]["gpt-5.4"]["turns"] == 5, cx["tokens_by_model"]

# Interleaved response_item message between token_usage_record and mirror token_count MUST dedup to 1 turn
cxi, _ = ex_codex(sys.argv[3], 1000.0)
assert cxi["tokens_in_total"] == 1000 and cxi["tokens_in"] == 1000, cxi
assert cxi["tokens_input_fresh"] == 600 and cxi["tokens_cache_read"] == 400 and cxi["tokens_cache_write"] == 0, cxi
assert cxi["tokens_out"] == 100, cxi
assert cxi["session_models"] == {"gpt-5.4": 1}, cxi["session_models"]
assert cxi["tokens_by_model"]["gpt-5.4"]["turns"] == 1, cxi["tokens_by_model"]

# Turn boundary (turn_context) MUST reset mirror state so identical usage in turn 2 counts as turn 2,
# while an interleaved response_item function_call inside turn 2 still deduplicates its mirror
cxb, _ = ex_codex(sys.argv[4], 1000.0)
assert cxb["tokens_in_total"] == 2000 and cxb["tokens_in"] == 2000, cxb
assert cxb["tokens_input_fresh"] == 1200 and cxb["tokens_cache_read"] == 800 and cxb["tokens_cache_write"] == 0, cxb
assert cxb["tokens_out"] == 200, cxb
assert cxb["session_models"] == {"gpt-5.4": 2}, cxb["session_models"]
assert cxb["tokens_by_model"]["gpt-5.4"]["turns"] == 2, cxb["tokens_by_model"]

# Session A: Anthropic-backed Muse (claude-sonnet-4-5)
# Turn 1 has raw_in=2000 >= cr(500)+cw(200) -> MUST be exclusive (fresh=2000, cr=500, cw=200, total_in=2700)
# Turn 2: fresh=100, cr=2500, cw=100, total_in=2700
ma, _ = ex_muse(sys.argv[5], 1000.0)
assert ma["meta_version"] == 13, ma["meta_version"]
assert ma["tokens_input_fresh"] == 2100, ma
assert ma["tokens_cache_read"] == 3000, ma
assert ma["tokens_cache_write"] == 300, ma
assert ma["tokens_in_total"] == 5400 and ma["tokens_in"] == 5400, ma
assert ma["tokens_out"] == 140, ma
assert ma["session_models"] == {"claude-sonnet-4-5": 2}, ma["session_models"]

# Session B: Muse inclusive / OpenAI-backed (muse-spark-1.3)
# Turn 1: input_tokens=1000, cr=600, cw=150 -> inclusive (fresh=250, cr=600, cw=150, total_in=1000)
# Turn 2: prompt_tokens=1200, cached_tokens=800 -> inclusive (fresh=400, cr=800, cw=0, total_in=1200)
mb, _ = ex_muse(sys.argv[6], 1000.0)
assert mb["meta_version"] == 13, mb["meta_version"]
assert mb["tokens_input_fresh"] == 650, mb
assert mb["tokens_cache_read"] == 1400, mb
assert mb["tokens_cache_write"] == 150, mb
assert mb["tokens_in_total"] == 2200 and mb["tokens_in"] == 2200, mb
assert mb["tokens_out"] == 130, mb
assert mb["session_models"] == {"muse-spark-1.3": 2}, mb["session_models"]

# Session C: non-Claude model where Turn 2 proves exclusive (100 < 4300) -> Turn 1 (2000 >= 700) ALSO exclusive
mp, _ = ex_muse(sys.argv[7], 1000.0)
assert mp["tokens_input_fresh"] == 2100, mp
assert mp["tokens_cache_read"] == 4500, mp
assert mp["tokens_cache_write"] == 500, mp
assert mp["tokens_in_total"] == 7100 and mp["tokens_in"] == 7100, mp
assert mp["session_models"] == {"muse-wonder": 2}, mp["session_models"]

# Direct total_tokens disambiguation checks
assert _parse_muse_usage({"input_tokens": 2000, "output_tokens": 80, "cache_read_tokens": 500, "cache_write_tokens": 200, "total_tokens": 2780}) == (2000, 80, 500, 200)
assert _parse_muse_usage({"input_tokens": 1000, "output_tokens": 80, "cache_read_tokens": 600, "cache_write_tokens": 150, "total_tokens": 1080}, exclusive=True) == (250, 80, 600, 150)
PY
then
	ok "Codex ignores zero-token heartbeats, deduplicates interleaved mirrors across response_item, resets on turn_context, and Muse keeps exclusive vs inclusive consistent"
else
	no "Codex zero-token heartbeat guard and Muse session-consistent cache accounting"
fi

# ---------------------------------------------------------------------------
# 5. All 7 extractors emit canonical fields + uniform turn-based session_models
# ---------------------------------------------------------------------------
AGY_P="${work}/agy/brain/conv-3turn/.system_generated/logs/transcript.jsonl"
mkdir -p "$(dirname "${AGY_P}")"
cat >"${AGY_P}" <<'EOF'
{"created_at":"2026-11-28T13:00:00Z","type":"USER_INPUT","text":"Three turns"}
{"created_at":"2026-11-28T13:00:05Z","type":"PLANNER_RESPONSE","model":"gemini-2.5-pro","input_tokens":300,"output_tokens":50,"cache_read_tokens":1000}
{"created_at":"2026-11-28T13:00:10Z","type":"PLANNER_RESPONSE","model":"gemini-2.5-pro","input_tokens":200,"output_tokens":40,"cache_read_tokens":1200}
{"created_at":"2026-11-28T13:00:15Z","type":"PLANNER_RESPONSE","model":"gemini-2.5-pro","input_tokens":100,"output_tokens":30,"cache_read_tokens":1500}
EOF

OC_DB="${work}/oc-turns.db"
if python3 -B - "${LIB}" "${CL_4}" "${CX_MIX}" "${OC_DB}" "${AGY_P}" "${MUSE_ANT}/session.jsonl" "${PI_1}" "${CUR_OAI}" <<'PY'
import json, sqlite3, sys
sys.path.insert(0, sys.argv[1])
import debrief_extract_claude as ex_cl
import debrief_extract_codex as ex_cx
import debrief_extract_opencode as ex_oc
import debrief_extract_agy as ex_agy
import debrief_extract_muse as ex_mu
import debrief_extract_pi as ex_pi
import debrief_extract_cursor as ex_cu

con = sqlite3.connect(sys.argv[4])
con.execute("CREATE TABLE session_v2 (id TEXT, parent_id TEXT, directory TEXT, model TEXT, time_created INTEGER, time_updated INTEGER, tokens_input INTEGER, tokens_output INTEGER, tokens_cache_read INTEGER, tokens_cache_write INTEGER)")
con.execute("CREATE TABLE session_message (session_id TEXT, seq INTEGER, type TEXT, time_created INTEGER, data TEXT)")
con.execute("INSERT INTO session_v2 VALUES ('oc-2t', NULL, '/repo/app', 'claude-sonnet-4-6', 1764320000000, 1764320060000, 0, 0, 0, 0)")
con.execute("INSERT INTO session_message VALUES ('oc-2t', 1, 'assistant', 1764320005000, ?)", (json.dumps({"model": "claude-sonnet-4-6", "tokens": {"input": 200, "output": 50, "cache": {"read": 800, "write": 100}}, "content": [{"type": "text", "text": "t1"}]}),))
con.execute("INSERT INTO session_message VALUES ('oc-2t', 2, 'assistant', 1764320010000, ?)", (json.dumps({"model": "claude-sonnet-4-6", "tokens": {"input": 100, "output": 40, "cache": {"read": 900, "write": 0}}, "content": [{"type": "text", "text": "t2"}]}),))
con.commit()
con.close()

results = [
    (ex_cl.extract_session(sys.argv[2], 1000.0)[0], {"claude-opus-4-6": 1}),
    (ex_cx.extract_session(sys.argv[3], 1000.0)[0], {"gpt-5.4": 5}),
    (ex_oc.extract_session(f"{sys.argv[4]}#v2:oc-2t", 1000.0)[0], {"claude-sonnet-4-6": 2}),
    (ex_agy.extract_session(sys.argv[5], 1000.0, {})[0], {"gemini-2.5-pro": 3}),
    (ex_mu.extract_session(sys.argv[6], 1000.0)[0], {"claude-sonnet-4-5": 2}),
    (ex_pi.extract_session(sys.argv[7], 1000.0)[0], {"claude-sonnet-4-6": 2}),
    (ex_cu.extract_session(sys.argv[8], 1000.0)[0], {"gpt-5.2": 2}),
]

CANON = {"tokens_input_fresh", "tokens_cache_read", "tokens_cache_write", "tokens_in_total", "tokens_in", "tokens_out"}
for meta, want_models in results:
    h = meta["harness"]
    assert meta["meta_version"] == 13, (h, meta["meta_version"])
    assert CANON <= set(meta), (h, CANON - set(meta))
    assert meta["tokens_in"] == meta["tokens_in_total"], (h, meta)
    assert meta["tokens_input_fresh"] + meta["tokens_cache_read"] + meta["tokens_cache_write"] == meta["tokens_in_total"], (h, meta)
    assert meta["session_models"] == want_models, (h, meta["session_models"], want_models)
PY
then
	ok "all 7 extractors emit canonical disjoint token fields and turn-accurate session_models"
else
	no "7-extractor canonical fields and session_models parity"
fi

# ---------------------------------------------------------------------------
# 6. Per-Harness Activity renders non-zero total tokens for skill-free harness
# ---------------------------------------------------------------------------
AGG_CACHE="${work}/agg-cache"
mkdir -p "${AGG_CACHE}/meta" "${AGG_CACHE}/facets"
python3 -B - "${AGG_CACHE}/meta" <<'PY'
import json, os, sys

mdir = sys.argv[1]
now = 1795800000
# Skill-free Codex harness burning 50M input + 1.2M output tokens
json.dump({
    "meta_version": 12, "id": "cx-big", "harness": "codex", "project": "/repo/app",
    "first_ts": "2026-11-28T10:00:00Z", "last_ts": "2026-11-28T10:30:00Z",
    "first_epoch": now - 1800, "last_epoch": now, "source_mtime": now,
    "duration_minutes": 30.0, "prompts": 12, "assistant_messages": 15,
    "tools": {"exec": 20}, "tool_calls": 20, "errors": {}, "error_categories": {},
    "languages": {"Python": 5}, "skill_loads": [], "subagents": 0, "subagent_roles": {},
    "session_models": {"gpt-5.4": 15}, "response_gaps": [], "message_hours": {"10": 12},
    "tokens_input_fresh": 5_000_000, "tokens_cache_read": 45_000_000, "tokens_cache_write": 0,
    "tokens_in_total": 50_000_000, "tokens_in": 50_000_000, "tokens_out": 1_200_000,
    "post_load_attribution": {}, "interjection_reasons": {},
}, open(os.path.join(mdir, "codex__cx-big.json"), "w", encoding="utf-8"))

# Skill-bearing Claude harness
json.dump({
    "meta_version": 12, "id": "cl-sk", "harness": "claude", "project": "/repo/app",
    "first_ts": "2026-11-28T11:00:00Z", "last_ts": "2026-11-28T11:10:00Z",
    "first_epoch": now - 600, "last_epoch": now, "source_mtime": now,
    "duration_minutes": 10.0, "prompts": 3, "assistant_messages": 4,
    "tools": {"Read": 4}, "tool_calls": 4, "errors": {}, "error_categories": {},
    "languages": {"Python": 2}, "skill_loads": ["code-review"], "subagents": 0, "subagent_roles": {},
    "session_models": {"claude-sonnet-4-6": 4}, "response_gaps": [], "message_hours": {"11": 3},
    "tokens_input_fresh": 200_000, "tokens_cache_read": 1_800_000, "tokens_cache_write": 0,
    "tokens_in_total": 2_000_000, "tokens_in": 2_000_000, "tokens_out": 100_000,
    "post_load_attribution": {"code-review": {"tokens_in": 2_000_000.0, "tokens_out": 100_000.0, "tokens_cache_read": 1_800_000.0, "tokens_cache_write": 0.0, "errors": 0.0}},
    "interjection_reasons": {},
}, open(os.path.join(mdir, "claude__cl-sk.json"), "w", encoding="utf-8"))
PY

printf '{"headline":"Token accounting check","at_a_glance":{"whats_working":"All tokens visible."}}\n' >"${work}/syn.json"
bash "${DEBRIEF}" aggregate --all-time --harness codex,claude \
	--cache-dir "${AGG_CACHE}" --log "${work}/no-log.jsonl" --out "${work}/agg.json" >/dev/null
bash "${DEBRIEF}" render --aggregate "${work}/agg.json" --synthesis "${work}/syn.json" --out "${work}/report.html" --no-snapshot >/dev/null

if python3 -B - "${work}/agg.json" "${work}/report.html" <<'PY'
import json, re, sys

agg = json.load(open(sys.argv[1], encoding="utf-8"))
html = open(sys.argv[2], encoding="utf-8").read()

bh = agg["by_harness"]
assert bh["codex"]["tokens_in"] == 50_000_000 and bh["codex"]["tokens_out"] == 1_200_000, bh["codex"]
assert bh["codex"]["attributed_tokens_in"] == 0.0 and bh["codex"]["attributed_tokens_out"] == 0.0, bh["codex"]
assert bh["claude"]["tokens_in"] == 2_000_000 and bh["claude"]["tokens_out"] == 100_000, bh["claude"]
assert bh["claude"]["attributed_tokens_in"] == 2_000_000.0, bh["claude"]

m = re.search(r'Per-Harness Activity.*?</table>', html, re.S)
assert m, "Per-Harness Activity table missing"
tbl = m.group(0)
assert "50.0M in / 1.2M out" in tbl and "(0% attr)" in tbl, tbl
assert "2.0M in / 100.0k out" in tbl and "(100% attr)" in tbl, tbl
assert "0 in / 0 out" not in tbl, tbl
PY
then
	ok "Per-Harness Activity renders 50.0M total tokens (0% attr) for skill-free harness instead of 0 in / 0 out"
else
	no "Per-Harness Activity total token rendering"
fi

echo "PASS test-debrief-token-accounting: ${PASS} passed, ${FAIL} failed"
[ "${FAIL}" -eq 0 ]
