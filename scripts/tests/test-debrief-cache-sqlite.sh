#!/usr/bin/env bash
# Hermetic regression & scale tests for Wave C2:
# 1. Cursor _looks_like_cursor(): "type":"message"/"user"/"assistant" + 1 corrupt line tolerance
#    while rejecting Claude/Codex/Pi/AGY/Muse/unrelated JSONL.
# 2. Muse _skill_from_read_skill(): path-segment extraction (skills/<name>, core/<name>, .../SKILL.md)
#    and generic container rejection ("skills", "skill", ".", "..").
# 3. Stage 1 cache invalidation: --aliases / DEBRIEF_MODEL_TIERS_FILE config_hash,
#    backward mtime (clock skew/restore) & size invalidation, claude-native-facets expiration,
#    and single canonical meta file (no duplicate cand_id alias orphan).
# 4. SQLite meta_index.db: O(window) warm aggregate over 1,010 metas (1,000 ancient touched + 10 recent),
#    synthetic drop-in & deletion sync, header-sniff source_files cache, and corrupt/read-only resilience.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
LIB="${ROOT}/scripts/lib"
DEBRIEF="${ROOT}/scripts/debrief.sh"

work="$(mktemp -d)"
trap 'chmod -R u+w "${work}" 2>/dev/null || true; rm -rf "${work}"' EXIT

PASS=0
FAIL=0
ok() { echo "ok - $1"; PASS=$((PASS + 1)); }
no() { echo "FAIL - $1"; FAIL=$((FAIL + 1)); }

# ---------------------------------------------------------------------------
# 1. Cursor _looks_like_cursor(): message/user/assistant types + corrupt line tolerance
# ---------------------------------------------------------------------------
CUR_DIR="${work}/cursor-samples"
mkdir -p "${CUR_DIR}"

cat >"${CUR_DIR}/cur-type-message.jsonl" <<'EOF'
{"type":"message","role":"user","timestamp":"2026-11-26T12:00:00Z","message":{"content":[{"type":"text","text":"Hello Cursor"}]}}
{"type":"message","role":"assistant","timestamp":"2026-11-26T12:00:05Z","model":"claude-sonnet-4-5","message":{"content":[{"type":"text","text":"Hi there"}]}}
EOF

cat >"${CUR_DIR}/cur-type-role.jsonl" <<'EOF'
{"type":"user","role":"user","timestamp":"2026-11-26T12:00:00Z","content":"Run tests"}
{"type":"assistant","role":"assistant","timestamp":"2026-11-26T12:00:05Z","content":"Done"}
EOF

cat >"${CUR_DIR}/cur-one-corrupt.jsonl" <<'EOF'
{truncated corrupt json line
{"role":"user","timestamp":"2026-11-26T12:00:00Z","message":{"content":[{"type":"text","text":"Valid line after corrupt line"}]}}
{"role":"assistant","timestamp":"2026-11-26T12:00:05Z","content":"Recovered cleanly"}
EOF

cat >"${CUR_DIR}/all-corrupt.jsonl" <<'EOF'
{bad line 1
not json at all
[1, 2, 3]
EOF

cat >"${CUR_DIR}/claude-markers.jsonl" <<'EOF'
{"type":"user","role":"user","parentUuid":"p-1","sessionId":"s-1","content":"Claude with role"}
EOF

cat >"${CUR_DIR}/claude-classic.jsonl" <<'EOF'
{"type":"user","message":{"role":"user","content":"Classic Claude"}}
EOF

cat >"${CUR_DIR}/codex-foreign.jsonl" <<'EOF'
{"type":"session_meta","payload":{"id":"cx-1"}}
{"type":"response_item","payload":{"type":"message","role":"user"}}
EOF

cat >"${CUR_DIR}/pi-foreign-msg.jsonl" <<'EOF'
{"type":"message","id":"m1","parentId":"p0","message":{"role":"user","content":[{"type":"text","text":"Pi msg"}]}}
EOF

cat >"${CUR_DIR}/pi-foreign-hdr.jsonl" <<'EOF'
{"type":"session","version":3,"id":"pi-1"}
EOF

cat >"${CUR_DIR}/corrupt-then-claude.jsonl" <<'EOF'
{corrupt line 1
{"type":"user","uuid":"u-1","message":{"role":"user","content":"Still Claude"}}
EOF

python3 -B - "${LIB}" "${CUR_DIR}" <<'PY' && ok "Cursor _looks_like_cursor accepts type=message/user/assistant & 1 corrupt line while rejecting foreign harnesses" || no "Cursor _looks_like_cursor"
import os, sys
sys.path.insert(0, sys.argv[1])
import debrief_extract_cursor as EX

d = sys.argv[2]
for good in ("cur-type-message.jsonl", "cur-type-role.jsonl", "cur-one-corrupt.jsonl"):
    assert EX._looks_like_cursor(os.path.join(d, good)) is True, f"should accept {good}"

for bad in (
    "all-corrupt.jsonl",
    "claude-markers.jsonl",
    "claude-classic.jsonl",
    "codex-foreign.jsonl",
    "pi-foreign-msg.jsonl",
    "pi-foreign-hdr.jsonl",
    "corrupt-then-claude.jsonl",
):
    assert EX._looks_like_cursor(os.path.join(d, bad)) is False, f"should reject {bad}"

m, _ = EX.extract_session(os.path.join(d, "cur-type-message.jsonl"), 1795608005.0)
assert m["prompts"] == 1 and m["assistant_messages"] == 1, m
m2, _ = EX.extract_session(os.path.join(d, "cur-one-corrupt.jsonl"), 1795608005.0)
assert m2["prompts"] == 1 and m2["assistant_messages"] == 1, m2
PY

# ---------------------------------------------------------------------------
# 2. Muse _skill_from_read_skill(): path segments & generic container rejection
# ---------------------------------------------------------------------------
MUSE_SESS="${work}/muse-sess/sess-skill/session.jsonl"
mkdir -p "$(dirname "${MUSE_SESS}")"
cat >"${MUSE_SESS}" <<'EOF'
{"record_type":"event","payload_type":"runtime.user_intent.accepted","recorded_at":1795608000000000,"stream":{"id":"sess-skill","kind":"x"},"payload":{}}
{"record_type":"event","payload_type":"runtime.session","recorded_at":1795608001000000,"stream":{"id":"sess-skill","kind":"x"},"payload":{"event":{"kind":"assistant_tool_calls_committed","tool_calls":[{"call_id":"c1","name":"read_skill","args":"{\"name\":\"skills/golang-engineering\"}"},{"call_id":"c2","name":"read_skill","args":"{\"name\":\"core/postgres-rigor\"}"},{"call_id":"c3","name":"read_skill","args":"{\"name\":\"skills\"}"}]}}}
{"record_type":"event","payload_type":"tool_batch.effect.started","recorded_at":1795608001000000,"stream":{"id":"sess-skill","kind":"x"},"payload":{"record":{"kind":"started","call_id":"c1","tool_name":"read_skill"}}}
{"record_type":"event","payload_type":"tool_batch.effect.terminal","recorded_at":1795608002000000,"stream":{"id":"sess-skill","kind":"x"},"payload":{"record":{"kind":"terminal","call_id":"c1","outcome":{"kind":"completed"}}}}
{"record_type":"event","payload_type":"tool_batch.effect.started","recorded_at":1795608002000000,"stream":{"id":"sess-skill","kind":"x"},"payload":{"record":{"kind":"started","call_id":"c2","tool_name":"read_skill"}}}
{"record_type":"event","payload_type":"tool_batch.effect.terminal","recorded_at":1795608003000000,"stream":{"id":"sess-skill","kind":"x"},"payload":{"record":{"kind":"terminal","call_id":"c2","outcome":{"kind":"completed"}}}}
{"record_type":"event","payload_type":"tool_batch.effect.started","recorded_at":1795608003000000,"stream":{"id":"sess-skill","kind":"x"},"payload":{"record":{"kind":"started","call_id":"c3","tool_name":"read_skill"}}}
{"record_type":"event","payload_type":"tool_batch.effect.terminal","recorded_at":1795608004000000,"stream":{"id":"sess-skill","kind":"x"},"payload":{"record":{"kind":"terminal","call_id":"c3","outcome":{"kind":"completed"}}}}
EOF

python3 -B - "${LIB}" "${MUSE_SESS}" <<'PY' && ok "Muse _skill_from_read_skill resolves nested paths & SKILL.md without phantom 'skills'" || no "Muse _skill_from_read_skill"
import sys
sys.path.insert(0, sys.argv[1])
import debrief_extract_muse as EX

assert EX._skill_from_read_skill("skills/golang-engineering") == "golang-engineering"
assert EX._skill_from_read_skill("core/postgres-rigor") == "postgres-rigor"
assert EX._skill_from_read_skill("skills/golang-engineering/SKILL.md") == "golang-engineering"
assert EX._skill_from_read_skill("skills/golang-engineering/skill.md") == "golang-engineering"
assert EX._skill_from_read_skill("golang-engineering") == "golang-engineering"
assert EX._skill_from_read_skill({"name": "skills/golang-engineering"}) == "golang-engineering"
assert EX._skill_from_read_skill('{"name": "core/postgres-rigor"}') == "postgres-rigor"
assert EX._skill_from_read_skill('{"name": "/repo/skills/golang-engineering/SKILL.md"}') == "golang-engineering"

for bad in ("skills", "skill", ".", "..", "skills/SKILL.md", "SKILL.md", "", "{bad json", {"other": "x"}):
    assert EX._skill_from_read_skill(bad) == "", f"expected empty for {bad!r}"

meta, _ = EX.extract_session(sys.argv[2], 1795608004.0)
assert sorted(meta["skill_loads"]) == ["golang-engineering", "postgres-rigor"], meta["skill_loads"]
assert "skills" not in meta["skill_loads"], meta["skill_loads"]
PY

# ---------------------------------------------------------------------------
# 3. Cache invalidation: aliases, model tiers, backward mtime, claude-native-facets, single canonical file
# ---------------------------------------------------------------------------
INV_ROOT="${work}/inv-transcripts"
INV_CACHE="${work}/inv-cache"
INV_OUT="${work}/inv-out"
INV_FACETS="${work}/inv-claude-facets"
mkdir -p "${INV_ROOT}/claude/proj-inv" "${INV_ROOT}/pi/proj-pi" "${INV_CACHE}" "${INV_OUT}" "${INV_FACETS}"

CL_FILE="${INV_ROOT}/claude/proj-inv/canon-claude-001.jsonl"
cat >"${CL_FILE}" <<'EOF'
{"type":"user","message":{"role":"user","content":[{"type":"text","text":"Check skill alias and model tier"}]},"timestamp":"2026-11-25T10:00:00.000Z","sessionId":"canon-claude-001"}
{"type":"assistant","message":{"role":"assistant","model":"custom-router-x1","usage":{"input_tokens":100,"output_tokens":50},"content":[{"type":"tool_use","id":"t1","name":"Skill","input":{"skill":"old-sk-name"}},{"type":"tool_use","id":"t2","name":"Read","input":{"file_path":"a.py"}},{"type":"tool_use","id":"t3","name":"Read","input":{"file_path":"b.py"}}]},"timestamp":"2026-11-25T10:00:10.000Z","sessionId":"canon-claude-001"}
{"type":"user","message":{"role":"user","content":[{"type":"text","text":"Looks good"}]},"timestamp":"2026-11-25T10:00:20.000Z","sessionId":"canon-claude-001"}
EOF

# Pi transcript where cand_id (filename-alias) != meta["id"] (canon-pi-001)
PI_FILE="${INV_ROOT}/pi/proj-pi/2026-11-25T10-00-00-000Z_filename-alias.jsonl"
cat >"${PI_FILE}" <<'EOF'
{"type":"session","version":3,"id":"canon-pi-001","timestamp":"2026-11-25T10:00:00.000Z","cwd":"/repo/inv"}
{"type":"message","id":"m1","parentId":"e0","timestamp":"2026-11-25T10:00:01.000Z","message":{"role":"user","content":[{"type":"text","text":"Hello Pi"}]}}
{"type":"message","id":"m2","parentId":"m1","timestamp":"2026-11-25T10:00:02.000Z","message":{"role":"assistant","model":"deepseek-v4-flash","content":[{"type":"text","text":"Hi"}]}}
EOF

# Native facet written AFTER transcript (initially fresh)
cat >"${INV_FACETS}/canon-claude-001.json" <<'EOF'
{"session_id":"canon-claude-001","underlying_goal":"Check cache","goal_categories":{"testing":1},"outcome":"fully_achieved","user_satisfaction_counts":{"satisfied":1},"friction_counts":{},"primary_success":"good_debugging","session_type":"single_task","brief_summary":"Initial native facet."}
EOF

ALIASES_A="${work}/aliases-a.tsv"
ALIASES_B="${work}/aliases-b.tsv"
printf 'old-sk-name\tskill-alpha\n' >"${ALIASES_A}"
printf 'old-sk-name\tskill-beta\n' >"${ALIASES_B}"

TIERS_A="${work}/tiers-a.json"
printf '{"custom-router-x1": "fast"}\n' >"${TIERS_A}"

# Pre-seed a stale legacy alias duplicate for Pi to prove prepare cleans it up and writes only canonical file
mkdir -p "${INV_CACHE}/meta" "${INV_CACHE}/digests"
printf '{"harness":"pi","id":"canon-pi-001","stale":true}\n' >"${INV_CACHE}/meta/pi__filename-alias.json"
printf '{"harness":"pi","session_id":"canon-pi-001"}\n' >"${INV_CACHE}/digests/pi__filename-alias.json"

# Ensure transcript mtime is strictly older than native facet mtime
python3 -B - "${CL_FILE}" "${INV_FACETS}/canon-claude-001.json" <<'PY'
import os, sys, time
now = time.time()
os.utime(sys.argv[1], (now - 120, now - 120))
os.utime(sys.argv[2], (now - 60, now - 60))
PY

# Run 1: aliases A + tiers A for claude and pi (each with its own transcript root)
prep1="$(DEBRIEF_MODEL_TIERS_FILE="${TIERS_A}" bash "${DEBRIEF}" prepare --all-time --harness claude \
	--cache-dir "${INV_CACHE}" --out-dir "${INV_OUT}" \
	--claude-facets-dir "${INV_FACETS}" \
	--aliases "${ALIASES_A}" \
	--transcript-root "${INV_ROOT}/claude")"
DEBRIEF_MODEL_TIERS_FILE="${TIERS_A}" bash "${DEBRIEF}" prepare --all-time --harness pi \
	--cache-dir "${INV_CACHE}" --out-dir "${INV_OUT}" \
	--aliases "${ALIASES_A}" \
	--transcript-root "${INV_ROOT}/pi" >/dev/null

python3 -B - "${LIB}" "${prep1}" "${INV_CACHE}" "${PI_FILE}" <<'PY' && ok "Single canonical meta file (no alias duplicate), SQLite source_path cache hit, config_hash, and fresh claude-native-facets" || no "Initial prepare cache checks"
import json, os, sqlite3, sys
sys.path.insert(0, sys.argv[1])
import debrief_extract_pi as EX_PI
import debrief_pipeline as PIP

m = json.loads(sys.argv[2])
cdir = sys.argv[3]
pi_file = sys.argv[4]
assert m["facets_already_cached"] == 1 and m["facets_queued"] == 0, m

meta_files = sorted(f for f in os.listdir(os.path.join(cdir, "meta")) if f.endswith(".json"))
assert meta_files == ["claude__canon-claude-001.json", "pi__canon-pi-001.json"], f"unexpected meta files: {meta_files}"
assert not os.path.exists(os.path.join(cdir, "digests", "pi__filename-alias.json"))

cm = json.load(open(os.path.join(cdir, "meta", "claude__canon-claude-001.json")))
assert cm["skill_loads"] == ["skill-alpha"], cm["skill_loads"]
assert cm["model_tier"] == "fast", cm["model_tier"]
assert cm.get("cache_config_hash") and len(cm["cache_config_hash"]) == 16, cm

con = sqlite3.connect(os.path.join(cdir, "meta_index.db"))
rows = sorted(con.execute("SELECT harness, session_id, config_hash FROM meta_entries").fetchall())
con.close()
assert len(rows) == 2 and rows[1][0] == "pi" and rows[1][1] == "canon-pi-001", rows

# Prove second _load_or_extract for Pi (cand_id != meta["id"]) hits SQLite source_path index with 0 re-extractions!
orig_extract = EX_PI.extract_session
extract_calls = []
def fail_extract(*a, **kw):
    extract_calls.append(a)
    return orig_extract(*a, **kw)
EX_PI.extract_session = fail_extract
try:
    pm_cfg = json.load(open(os.path.join(cdir, "meta", "pi__canon-pi-001.json")))["cache_config_hash"]
    pm2, _ = PIP._load_or_extract("pi", pi_file, os.path.getmtime(pi_file), cdir, {}, config_hash=pm_cfg)
    assert pm2["id"] == "canon-pi-001"
    assert len(extract_calls) == 0, f"expected 0 Pi re-extractions on index hit, got {len(extract_calls)}"
finally:
    EX_PI.extract_session = orig_extract
PY

# Run 2: Change --aliases to B -> must invalidate cache and re-extract with skill-beta
DEBRIEF_MODEL_TIERS_FILE="${TIERS_A}" bash "${DEBRIEF}" prepare --all-time --harness claude \
	--cache-dir "${INV_CACHE}" --out-dir "${INV_OUT}" \
	--claude-facets-dir "${INV_FACETS}" \
	--aliases "${ALIASES_B}" \
	--transcript-root "${INV_ROOT}/claude" >/dev/null

python3 -B - "${INV_CACHE}/meta/claude__canon-claude-001.json" <<'PY' && ok "Changing --aliases invalidates cache_config_hash and re-extracts immediately" || no "--aliases invalidation"
import json, sys
cm = json.load(open(sys.argv[1]))
assert cm["skill_loads"] == ["skill-beta"], cm["skill_loads"]
PY

# Run 3: Modify DEBRIEF_MODEL_TIERS_FILE contents -> must invalidate cache and update model_tier to frontier
printf '{"custom-router-x1": "frontier"}\n' >"${TIERS_A}"
DEBRIEF_MODEL_TIERS_FILE="${TIERS_A}" bash "${DEBRIEF}" prepare --all-time --harness claude \
	--cache-dir "${INV_CACHE}" --out-dir "${INV_OUT}" \
	--claude-facets-dir "${INV_FACETS}" \
	--aliases "${ALIASES_B}" \
	--transcript-root "${INV_ROOT}/claude" >/dev/null

python3 -B - "${INV_CACHE}/meta/claude__canon-claude-001.json" <<'PY' && ok "Changing DEBRIEF_MODEL_TIERS_FILE invalidates cache_config_hash and re-extracts immediately" || no "DEBRIEF_MODEL_TIERS_FILE invalidation"
import json, sys
cm = json.load(open(sys.argv[1]))
assert cm["model_tier"] == "frontier", cm["model_tier"]
PY

# Run 4: Backward mtime shift (clock skew / restored older file) MUST re-extract (no cached_mt > mtime skip trap)
cat >"${CL_FILE}" <<'EOF'
{"type":"user","message":{"role":"user","content":[{"type":"text","text":"Restored older version"}]},"timestamp":"2026-11-25T10:00:00.000Z","sessionId":"canon-claude-001"}
{"type":"assistant","message":{"role":"assistant","model":"custom-router-x1","usage":{"input_tokens":100,"output_tokens":50},"content":[{"type":"tool_use","id":"t1","name":"Skill","input":{"skill":"restored-skill"}},{"type":"tool_use","id":"t2","name":"Read","input":{"file_path":"a.py"}},{"type":"tool_use","id":"t3","name":"Read","input":{"file_path":"b.py"}}]},"timestamp":"2026-11-25T10:00:10.000Z","sessionId":"canon-claude-001"}
{"type":"user","message":{"role":"user","content":[{"type":"text","text":"Second prompt"}]},"timestamp":"2026-11-25T10:00:20.000Z","sessionId":"canon-claude-001"}
EOF
python3 -B - "${CL_FILE}" <<'PY'
import os, sys, time
old = time.time() - 7200  # 2 hours EARLIER than previous cached source_mtime!
os.utime(sys.argv[1], (old, old))
PY

DEBRIEF_MODEL_TIERS_FILE="${TIERS_A}" bash "${DEBRIEF}" prepare --all-time --harness claude \
	--cache-dir "${INV_CACHE}" --out-dir "${INV_OUT}" \
	--claude-facets-dir "${INV_FACETS}" \
	--aliases "${ALIASES_B}" \
	--transcript-root "${INV_ROOT}/claude" >/dev/null

python3 -B - "${INV_CACHE}/meta/claude__canon-claude-001.json" <<'PY' && ok "Backward mtime shift (clock skew/restore) re-extracts instead of serving stale cache" || no "Backward mtime invalidation"
import json, sys
cm = json.load(open(sys.argv[1]))
assert cm["skill_loads"] == ["restored-skill"], cm["skill_loads"]
PY

# Run 5: Advance transcript mtime PAST claude-native-facets source_mtime -> MUST expire native facet and re-queue!
python3 -B - "${CL_FILE}" <<'PY'
import os, sys, time
fut = time.time() + 120
os.utime(sys.argv[1], (fut, fut))
PY

prep5="$(DEBRIEF_MODEL_TIERS_FILE="${TIERS_A}" bash "${DEBRIEF}" prepare --all-time --harness claude \
	--cache-dir "${INV_CACHE}" --out-dir "${INV_OUT}" \
	--claude-facets-dir "${INV_FACETS}" \
	--aliases "${ALIASES_B}" \
	--transcript-root "${INV_ROOT}/claude")"

python3 -B - "${prep5}" <<'PY' && ok "Advancing transcript mtime expires claude-native-facets and re-queues session" || no "claude-native-facets expiration"
import json, sys
m = json.loads(sys.argv[1])
assert m["facets_already_cached"] == 0 and m["facets_queued"] == 1, m
PY

# ---------------------------------------------------------------------------
# 4. SQLite meta_index.db O(window) scale proof + no ancient touched file leak
#    + synthetic drop-in/delete sync + source_files header-sniff cache + resilience
# ---------------------------------------------------------------------------
SCALE_CACHE="${work}/scale-cache"
mkdir -p "${SCALE_CACHE}/meta" "${SCALE_CACHE}/facets"

python3 -B - "${LIB}" "${SCALE_CACHE}" <<'PY' && ok "SQLite meta_index.db: 1,010 metas (1,000 ancient touched + 10 in-window) returns exact 10 with O(window) JSON reads" || no "SQLite O(window) scale proof"
import io, json, os, sys, time
from types import SimpleNamespace
sys.path.insert(0, sys.argv[1])

import debrief_common
import debrief_aggregate
import debrief_meta_index as MI

cache_dir = sys.argv[2]
meta_dir = os.path.join(cache_dir, "meta")
now = time.time()
old_ep = now - 60 * 86400  # 60 days ago (far outside 7-day window)
new_ep = now - 3600        # 1 hour ago (inside 7-day window)

# Seed 1,000 historical sessions with RECENT source_mtime & RECENT file mtime!
for i in range(1000):
    sid = f"hist-{i:04d}"
    m = {
        "meta_version": 11,
        "harness": "claude",
        "id": sid,
        "project": "/repo/hist",
        "first_epoch": old_ep - 300,
        "last_epoch": old_ep,
        "source_mtime": now,  # RECENT mtime trap!
        "prompts": 3,
        "tool_calls": 5,
        "errors": {},
        "tools": {"Read": 5},
        "skill_loads": [],
    }
    with open(os.path.join(meta_dir, f"claude__{sid}.json"), "w", encoding="utf-8") as fh:
        json.dump(m, fh)

# Seed 10 in-window sessions
for i in range(10):
    sid = f"recent-{i:02d}"
    m = {
        "meta_version": 11,
        "harness": "claude",
        "id": sid,
        "project": "/repo/recent",
        "first_epoch": new_ep - 300,
        "last_epoch": new_ep,
        "source_mtime": now,
        "prompts": 2,
        "tool_calls": 4,
        "errors": {},
        "tools": {"Read": 4},
        "skill_loads": ["recent-skill"],
    }
    with open(os.path.join(meta_dir, f"claude__{sid}.json"), "w", encoding="utf-8") as fh:
        json.dump(m, fh)

def run_agg(out_path):
    args = SimpleNamespace(
        harness="claude",
        since="",
        days=7,
        all_time=False,
        project="",
        current=False,
        current_cwd="",
        session=[],
        sessions_file="",
        no_children=False,
        cache_dir=cache_dir,
        log=[],
        repo=[],
        skills_dir=[],
        papercuts="",
        pr_reviews=[],
        no_github_cache=True,
        evals=[],
        eval_history=[],
        trigger_evals=[],
        routing_evals=[],
        compare_prev=False,
        compare="",
        reports_dir="",
        ignore_changepoints=True,
        since_last_edit=False,
        out=out_path,
    )
    buf = io.StringIO()
    old_out = sys.stdout
    sys.stdout = buf
    try:
        debrief_aggregate.cmd_aggregate(args)
    finally:
        sys.stdout = old_out
    return json.loads(buf.getvalue())

# Run 1 (cold index): builds meta_index.db and returns exact 10 in-window sessions
agg1 = run_agg(os.path.join(cache_dir, "agg1.json"))
assert agg1["meta"]["total_sessions"] == 10, agg1["meta"]
assert os.path.isfile(os.path.join(cache_dir, "meta_index.db"))

# Run 2 (warm index): instrument debrief_common.read_json AND builtins.open on meta_dir/*.json
orig_read_json = debrief_common.read_json
opened_meta_files = []

def counting_read_json(path):
    ap = os.path.abspath(path)
    if ap.startswith(os.path.abspath(meta_dir) + os.sep):
        opened_meta_files.append(os.path.basename(ap))
    return orig_read_json(path)

debrief_common.read_json = counting_read_json
try:
    agg2 = run_agg(os.path.join(cache_dir, "agg2.json"))
finally:
    debrief_common.read_json = orig_read_json

assert agg2["meta"]["total_sessions"] == 10, agg2["meta"]
assert len(opened_meta_files) == 10, f"expected exactly 10 warm meta opens, got {len(opened_meta_files)}"
assert all(fn.startswith("claude__recent-") for fn in opened_meta_files), opened_meta_files

# Synthetic drop-in without prepare -> immediately picked up (11 sessions)
extra_path = os.path.join(meta_dir, "claude__recent-extra.json")
with open(extra_path, "w", encoding="utf-8") as fh:
    json.dump({
        "meta_version": 11, "harness": "claude", "id": "recent-extra",
        "project": "/repo/recent", "first_epoch": new_ep - 60, "last_epoch": new_ep,
        "source_mtime": now, "prompts": 1, "tool_calls": 1, "errors": {}, "tools": {}, "skill_loads": [],
    }, fh)
agg3 = run_agg(os.path.join(cache_dir, "agg3.json"))
assert agg3["meta"]["total_sessions"] == 11, agg3["meta"]

# Delete synthetic file -> immediately pruned from index (back to 10 sessions)
os.unlink(extra_path)
agg4 = run_agg(os.path.join(cache_dir, "agg4.json"))
assert agg4["meta"]["total_sessions"] == 10, agg4["meta"]
PY

# ---------------------------------------------------------------------------
# 5. Header-sniff source_files cache (Codex/Pi/Cursor) + corrupt/read-only DB resilience
# ---------------------------------------------------------------------------
SNIFF_DIR="${work}/sniff-root"
SNIFF_CACHE="${work}/sniff-cache"
mkdir -p "${SNIFF_DIR}" "${SNIFF_CACHE}"

printf '{"type":"session_meta","payload":{"id":"cx-sniff-1"}}\n' >"${SNIFF_DIR}/custom-codex.jsonl"
printf '{"type":"session","version":3,"id":"pi-sniff-1"}\n' >"${SNIFF_DIR}/2026-11-26T10-00-00-000Z_pi-sniff-1.jsonl"
printf '{"role":"user","content":"cursor sniff"}\n' >"${SNIFF_DIR}/cur-sniff-1.jsonl"
printf '{"unrelated":true}\n' >"${SNIFF_DIR}/noise.jsonl"

python3 -B - "${LIB}" "${SNIFF_DIR}" "${SNIFF_CACHE}" <<'PY' && ok "Header-sniff source_files cache skips re-sniffing unchanged Codex/Pi/Cursor files and recovers from corrupt/read-only DB" || no "Header-sniff cache & resilience"
import json, os, stat, sys, time
sys.path.insert(0, sys.argv[1])

import debrief_extract_codex as EX_CODEX
import debrief_extract_pi as EX_PI
import debrief_extract_cursor as EX_CURSOR
import debrief_meta_index as MI

sdir, cdir = sys.argv[2], sys.argv[3]
counts = {"codex": 0, "pi": 0, "cursor": 0}
orig_codex = EX_CODEX._looks_like_codex
orig_pi = EX_PI._looks_like_pi
orig_cursor = EX_CURSOR._looks_like_cursor

def wrap_codex(p, fn):
    counts["codex"] += 1
    return orig_codex(p, fn)

def wrap_pi(p):
    counts["pi"] += 1
    return orig_pi(p)

def wrap_cursor(p):
    counts["cursor"] += 1
    return orig_cursor(p)

EX_CODEX._looks_like_codex = wrap_codex
EX_PI._looks_like_pi = wrap_pi
EX_CURSOR._looks_like_cursor = wrap_cursor
try:
    conn = MI.open_meta_index(cdir)
    sc = MI.SourceSniffCache(conn)
    c1 = EX_CODEX.discover([sdir], 0, sniff_cache=sc)
    p1 = EX_PI.discover([sdir], 0, sniff_cache=sc)
    u1 = EX_CURSOR.discover([sdir], 0, sniff_cache=sc)
    sc.flush()
    conn.close()
    assert len(c1) == 1 and len(p1) == 1 and len(u1) == 1, (c1, p1, u1)
    assert counts["codex"] == 4 and counts["pi"] == 4 and counts["cursor"] == 4, counts

    # Second run with fresh SourceSniffCache loaded from meta_index.db: ZERO header sniffs!
    counts = {"codex": 0, "pi": 0, "cursor": 0}
    conn2 = MI.open_meta_index(cdir)
    sc2 = MI.SourceSniffCache(conn2)
    c2 = EX_CODEX.discover([sdir], 0, sniff_cache=sc2)
    p2 = EX_PI.discover([sdir], 0, sniff_cache=sc2)
    u2 = EX_CURSOR.discover([sdir], 0, sniff_cache=sc2)
    sc2.flush()
    conn2.close()
    assert len(c2) == 1 and len(p2) == 1 and len(u2) == 1
    assert counts == {"codex": 0, "pi": 0, "cursor": 0}, f"expected 0 sniffs on warm cache, got {counts}"

    # Modify one file -> ONLY that file is re-sniffed
    cur_p = os.path.join(sdir, "cur-sniff-1.jsonl")
    with open(cur_p, "a", encoding="utf-8") as fh:
        fh.write('{"role":"assistant","content":"updated"}\n')
    os.utime(cur_p, (time.time() + 5, time.time() + 5))

    conn3 = MI.open_meta_index(cdir)
    sc3 = MI.SourceSniffCache(conn3)
    u3 = EX_CURSOR.discover([sdir], 0, sniff_cache=sc3)
    sc3.flush()
    conn3.close()
    assert len(u3) == 1 and counts["cursor"] == 1, counts
finally:
    EX_CODEX._looks_like_codex = orig_codex
    EX_PI._looks_like_pi = orig_pi
    EX_CURSOR._looks_like_cursor = orig_cursor

# Corrupt meta_index.db auto-recovers cleanly
db_path = os.path.join(cdir, "meta_index.db")
with open(db_path, "wb") as fh:
    fh.write(b"not a valid sqlite database file at all")
conn_rec = MI.open_meta_index(cdir)
assert conn_rec is not None
conn_rec.close()

# Read-only cache dir falls back cleanly without crashing
ro_cache = os.path.join(os.path.dirname(cdir), "ro-cache")
os.makedirs(os.path.join(ro_cache, "meta"), exist_ok=True)
with open(os.path.join(ro_cache, "meta", "claude__ro1.json"), "w", encoding="utf-8") as fh:
    json.dump({"harness": "claude", "id": "ro1", "last_epoch": time.time(), "source_mtime": time.time()}, fh)
os.chmod(ro_cache, stat.S_IRUSR | stat.S_IXUSR)
try:
    metas = MI.load_metas_for_window(ro_cache, ["claude"], since_ep=time.time() - 3600)
    assert "claude__ro1" in metas, metas
finally:
    os.chmod(ro_cache, stat.S_IRWXU)
PY

echo "PASS test-debrief-cache-sqlite: ${PASS} passed, ${FAIL} failed"
[ "${FAIL}" -eq 0 ]
