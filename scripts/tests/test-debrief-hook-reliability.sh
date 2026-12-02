#!/usr/bin/env bash
# scripts/tests/test-debrief-hook-reliability.sh — Wave C1 regression suite:
#   1. Lock-safe concurrent writes + 5 MiB rotation + full session_id/harness + capped error log
#   2. Lossless rotated reads (.jsonl.1 + .jsonl), (harness, sid) keying, chronological forced
#   3. Pure-bash fast-path in hooks/skill-loaded.sh (zero Python spawned on normal Read)
#   4. Pi telemetry extension: post-execution tool_result filtering + sync turn_end flush
#   5. Rate-based & recency-aware hook verdicts; honest cause attribution & topology tree
set -euo pipefail

KIT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
HOOKS="${KIT_DIR}/hooks"
LIB="${KIT_DIR}/scripts/lib"

TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT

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

# ---------------------------------------------------------------------------
# 1. Concurrent writes + rotation + full session_id + lossless rotated reads + error log cap
# ---------------------------------------------------------------------------
CONC_DIR="${TMP}/conc"
mkdir -p "${CONC_DIR}"

pids=()
for i in $(seq 1 24); do
	case $((i % 4)) in
		0) h="claude" ;;
		1) h="muse" ;;
		2) h="codex" ;;
		3) h="pi" ;;
	esac
	(
		export DEBRIEF_DATA_DIR="${CONC_DIR}"
		export DEBRIEF_HARNESS="${h}"
		export DEBRIEF_TELEMETRY_MAX_BYTES=1400
		# shellcheck source=hooks/lib/telemetry-events.sh
		. "${HOOKS}/lib/telemetry-events.sh"
		debrief_event "skill-load" "session-shared-prefix-worker-${i}" "skill=skill-${i}"
	) &
	pids+=("$!")
done
for pid in "${pids[@]}"; do
	wait "${pid}"
done

# Append a duplicate of the first rotated line into current log to prove deduplication.
if [ -f "${CONC_DIR}/skills-usage.jsonl.1" ]; then
	head -n 1 "${CONC_DIR}/skills-usage.jsonl.1" >>"${CONC_DIR}/skills-usage.jsonl"
fi

python3 -B - "${LIB}" "${CONC_DIR}" <<'PY' && ok "concurrent writes + rotation preserve valid JSONL, full session_id, harness, and lossless deduped reads" || no "concurrent writes + rotation preserve valid JSONL, full session_id, harness, and lossless deduped reads"
import json, os, sys
sys.path.insert(0, sys.argv[1])
from debrief_hooks import _read_hook_events

d = sys.argv[2]
cur = os.path.join(d, "skills-usage.jsonl")
rot = os.path.join(d, "skills-usage.jsonl.1")
assert os.path.isfile(cur), "missing skills-usage.jsonl"
assert os.path.isfile(rot), "missing skills-usage.jsonl.1 after rotation"

raw_cur = [json.loads(line) for line in open(cur, encoding="utf-8") if line.strip()]
raw_rot = [json.loads(line) for line in open(rot, encoding="utf-8") if line.strip()]
assert len(raw_cur) > 0 and len(raw_rot) > 0, (len(raw_rot), len(raw_cur))
for row in raw_rot + raw_cur:
    assert row["session"].startswith("session-shared-prefix-worker-"), row
    assert len(row["session"]) > 12, row
    assert row["harness"] in ("claude", "muse", "codex", "pi"), row

events, dropped = _read_hook_events([cur], "")
assert dropped == 0, dropped
# Note: with 1400-byte cap and 24 writes, a second rotation may overwrite .1 once,
# so events must equal unique(raw_rot + raw_cur) with the injected duplicate deduped.
expected_unique = {
    (r["ts"], r["harness"], r["session"], r["type"], json.dumps(r["detail"], sort_keys=True))
    for r in (raw_rot + raw_cur)
}
assert len(events) == len(expected_unique), (len(events), len(expected_unique))
assert len(events) > len(raw_cur) - 1, "rotated .1 records must be included"

# Cross-file-only deduplication: same-second duplicates inside one file are BOTH
# preserved, while an identical event present in both .jsonl.1 and .jsonl is deduped.
dedup_dir = os.path.join(d, "dedup-check")
os.makedirs(dedup_dir, exist_ok=True)
dedup_cur = os.path.join(dedup_dir, "skills-usage.jsonl")
dedup_rot = dedup_cur + ".1"
same_ev = {"ts": "2026-11-20T10:00:15Z", "harness": "claude", "session": "sess-same-sec-1", "type": "nudge-block", "detail": {"skills": ["golang-engineering"]}}
cross_ev = {"ts": "2026-11-20T10:00:01Z", "harness": "claude", "session": "sess-cross-1", "type": "skill-load", "detail": {"skill": "debrief"}}
with open(dedup_rot, "w", encoding="utf-8") as fh:
    fh.write(json.dumps(cross_ev) + "\n")
with open(dedup_cur, "w", encoding="utf-8") as fh:
    fh.write(json.dumps(cross_ev) + "\n")
    fh.write(json.dumps(same_ev) + "\n")
    fh.write(json.dumps(same_ev) + "\n")
dedup_evs, dedup_dropped = _read_hook_events([dedup_cur], "")
assert dedup_dropped == 0, dedup_dropped
assert sum(1 for e in dedup_evs if e["session"] == "sess-same-sec-1") == 2, dedup_evs
assert sum(1 for e in dedup_evs if e["session"] == "sess-cross-1") == 1, dedup_evs
PY

# Error log self-diagnostics: capped at 200 lines / 64 KiB, still exits 0 silently.
ERR_DIR="${TMP}/errlog"
mkdir -p "${ERR_DIR}"
# Force a write failure by making skills-usage.jsonl a directory!
mkdir -p "${ERR_DIR}/skills-usage.jsonl"
err_stdout="$(
	DEBRIEF_DATA_DIR="${ERR_DIR}" DEBRIEF_HARNESS=claude bash -c '
		source "'"${HOOKS}"'/lib/telemetry-events.sh"
		debrief_event "skill-load" "sess-err-0001" "skill=debrief"
	' 2>&1
)"
err_rc=$?
[ "${err_rc}" -eq 0 ] && [ -z "${err_stdout}" ] &&
	python3 -B - "${ERR_DIR}" "${HOOKS}/lib/telemetry-events.sh" <<'PY' && ok "telemetry-errors.log captures failures silently and enforces line and byte caps" || no "telemetry-errors.log captures failures silently and enforces line and byte caps"
import os, subprocess, sys
err_dir, lib_sh = sys.argv[1], sys.argv[2]
elog = os.path.join(err_dir, "telemetry-errors.log")
assert os.path.isfile(elog), "telemetry-errors.log not created on write failure"
first = open(elog, encoding="utf-8").read()
assert "[" in first and ("IsADirectoryError" in first or "Errno" in first), first

# Stress line cap with 215 diagnostic entries.
env = dict(os.environ, DEBRIEF_DATA_DIR=err_dir, DEBRIEF_TELEMETRY_ERR_MAX_LINES="200", DEBRIEF_TELEMETRY_ERR_MAX_BYTES="65536")
script = f'source "{lib_sh}"\nfor i in $(seq 1 215); do debrief_telemetry_error "test-hook.sh" "synthetic error number $i"; done\n'
res = subprocess.run(["bash", "-c", script], env=env, capture_output=True, text=True)
assert res.returncode == 0 and res.stdout == "" and res.stderr == "", res
lines = open(elog, encoding="utf-8").read().splitlines()
assert len(lines) <= 200, len(lines)
assert os.path.getsize(elog) <= 65536, os.path.getsize(elog)
assert "synthetic error number 215" in lines[-1], lines[-1]

# Stress byte-cap trimming loop with 20 large (~240-byte) payloads under a 1024-byte cap.
byte_dir = os.path.join(err_dir, "bytecap")
os.makedirs(byte_dir, exist_ok=True)
byte_log = os.path.join(byte_dir, "telemetry-errors.log")
pad = "X" * 220
env_b = dict(os.environ, DEBRIEF_DATA_DIR=byte_dir, DEBRIEF_TELEMETRY_ERR_MAX_LINES="200", DEBRIEF_TELEMETRY_ERR_MAX_BYTES="1024")
script_b = f'source "{lib_sh}"\nfor i in $(seq 1 20); do debrief_telemetry_error "byte-hook.sh" "entry-$i {pad}"; done\n'
res_b = subprocess.run(["bash", "-c", script_b], env=env_b, capture_output=True, text=True)
assert res_b.returncode == 0 and res_b.stdout == "" and res_b.stderr == "", res_b
b_lines = open(byte_log, encoding="utf-8").read().splitlines()
b_size = os.path.getsize(byte_log)
assert 1 <= len(b_lines) < 20, (len(b_lines), b_size)
assert b_size <= 1024, b_size
assert "entry-20 " in b_lines[-1], b_lines[-1]
PY

# ---------------------------------------------------------------------------
# 2. Chronological forced attribution + (harness, full_sid) keying + join safety
# ---------------------------------------------------------------------------
python3 -B - "${LIB}" <<'PY' && ok "chronological forced causality and (harness, full_sid) isolation hold" || no "chronological forced causality and (harness, full_sid) isolation hold"
import sys
sys.path.insert(0, sys.argv[1])
from debrief_hooks import _aggregate_hooks, harness_hook_join

# Case A: voluntary load at T=10, nudge-block at T=40 -> forced == 0
ev_vol = [
    {"ts": "2026-11-20T10:00:10Z", "harness": "claude", "session": "session-vol-0001", "type": "skill-load", "detail": {"skill": "golang-engineering"}},
    {"ts": "2026-11-20T10:00:40Z", "harness": "claude", "session": "session-vol-0001", "type": "nudge-block", "detail": {"skills": ["golang-engineering"]}},
]
tbl, _ = _aggregate_hooks(ev_vol, {})
row = next(r for r in tbl if r["skill"] == "golang-engineering")
assert row["hook_loads"] == 1 and row["forced"] == 0 and row["forced_pct"] == 0, row

# Case B: nudge-block at T=10, load at T=20 -> forced == 1; equal timestamp T=15
# with nudge before load -> forced == 1; equal timestamp T=15 with voluntary load
# BEFORE nudge-block (load_idx < nudge_idx) -> forced == 0.
ev_forced = [
    {"ts": "2026-11-20T10:00:10Z", "harness": "claude", "session": "session-frc-0001", "type": "nudge-block", "detail": {"skills": ["golang-engineering"]}},
    {"ts": "2026-11-20T10:00:20Z", "harness": "claude", "session": "session-frc-0001", "type": "skill-load", "detail": {"skill": "golang-engineering"}},
    {"ts": "2026-11-20T10:00:15Z", "harness": "claude", "session": "session-eq-0001", "type": "nudge-block", "detail": {"skills": ["postgres-rigor"]}},
    {"ts": "2026-11-20T10:00:15Z", "harness": "claude", "session": "session-eq-0001", "type": "skill-load", "detail": {"skill": "postgres-rigor"}},
    {"ts": "2026-11-20T10:00:15Z", "harness": "claude", "session": "session-eq-vol-0001", "type": "skill-load", "detail": {"skill": "cypher-query-rigor"}},
    {"ts": "2026-11-20T10:00:15Z", "harness": "claude", "session": "session-eq-vol-0001", "type": "nudge-block", "detail": {"skills": ["cypher-query-rigor"]}},
]
tbl2, _ = _aggregate_hooks(ev_forced, {})
by_sk = {r["skill"]: r for r in tbl2}
assert by_sk["golang-engineering"]["forced"] == 1 and by_sk["golang-engineering"]["forced_pct"] == 100, by_sk
assert by_sk["postgres-rigor"]["forced"] == 1 and by_sk["postgres-rigor"]["forced_pct"] == 100, by_sk
assert by_sk["cypher-query-rigor"]["forced"] == 0 and by_sk["cypher-query-rigor"]["forced_pct"] == 0, by_sk

# Case C: generic nudge-block (no skills field) + missing timestamps fallback to stream order
ev_gen = [
    {"ts": "2026-11-20T10:00:10Z", "harness": "claude", "session": "session-gen-1", "type": "nudge-block", "detail": {}},
    {"ts": "2026-11-20T10:00:20Z", "harness": "claude", "session": "session-gen-1", "type": "skill-load", "detail": {"skill": "alpha-skill"}},
    {"ts": "2026-11-20T10:00:10Z", "harness": "claude", "session": "session-gen-2", "type": "skill-load", "detail": {"skill": "beta-skill"}},
    {"ts": "2026-11-20T10:00:30Z", "harness": "claude", "session": "session-gen-2", "type": "nudge-block", "detail": {}},
    {"harness": "claude", "session": "session-nots-1", "type": "nudge-block", "detail": {"skills": ["gamma-skill"]}},
    {"harness": "claude", "session": "session-nots-1", "type": "skill-load", "detail": {"skill": "gamma-skill"}},
    {"harness": "claude", "session": "session-nots-2", "type": "skill-load", "detail": {"skill": "delta-skill"}},
    {"harness": "claude", "session": "session-nots-2", "type": "nudge-block", "detail": {"skills": ["delta-skill"]}},
]
tbl3, _ = _aggregate_hooks(ev_gen, {})
b3 = {r["skill"]: r for r in tbl3}
assert b3["alpha-skill"]["forced"] == 1 and b3["beta-skill"]["forced"] == 0, b3
assert b3["gamma-skill"]["forced"] == 1 and b3["delta-skill"]["forced"] == 0, b3

# Case D: cross-harness isolation + shared 12-char prefix isolation
ev_iso = [
    {"ts": "2026-11-20T10:00:10Z", "harness": "claude", "session": "session-0001-alpha", "type": "nudge-block", "detail": {"skills": ["iso-skill"]}},
    {"ts": "2026-11-20T10:00:20Z", "harness": "muse",   "session": "session-0001-alpha", "type": "skill-load",  "detail": {"skill": "iso-skill"}},
    {"ts": "2026-11-20T10:00:20Z", "harness": "claude", "session": "session-0001-beta",  "type": "skill-load",  "detail": {"skill": "iso-skill"}},
]
tbl4, summ4 = _aggregate_hooks(ev_iso, {})
assert summ4["sessions"] == 3, summ4
iso_row = next(r for r in tbl4 if r["skill"] == "iso-skill")
assert iso_row["hook_loads"] == 2 and iso_row["forced"] == 0, iso_row

# Case E: harness_hook_join distinguishes shared 12-char prefix AND keeps legacy 12-char compatibility
metas = {
    "claude__session-0001-alpha": {"id": "session-0001-alpha", "harness": "claude"},
    "claude__session-0001-beta":  {"id": "session-0001-beta",  "harness": "claude"},
    "agy__conv-unique-987654321": {"id": "conv-unique-987654321", "harness": "agy"},
}
join_cl = harness_hook_join(metas, [{"harness": "claude", "session": "session-0001-alpha", "type": "skill-load"}], "claude")
assert join_cl == {"sessions": 2, "hook_events": 1, "sessions_with_hook_events": 1}, join_cl
join_agy = harness_hook_join(metas, [{"harness": "agy", "session": "conv-unique-", "type": "skill-load"}], "agy")
assert join_agy == {"sessions": 1, "hook_events": 1, "sessions_with_hook_events": 1}, join_agy
PY

# ---------------------------------------------------------------------------
# 3. Pure-bash fast-path in hooks/skill-loaded.sh (sentinel python3 proves 0 spawns)
# ---------------------------------------------------------------------------
SENTINEL_BIN="${TMP}/sentinel-bin"
FAST_DATA="${TMP}/fast-data"
SENTINEL_HIT="${TMP}/python3-was-called"
mkdir -p "${SENTINEL_BIN}" "${FAST_DATA}"

cat >"${SENTINEL_BIN}/python3" <<EOF
#!/usr/bin/env bash
touch "${SENTINEL_HIT}"
exit 99
EOF
chmod +x "${SENTINEL_BIN}/python3"

# Ordinary Read of foo.py MUST exit 0 in pure bash without invoking python3!
printf '{"hook_event_name":"PostToolUse","tool_name":"Read","session_id":"sess-fast-0001","tool_input":{"file_path":"/repo/src/foo.py"}}' |
	PATH="${SENTINEL_BIN}:${PATH}" DEBRIEF_DATA_DIR="${FAST_DATA}" bash "${HOOKS}/skill-loaded.sh"
fast_rc1=$?
# Ordinary read_file of README.md MUST also skip python3!
printf '{"hook_event_name":"PostToolUse","tool_name":"read_file","session_id":"sess-fast-0002","tool_input":{"path":"/repo/README.md"}}' |
	PATH="${SENTINEL_BIN}:${PATH}" DEBRIEF_DATA_DIR="${FAST_DATA}" bash "${HOOKS}/skill-loaded.sh"
fast_rc2=$?
# Opt-out MUST also skip python3 even for Skill tool!
printf '{"hook_event_name":"PostToolUse","tool_name":"Skill","session_id":"sess-fast-0003","tool_input":{"skill":"debrief"}}' |
	PATH="${SENTINEL_BIN}:${PATH}" DEBRIEF_TELEMETRY_OFF=1 DEBRIEF_DATA_DIR="${FAST_DATA}" bash "${HOOKS}/skill-loaded.sh"
fast_rc3=$?

if [ "${fast_rc1}" -eq 0 ] && [ "${fast_rc2}" -eq 0 ] && [ "${fast_rc3}" -eq 0 ] && [ ! -e "${SENTINEL_HIT}" ] && [ ! -s "${FAST_DATA}/skills-usage.jsonl" ]; then
	ok "hooks/skill-loaded.sh pure-bash fast-path skips python3 on normal Read and opt-out"
else
	no "hooks/skill-loaded.sh pure-bash fast-path skips python3 on normal Read and opt-out"
fi

# Positive checks with real python3: Read on SKILL.md + Skill tool + full session ID + negative skill-in-filename Read
printf '{"hook_event_name":"PostToolUse","tool_name":"Read","session_id":"session-fastpath-long-0001","tool_input":{"file_path":"/repo/skills/my-read-skill/SKILL.md"}}' |
	DEBRIEF_DATA_DIR="${FAST_DATA}" bash "${HOOKS}/skill-loaded.sh"
printf '{"hook_event_name":"PostToolUse","tool_name":"Skill","session_id":"session-fastpath-long-0002","tool_input":{"skill":"kit:my-tool-skill"}}' |
	DEBRIEF_DATA_DIR="${FAST_DATA}" bash "${HOOKS}/skill-loaded.sh"
printf '{"hook_event_name":"PostToolUse","tool_name":"Read","session_id":"session-fastpath-long-0003","tool_input":{"file_path":"/repo/src/my_skills_helper.py"}}' |
	DEBRIEF_DATA_DIR="${FAST_DATA}" bash "${HOOKS}/skill-loaded.sh"

python3 -B - "${FAST_DATA}/skills-usage.jsonl" <<'PY' && ok "hooks/skill-loaded.sh logs Skill and SKILL.md Read with full session_id while ignoring non-SKILL.md" || no "hooks/skill-loaded.sh logs Skill and SKILL.md Read with full session_id while ignoring non-SKILL.md"
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1], encoding="utf-8") if l.strip()]
assert len(rows) == 2, rows
assert rows[0]["session"] == "session-fastpath-long-0001" and rows[0]["detail"]["skill"] == "my-read-skill", rows[0]
assert rows[1]["session"] == "session-fastpath-long-0002" and rows[1]["detail"]["skill"] == "my-tool-skill", rows[1]
PY

# hooks/stop-failure.sh logs parse errors to telemetry-errors.log while exiting 0 with empty stdout/stderr.
SF_DATA="${TMP}/stop-failure-data"
SF_TMP="${TMP}/stop-failure-tmp"
mkdir -p "${SF_DATA}" "${SF_TMP}"
python3 -B - "${HOOKS}/stop-failure.sh" "${SF_DATA}" "${SF_TMP}" <<'PY' && ok "hooks/stop-failure.sh logs parse errors silently to telemetry-errors.log and cleans up ERR_FILE" || no "hooks/stop-failure.sh logs parse errors silently to telemetry-errors.log and cleans up ERR_FILE"
import json, os, subprocess, sys

hook, data_dir, tmp_dir = sys.argv[1], sys.argv[2], sys.argv[3]
env = dict(os.environ, DEBRIEF_DATA_DIR=data_dir, DEBRIEF_HARNESS="claude", TMPDIR=tmp_dir)

bad = subprocess.run(
    ["bash", hook],
    input="{not valid json",
    env=env,
    capture_output=True,
    text=True,
)
assert bad.returncode == 0 and bad.stdout == "" and bad.stderr == "", bad
err_log = os.path.join(data_dir, "telemetry-errors.log")
assert os.path.isfile(err_log), "telemetry-errors.log not created on stop-failure.sh parse error"
err_lines = open(err_log, encoding="utf-8").read().splitlines()
assert len(err_lines) == 1 and "[stop-failure.sh]" in err_lines[0] and "json parse:" in err_lines[0], err_lines
usage_log = os.path.join(data_dir, "skills-usage.jsonl")
assert not os.path.exists(usage_log), "malformed JSON must not write skills-usage.jsonl"
assert not os.listdir(tmp_dir), f"leftover temp files: {os.listdir(tmp_dir)}"

good = subprocess.run(
    ["bash", hook],
    input=json.dumps({"session_id": "sess-stop-failure-ok-001", "failure_category": "rate_limit"}),
    env=env,
    capture_output=True,
    text=True,
)
assert good.returncode == 0 and good.stdout == "" and good.stderr == "", good
rows = [json.loads(l) for l in open(usage_log, encoding="utf-8") if l.strip()]
assert len(rows) == 1 and rows[0]["type"] == "model-failure" and rows[0]["detail"]["category"] == "rate_limit", rows
assert len(open(err_log, encoding="utf-8").read().splitlines()) == 1, "valid JSON must not log telemetry error"
assert not os.listdir(tmp_dir), f"leftover temp files after valid run: {os.listdir(tmp_dir)}"
PY

# ---------------------------------------------------------------------------
# 4. Pi telemetry extension: post-execution tool_result + sync turn_end flush
# ---------------------------------------------------------------------------
PI_DATA="${TMP}/pi-rel"
mkdir -p "${PI_DATA}"
node - "${HOOKS}/pi/debrief-telemetry.ts" "${HOOKS}" "${PI_DATA}" <<'NODE' && ok "hooks/pi/debrief-telemetry.ts ignores errored/blocked tool_result, logs succeeded SKILL.md read, and flushes stop-failure synchronously" || no "hooks/pi/debrief-telemetry.ts ignores errored/blocked tool_result, logs succeeded SKILL.md read, and flushes stop-failure synchronously"
import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";

const [srcPath, hooksDir, dataDir] = process.argv.slice(2);
const tsSrc = fs.readFileSync(srcPath, "utf8");
const jsBody = tsSrc
  .replace(/import\s+\{[^}]*\}\s+from\s+"@earendil-works\/pi-coding-agent";\s*/g, "")
  .replace("%%HOOKS_DIR%%", hooksDir)
  .replace(/export default function\s*\(pi:\s*ExtensionAPI\):\s*void/, "export default function (pi)")
  .replace(/\b(\w+):\s*(?:string|number|unknown|void|boolean|ReturnType<[^>]+>)(?:\s*\|\s*undefined)?/g, "$1")
  .replace(/\):\s*(?:Promise<void>|string|number|void)\s*\{/g, ") {")
  .replace(/\):\s*(?:Promise<void>|string|number|void)\s*=>/g, ") =>")
  .replace(/\s+as\s+(?:unknown\s+as\s+)?Record<string,\s*unknown>/g, "");

const tmpMod = path.join(dataDir, "pi-rel.mjs");
fs.writeFileSync(tmpMod, jsBody, "utf8");

process.env.DEBRIEF_DATA_DIR = dataDir;
process.env.DEBRIEF_HOOKS_DIR = hooksDir;
const mod = await import(`file://${tmpMod}`);

const handlers = new Map();
mod.default({ on(name, fn) { handlers.set(name, fn); } });

assert.ok(handlers.has("tool_result"), "must register tool_result");
assert.ok(handlers.has("turn_end"), "must register turn_end");
assert.ok(!handlers.has("tool_call"), "must not register pre-execution tool_call");
assert.ok(!handlers.has("tool_execution_end"), "must not register tool_execution_end");

const ctx = { sessionManager: { getSessionId: () => "pi-full-session-id-9876543210" } };
const logPath = path.join(dataDir, "skills-usage.jsonl");
const readRows = () =>
  fs.existsSync(logPath)
    ? fs.readFileSync(logPath, "utf8").trim().split("\n").filter(Boolean).map((l) => JSON.parse(l))
    : [];

// Errored & blocked SKILL.md reads MUST NOT be logged!
await handlers.get("tool_result")({ toolName: "read", isError: true, input: { path: "/repo/skills/enoent-skill/SKILL.md" } }, ctx);
await handlers.get("tool_result")({ toolName: "read", blocked: true, input: { path: "/repo/skills/blocked-skill/SKILL.md" } }, ctx);
await handlers.get("tool_result")({ toolName: "read", status: "error", input: { path: "/repo/skills/err-status-skill/SKILL.md" } }, ctx);
assert.equal(readRows().length, 0, "errored/blocked tool_result must never log skill-load");

// Succeeded SKILL.md read IS logged (and awaited, so immediately visible!).
await handlers.get("tool_result")({ toolName: "read", isError: false, input: { path: "/repo/skills/pi-confirmed/SKILL.md" } }, ctx);
let rows = readRows();
assert.equal(rows.length, 1, JSON.stringify(rows));
assert.equal(rows[0].type, "skill-load");
assert.equal(rows[0].harness, "pi");
assert.equal(rows[0].session, "pi-full-session-id-9876543210");
assert.equal(rows[0].detail.skill, "pi-confirmed");

// Fatal turn_end flushes stop-failure.sh synchronously (even WITHOUT awaiting!).
handlers.get("turn_end")({
  message: { role: "assistant", stopReason: "error", errorMessage: "HTTP 503 overloaded" },
}, ctx);
rows = readRows();
assert.equal(rows.length, 2, "stop-failure must flush synchronously before return: " + JSON.stringify(rows));
assert.equal(rows[1].type, "model-failure");
assert.equal(rows[1].harness, "pi");
assert.equal(rows[1].session, "pi-full-session-id-9876543210");
assert.equal(rows[1].detail.category, "server_error");
NODE

# ---------------------------------------------------------------------------
# 5. debrief_hook_health.py (rate-based & recency-aware) + debrief_hook_causes.py
# ---------------------------------------------------------------------------
python3 -B - "${LIB}" <<'PY' && ok "rate-based hook verdicts, resolved_historical downgrade, honest cause attribution, and topology linkage hold" || no "rate-based hook verdicts, resolved_historical downgrade, honest cause attribution, and topology linkage hold"
import sys
sys.path.insert(0, sys.argv[1])
from debrief_hook_causes import aggregate_causes, pick_trigger
from debrief_hook_health import HookTracker, aggregate_hook_health
from debrief_hook_report import (
    build_hook_coaching_cards,
    build_hook_summary,
    hook_explanations,
    render_hook_health_card,
)

D02, D05, D10, D12 = 1793577600.0, 1793836800.0, 1794268800.0, 1794441600.0

# 5a. 3 failures out of 1,000 runs (0.3%) MUST NOT be marked broken (both ok=997 and total_runs=1000).
res = aggregate_hook_health([
    {"first_epoch": D10, "last_epoch": D10, "hook_health": {
        "failed": {"low-rate-ok.sh": 3, "low-rate-runs.sh": 3, "high-rate.sh": 3, "denom-free.sh": 3},
        "ok": {"low-rate-ok.sh": 997, "high-rate.sh": 47},
        "total_runs": {"low-rate-runs.sh": 1000},
    }},
])
by_h = {r["hook"]: r for r in res["hooks"]}
assert by_h["low-rate-ok.sh"]["failure_rate_pct"] == 0.3 and by_h["low-rate-ok.sh"]["verdict"] == "flaky", by_h["low-rate-ok.sh"]
assert by_h["low-rate-runs.sh"]["failure_rate_pct"] == 0.3 and by_h["low-rate-runs.sh"]["verdict"] == "flaky", by_h["low-rate-runs.sh"]
assert by_h["high-rate.sh"]["failure_rate_pct"] == 6.0 and by_h["high-rate.sh"]["verdict"] == "broken", by_h["high-rate.sh"]
assert by_h["denom-free.sh"]["failure_rate_pct"] is None and by_h["denom-free.sh"]["verdict"] == "broken", by_h["denom-free.sh"]

# 5b. Historical Day-2 failures followed by >= 5 clean runs on Days 5-10 -> resolved_historical.
fixed = aggregate_hook_health([
    {"first_epoch": D02, "last_epoch": D02, "hook_health": {"failed": {"fixed.sh": 10, "relapsed.sh": 10}}},
    {"first_epoch": D05, "last_epoch": D05, "hook_health": {"ok": {"fixed.sh": 4, "relapsed.sh": 10}}},
    {"first_epoch": D10, "last_epoch": D10, "hook_health": {"ok": {"fixed.sh": 6}}},
    {"first_epoch": D12, "last_epoch": D12, "hook_health": {"failed": {"relapsed.sh": 3}}},
])
fb = {r["hook"]: r for r in fixed["hooks"]}
assert fb["fixed.sh"]["verdict"] == "resolved_historical", fb["fixed.sh"]
assert fb["fixed.sh"]["recent_ok_after_last_fail"] == 10 and fb["fixed.sh"]["resolved_note"], fb["fixed.sh"]
assert fb["fixed.sh"]["failing"] is False and fb["fixed.sh"]["ongoing"] is False, fb["fixed.sh"]
assert fb["relapsed.sh"]["verdict"] == "broken" and fb["relapsed.sh"]["recent_ok_after_last_fail"] == 0, fb["relapsed.sh"]

# 5c. Single-session HookTracker tracking ok_after_last_fail -> resolved_historical
# with failing=False and ongoing=False (even at window_end).
ht = HookTracker(tracks_skill_loads=True)
for i in range(4):
    ht.record_failed("in-sess.sh", "crashed", ep=D02 + i)
for i in range(6):
    ht.record_ok("in-sess.sh", ep=D02 + 100 + i)
single = aggregate_hook_health([{"first_epoch": D02, "last_epoch": D02 + 200, "hook_health": ht.to_meta()}])
assert single["hooks"][0]["verdict"] == "resolved_historical", single["hooks"][0]
assert single["hooks"][0]["failing"] is False and single["hooks"][0]["ongoing"] is False, single["hooks"][0]

# 5c-bis. Untimed multi-session failure AND mixed untimed+timed failure must NOT falsely resolve.
untimed_multi = aggregate_hook_health([
    {"hook_health": {"failed": {"untimed-multi.sh": 4}, "ok": {"untimed-multi.sh": 6}, "ok_after_last_fail": {"untimed-multi.sh": 6}}},
    {"hook_health": {"failed": {"untimed-multi.sh": 4}}},
])
um_row = untimed_multi["hooks"][0]
assert um_row["resolved_historical"] is False and um_row["recent_ok_after_last_fail"] == 0, um_row
assert um_row["verdict"] == "broken", um_row

mixed_untimed = aggregate_hook_health([
    {"first_epoch": D02, "last_epoch": D02, "hook_health": {"failed": {"mixed-untimed.sh": 4}}},
    {"hook_health": {"failed": {"mixed-untimed.sh": 4}}},
    {"first_epoch": D10, "last_epoch": D10, "hook_health": {"ok": {"mixed-untimed.sh": 10}}},
])
mx_row = mixed_untimed["hooks"][0]
assert mx_row["resolved_historical"] is False and mx_row["recent_ok_after_last_fail"] == 0, mx_row
assert mx_row["verdict"] == "broken", mx_row

# 5d. debrief_hook_causes: 0-compaction re-demand is "re_demanded", NOT "context_lost".
t0 = HookTracker(tracks_skill_loads=True)
t0.skill_loaded("golang-engineering")
t0.tool_error("PreToolUse:Edit hook error: [/r/hooks/skill-nudge.sh]: BLOCKED: skill(s) not loaded: golang-engineering", tool="Edit")
c0 = t0.to_meta()["causes"]["skill-nudge.sh"]
assert c0["kind"] == {"re_demanded": 1} and "context_lost" not in c0["kind"], c0

# With >= 1 compaction, re-demand IS "context_lost".
t1 = HookTracker(tracks_skill_loads=True)
t1.skill_loaded("golang-engineering")
t1.note_compaction()
t1.tool_error("PreToolUse:Edit hook error: [/r/hooks/skill-nudge.sh]: BLOCKED: skill(s) not loaded: golang-engineering", tool="Edit")
c1 = t1.to_meta()["causes"]["skill-nudge.sh"]
assert c1["kind"] == {"context_lost": 1}, c1

# 5e. pick_trigger never defaults unmatched triggers to trigger[0].
assert pick_trigger(["git status", "pytest"], "BLOCKED: missing required skill") == ""
assert pick_trigger(["git status"], "BLOCKED: a gate run is already in flight") == ""
assert pick_trigger(["git status", "git push"], "BLOCKED: cannot push directly to main") == "git push"

# 5f. aggregate_causes uses build_session_tree for child_sessions and team_id linkage.
cause_blk = {"phase": {"cold_start": 2}, "kind": {"never_loaded": 2}, "demands": {"golang-engineering": 2}, "demand_state": {"never_loaded": 2}}
topo_metas = [
    {"id": "p-main", "harness": "muse", "first_epoch": D02, "child_sessions": ["c-child"]},
    {"id": "c-child", "harness": "muse", "first_epoch": D02 + 5, "hook_health": {"blocked": {"skill-nudge.sh": 2}, "causes": {"skill-nudge.sh": cause_blk}}},
    {"id": "t-lead", "harness": "claude", "first_epoch": D05, "team_id": "alpha", "is_team_lead": True},
    {"id": "t-mate", "harness": "claude", "first_epoch": D05 + 5, "team_id": "alpha", "hook_health": {"blocked": {"skill-nudge.sh": 2}, "causes": {"skill-nudge.sh": cause_blk}}},
]
why, _, _ = aggregate_causes(topo_metas, {})
assert why["skill-nudge.sh"]["where"] == {"subagent": 4}, why["skill-nudge.sh"]
assert why["skill-nudge.sh"]["causes"] == [{"cause": "subagent_without_skill", "count": 4, "share": 1.0}], why["skill-nudge.sh"]

# 5g. debrief_hook_report: resolved_historical skips active coaching cards/summary,
# renders RESOLVED badge & XSS-escaped resolved_note; re_demanded emits non-fallback
# explanation and suggestion.
resolved_hh = aggregate_hook_health([
    {"first_epoch": D02, "last_epoch": D02, "hook_health": {"failed": {"hist-fail.sh": 5}, "timed_out": {"hist-slow.sh": 4}}},
    {"first_epoch": D10, "last_epoch": D10, "hook_health": {"ok": {"hist-fail.sh": 6, "hist-slow.sh": 6}}},
])
assert all(r["verdict"] == "resolved_historical" for r in resolved_hh["hooks"]), resolved_hh["hooks"]
assert build_hook_summary(resolved_hh["hooks"]) == [], resolved_hh["summary"]
assert build_hook_coaching_cards(resolved_hh["hooks"]) == [], resolved_hh["coaching_cards"]
assert resolved_hh["summary"] == [] and resolved_hh["coaching_cards"] == [], resolved_hh
# Inject an XSS payload into resolved_note to verify HTML escaping in render_hook_health_card.
resolved_hh["hooks"][0]["resolved_note"] += " <script>alert(1)</script>"
card_html = render_hook_health_card({"hook_health": resolved_hh})
assert ">RESOLVED</span>" in card_html and "var(--muted)" in card_html, card_html
assert "6 clean runs after last failure" in card_html, card_html
assert "<script>" not in card_html and "&lt;script&gt;" in card_html, card_html

re_tracker = HookTracker(tracks_skill_loads=True)
re_tracker.skill_loaded("golang-engineering")
for _ in range(12):
    re_tracker.tool_error("PreToolUse:Edit hook error: [/r/hooks/re-guard.sh]: BLOCKED: skill(s) not loaded: golang-engineering", tool="Edit")
    re_tracker.tool_ran()
re_hh = aggregate_hook_health([{"id": "re-1", "harness": "claude", "first_epoch": D10, "last_epoch": D10, "hook_health": re_tracker.to_meta()}])
exps = hook_explanations(re_hh)
assert len(exps) == 1 and exps[0]["hook"] == "re-guard.sh", exps
assert "without compaction" in exps[0]["because"], exps[0]["because"]
assert exps[0]["suggestions"] and not any("No single cause dominates" in s for s in exps[0]["suggestions"]), exps[0]["suggestions"]
assert any("matcher" in s.lower() or "state" in s.lower() for s in exps[0]["suggestions"]), exps[0]["suggestions"]
PY

echo ""
echo "hook-reliability: ${pass} passed, ${fail} failed"
[ "${fail}" -eq 0 ]
