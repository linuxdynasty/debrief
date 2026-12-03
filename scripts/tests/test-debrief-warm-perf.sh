#!/usr/bin/env bash
# scripts/tests/test-debrief-warm-perf.sh — Verify Debrief v3 Lane B:
# 1. Fast fixed-depth discovery for agy & muse (skipping deep decoy subtrees while
#    preserving parity for active/appended JSONL transcripts & nested subagents).
# 2. Bulk SQLite pre-check (single load_source_index query + exact invalidation on
#    mtime/size/meta_version/config_hash) & lazy digest loading (zero digest reads
#    for facet-cached, trivial, or deferred sessions).
# 3. SQLite HEAD-keyed git_cache for _collect_git_stats & discover_changepoints
#    (exact parity, 0 warm git-log calls, HEAD invalidation, window isolation,
#    untracked/non-git live mtime parity, read-only graceful degradation).
# 4. run_fingerprint stability & sensitivity, unchanged_since_prev flags, no-op
#    snap-*.json deduplication on render, --snapshot-out & --force-snapshot overrides,
#    and debrief audit compliance.
# 5. 2,000-session multi-harness + git repo cold vs warm benchmark with exact parity.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
LIB="${ROOT}/scripts/lib"
DEBRIEF="${ROOT}/scripts/debrief.sh"

TMP="$(mktemp -d)"
trap 'chmod -R u+w "${TMP}" 2>/dev/null || true; rm -rf "${TMP}"' EXIT

export HOME="${TMP}/home"
export DEBRIEF_DATA_DIR="${TMP}/data"
export XDG_DATA_HOME="${TMP}/xdg-data"
export XDG_CONFIG_HOME="${TMP}/xdg-config"
mkdir -p "${HOME}" "${DEBRIEF_DATA_DIR}" "${XDG_DATA_HOME}" "${XDG_CONFIG_HOME}"

PASS=0
FAIL=0
ok() {
	echo "ok - $1"
	PASS=$((PASS + 1))
}
no() {
	echo "FAIL - $1" >&2
	FAIL=$((FAIL + 1))
}

# ---------------------------------------------------------------------------
# 1. Fast fixed-depth discovery for agy and muse (decoy subtrees + active parity)
# ---------------------------------------------------------------------------
DISC_DIR="${TMP}/disc"
mkdir -p "${DISC_DIR}"

if python3 -B - "${LIB}" "${DISC_DIR}" <<'PY'; then
import os, sys, time
sys.path.insert(0, sys.argv[1])
import debrief_extract_agy as EX_AGY
import debrief_extract_muse as EX_MUSE

base = sys.argv[2]
now = time.time()

# Build agy CLI + app roots with duplicate conv-1 (CLI newer) + conv-2 + deep decoy subtrees
agy_cli_brain = os.path.join(base, "agy-cli", "brain")
agy_app_brain = os.path.join(base, "agy-app", "brain")
c1_old = os.path.join(agy_app_brain, "conv-1", ".system_generated", "logs", "transcript.jsonl")
c1_new = os.path.join(agy_cli_brain, "conv-1", ".system_generated", "logs", "transcript.jsonl")
c2_new = os.path.join(agy_cli_brain, "conv-2", ".system_generated", "logs", "transcript.jsonl")
for p, mt in ((c1_old, now - 100), (c1_new, now - 10), (c2_new, now - 5)):
    os.makedirs(os.path.dirname(p), exist_ok=True)
    with open(p, "w", encoding="utf-8") as fh:
        fh.write('{"created_at":"2026-12-01T10:00:00Z","type":"USER_INPUT","content":"hi"}\n')
    os.utime(p, (mt, mt))

# Plant 600 decoy files inside deep agy artifacts/scratch/steps trees + bogus nested transcript.jsonl
for cid in ("conv-1", "conv-decoy"):
    for sub in ("artifacts/a/b/c", "scratch/x/y/z", ".system_generated/steps/s1/s2"):
        ddir = os.path.join(agy_cli_brain, cid, sub)
        os.makedirs(ddir, exist_ok=True)
        for i in range(100):
            with open(os.path.join(ddir, f"junk-{i:03d}.txt"), "w", encoding="utf-8") as fh:
                fh.write("x")
    # Fake transcript inside artifacts (not under .system_generated/logs) must NOT be discovered
    fake_t = os.path.join(agy_cli_brain, cid, "artifacts", ".system_generated", "logs", "transcript.jsonl")
    os.makedirs(os.path.dirname(fake_t), exist_ok=True)
    with open(fake_t, "w", encoding="utf-8") as fh:
        fh.write('{"type":"USER_INPUT","content":"decoy"}\n')

# Build muse sessions with top-level + nested subagent + deep decoy trees (600+ junk files)
muse_root = os.path.join(base, "muse", "sessions")
m_top = os.path.join(muse_root, "sess-top", "session.jsonl")
m_sub1 = os.path.join(muse_root, "sess-top", "subagent", "child-1", "session.jsonl")
m_sub2 = os.path.join(muse_root, "sess-top", "subagent", "child-1", "subagent", "grandchild-1", "session.jsonl")
for p, mt in ((m_top, now - 20), (m_sub1, now - 15), (m_sub2, now - 12)):
    os.makedirs(os.path.dirname(p), exist_ok=True)
    with open(p, "w", encoding="utf-8") as fh:
        fh.write('{"record_type":"event","payload_type":"runtime.user_intent.accepted","recorded_at":1796119200000000,"stream":{"id":"s"},"payload":{}}\n')
    os.utime(p, (mt, mt))

for sub in ("sess-top/artifacts/d1/d2", "sess-top/scratch/e1/e2", "decoy-dir/f1/f2"):
    ddir = os.path.join(muse_root, sub)
    os.makedirs(ddir, exist_ok=True)
    for i in range(200):
        with open(os.path.join(ddir, f"junk-{i:03d}.bin"), "w", encoding="utf-8") as fh:
            fh.write("x")
    with open(os.path.join(ddir, "session.jsonl"), "w", encoding="utf-8") as fh:
        fh.write('{"decoy":true}\n')

# Prove os.walk is NEVER called and decoy dirs are NEVER opened by os.scandir
orig_walk = os.walk
orig_scandir = os.scandir
scanned_dirs = []

def forbid_walk(*a, **kw):
    raise AssertionError("os.walk must not be called by fixed-depth agy/muse discovery")

def tracking_scandir(path="."):
    scanned_dirs.append(os.path.abspath(str(path)))
    return orig_scandir(path)

os.walk = forbid_walk
os.scandir = tracking_scandir
try:
    agy_found = EX_AGY.discover([agy_app_brain, agy_cli_brain], 0)
    # Also verify parent-of-brain root works
    agy_parent = EX_AGY.discover([os.path.join(base, "agy-cli")], 0)
    muse_found = EX_MUSE.discover([muse_root], 0)
    # Also verify parent-of-sessions root and grandparent (<root>/<entry>/sessions) fallback work
    muse_parent = EX_MUSE.discover([os.path.join(base, "muse")], 0)
    muse_grandparent = EX_MUSE.discover([base], 0)
finally:
    os.walk = orig_walk
    os.scandir = orig_scandir

agy_paths = [p for p, _ in agy_found]
assert agy_paths == [c2_new, c1_new], f"unexpected agy paths: {agy_paths}"
assert [p for p, _ in agy_parent] == [c2_new, c1_new], agy_parent

muse_paths = [p for p, _ in muse_found]
assert set(muse_paths) == {m_top, m_sub1, m_sub2} and len(muse_paths) == 3, muse_paths
assert set(p for p, _ in muse_parent) == {m_top, m_sub1, m_sub2}, muse_parent
assert set(p for p, _ in muse_grandparent) == {m_top, m_sub1, m_sub2}, muse_grandparent

for sd in scanned_dirs:
    rel_parts = set(os.path.relpath(sd, base).split(os.sep))
    assert not (rel_parts & {"artifacts", "scratch", "steps", "f1", "f2", "d1", "d2", "e1", "e2"}), (
        f"decoy directory was entered by scandir: {sd}"
    )

# Append to active transcript and advance mtime -> updated mtime immediately observed
with open(m_top, "a", encoding="utf-8") as fh:
    fh.write('{"record_type":"event","payload_type":"runtime.user_intent.accepted","recorded_at":1796119260000000,"stream":{"id":"s"},"payload":{}}\n')
os.utime(m_top, (now + 5, now + 5))
muse_after = dict(EX_MUSE.discover([muse_root], now))
assert m_top in muse_after and abs(muse_after[m_top] - (now + 5)) < 1.0, muse_after

# Mixed-layout Muse: root holding its own session.jsonl alongside root/sessions/live-sid/session.jsonl
muse_mix = os.path.join(base, "muse-mixed")
muse_mix_root_sess = os.path.join(muse_mix, "session.jsonl")
muse_mix_live_sess = os.path.join(muse_mix, "sessions", "live-sid", "session.jsonl")
for p in (muse_mix_root_sess, muse_mix_live_sess):
    os.makedirs(os.path.dirname(p), exist_ok=True)
    with open(p, "w", encoding="utf-8") as fh:
        fh.write('{"record_type":"event","payload_type":"runtime.user_intent.accepted","recorded_at":1796119200000000,"stream":{"id":"s"},"payload":{}}\n')
since_cut = now - 50
# (a) Stale root/session.jsonl + live root/sessions/live-sid/session.jsonl -> yields live-sid
os.utime(muse_mix_root_sess, (now - 500, now - 500))
os.utime(muse_mix_live_sess, (now - 5, now - 5))
muse_mix_stale = [p for p, _ in EX_MUSE.discover([muse_mix], since_cut)]
assert muse_mix_stale == [muse_mix_live_sess], f"stale root/session.jsonl dropped nested session: {muse_mix_stale}"
# (b) Fresh root/session.jsonl + live root/sessions/live-sid/session.jsonl -> yields BOTH
os.utime(muse_mix_root_sess, (now - 10, now - 10))
muse_mix_fresh = [p for p, _ in EX_MUSE.discover([muse_mix], since_cut)]
assert set(muse_mix_fresh) == {muse_mix_root_sess, muse_mix_live_sess} and len(muse_mix_fresh) == 2, (
    f"fresh root/session.jsonl dropped nested session: {muse_mix_fresh}"
)

# Mixed-layout Agy: brain holding its own .system_generated/logs/transcript.jsonl alongside brain/conv-1/...
agy_mix_parent = os.path.join(base, "agy-mixed")
agy_mix_brain = os.path.join(agy_mix_parent, "brain")
agy_mix_root_t = os.path.join(agy_mix_brain, ".system_generated", "logs", "transcript.jsonl")
agy_mix_conv1_t = os.path.join(agy_mix_brain, "conv-1", ".system_generated", "logs", "transcript.jsonl")
for p in (agy_mix_root_t, agy_mix_conv1_t):
    os.makedirs(os.path.dirname(p), exist_ok=True)
    with open(p, "w", encoding="utf-8") as fh:
        fh.write('{"created_at":"2026-12-01T10:00:00Z","type":"USER_INPUT","content":"hi"}\n')
# (a) Stale brain/.system_generated/logs/transcript.jsonl + live brain/conv-1/... -> yields conv-1
os.utime(agy_mix_root_t, (now - 500, now - 500))
os.utime(agy_mix_conv1_t, (now - 5, now - 5))
agy_mix_stale_brain = [p for p, _ in EX_AGY.discover([agy_mix_brain], since_cut)]
agy_mix_stale_parent = [p for p, _ in EX_AGY.discover([agy_mix_parent], since_cut)]
assert agy_mix_stale_brain == [agy_mix_conv1_t], f"stale brain transcript dropped conv-1: {agy_mix_stale_brain}"
assert agy_mix_stale_parent == [agy_mix_conv1_t], f"stale brain transcript (via parent) dropped conv-1: {agy_mix_stale_parent}"
# (b) Fresh brain/.system_generated/logs/transcript.jsonl + live brain/conv-1/... -> yields BOTH
os.utime(agy_mix_root_t, (now - 10, now - 10))
agy_mix_fresh_brain = [p for p, _ in EX_AGY.discover([agy_mix_brain], since_cut)]
agy_mix_fresh_parent = [p for p, _ in EX_AGY.discover([agy_mix_parent], since_cut)]
assert set(agy_mix_fresh_brain) == {agy_mix_root_t, agy_mix_conv1_t} and len(agy_mix_fresh_brain) == 2, (
    f"fresh brain transcript dropped conv-1: {agy_mix_fresh_brain}"
)
assert set(agy_mix_fresh_parent) == {agy_mix_root_t, agy_mix_conv1_t} and len(agy_mix_fresh_parent) == 2, (
    f"fresh brain transcript (via parent) dropped conv-1: {agy_mix_fresh_parent}"
)
PY
	ok "fixed-depth agy/muse discovery skips deep decoy subtrees without os.walk and preserves active/subagent/mixed-layout parity"
else
	no "fixed-depth agy/muse discovery"
fi

# ---------------------------------------------------------------------------
# 2. Bulk SQLite pre-check + exact invalidation + lazy digest loading
# ---------------------------------------------------------------------------
LAZY_DIR="${TMP}/lazy"
mkdir -p "${LAZY_DIR}/transcripts/claude/proj" "${LAZY_DIR}/transcripts/muse" "${LAZY_DIR}/cache" "${LAZY_DIR}/out"

if python3 -B - "${LIB}" "${LAZY_DIR}" <<'PY'; then
import io, json, os, sys, time
from types import SimpleNamespace
sys.path.insert(0, sys.argv[1])

import debrief_common
import debrief_meta_index as MI
import debrief_pipeline as PIP

base = sys.argv[2]
cl_dir = os.path.join(base, "transcripts", "claude", "proj")
mu_dir = os.path.join(base, "transcripts", "muse")
cache_dir = os.path.join(base, "cache")
out_dir = os.path.join(base, "out")
now = time.time()

def write_claude(sid, prompts=2, skill="alpha", mtime_offset=-60):
    p = os.path.join(cl_dir, f"{sid}.jsonl")
    recs = [
        {"type": "user", "message": {"role": "user", "content": [{"type": "text", "text": f"Start {sid}"}]},
         "timestamp": "2026-12-01T10:00:00.000Z", "sessionId": sid},
        {"type": "assistant", "message": {"role": "assistant", "model": "claude-sonnet-4-5",
         "usage": {"input_tokens": 100, "output_tokens": 40},
         "content": [
             {"type": "tool_use", "id": "t1", "name": "Skill", "input": {"skill": skill}},
             {"type": "tool_use", "id": "t2", "name": "Read", "input": {"file_path": "a.py"}},
             {"type": "tool_use", "id": "t3", "name": "Read", "input": {"file_path": "b.py"}},
         ]}, "timestamp": "2026-12-01T10:00:05.000Z", "sessionId": sid},
    ]
    if prompts >= 2:
        recs.append({"type": "user", "message": {"role": "user", "content": [{"type": "text", "text": "Finish"}]},
                     "timestamp": "2026-12-01T10:00:10.000Z", "sessionId": sid})
    with open(p, "w", encoding="utf-8") as fh:
        for r in recs:
            fh.write(json.dumps(r) + "\n")
    mt = now + mtime_offset
    os.utime(p, (mt, mt))
    return p, mt

# Create: 5 facet-cached claude sessions, 2 trivial claude sessions, 2 uncached claude sessions,
# plus 1 uncached muse parent+child session (newest -> selected when max_new=1)
cached_paths = {}
for i in range(5):
    sid = f"cached-{i:02d}"
    p, mt = write_claude(sid, prompts=2, mtime_offset=-300 + i)
    cached_paths[sid] = (p, mt)

# Trivial sessions (1 prompt, 0 tools)
for i in range(2):
    sid = f"trivial-{i:02d}"
    p = os.path.join(cl_dir, f"{sid}.jsonl")
    with open(p, "w", encoding="utf-8") as fh:
        fh.write(json.dumps({"type": "user", "message": {"role": "user", "content": "hi"},
                             "timestamp": "2026-12-01T10:00:00.000Z", "sessionId": sid}) + "\n")
    os.utime(p, (now - 200 + i, now - 200 + i))

# 2 uncached claude sessions (older than muse parent so deferred when max_new=1)
write_claude("deferred-01", prompts=2, mtime_offset=-150)
write_claude("deferred-02", prompts=2, mtime_offset=-140)

# Uncached muse parent + child (newest -> selected when max_new=1)
mp_dir = os.path.join(mu_dir, "muse-parent")
mc_dir = os.path.join(mp_dir, "subagent", "muse-child")
os.makedirs(mc_dir, exist_ok=True)
mp_path = os.path.join(mp_dir, "session.jsonl")
mc_path = os.path.join(mc_dir, "session.jsonl")
with open(mp_path, "w", encoding="utf-8") as fh:
    fh.write(json.dumps({"record_type": "event", "payload_type": "runtime.user_intent.accepted", "recorded_at": 1796119200000000, "stream": {"id": "muse-parent"}, "payload": {"text": "Run task"}}) + "\n")
    fh.write(json.dumps({"record_type": "event", "payload_type": "runtime.user_intent.accepted", "recorded_at": 1796119210000000, "stream": {"id": "muse-parent"}, "payload": {"text": "Check child"}}) + "\n")
    fh.write(json.dumps({"record_type": "event", "payload_type": "subagent.control.child_session_bound", "recorded_at": 1796119205000000, "stream": {"id": "muse-parent"}, "payload": {"record": {"child_session_id": "muse-child"}}}) + "\n")
with open(mc_path, "w", encoding="utf-8") as fh:
    fh.write(json.dumps({"record_type": "event", "payload_type": "runtime.session", "recorded_at": 1796119206000000, "stream": {"id": "muse-child"}, "payload": {"event": {"kind": "assistant_message_committed", "text": "Child done."}}}) + "\n")
os.utime(mp_path, (now - 10, now - 10))
os.utime(mc_path, (now - 9, now - 9))

def run_prepare(max_new=10):
    args = SimpleNamespace(
        harness="claude,muse", since="", days=None, all_time=True, project="",
        current=False, current_cwd="", session=[], sessions_file="", no_children=False,
        max_new=max_new, batch_size=10, cache_dir=cache_dir, out_dir=out_dir,
        transcript_root=[cl_dir, mu_dir], claude_facets_dir="", no_claude_import=True,
        aliases="",
    )
    buf = io.StringIO()
    old = sys.stdout
    sys.stdout = buf
    try:
        PIP.cmd_prepare(args)
    finally:
        sys.stdout = old
    return json.loads(buf.getvalue())

# Cold prepare populates meta_index.db + metas + digests
m_cold = run_prepare(max_new=10)
assert m_cold["sessions_discovered"] == 11 and m_cold["rolled_up_children"] == 1, m_cold

# Write facets for the 5 cached sessions
os.makedirs(os.path.join(cache_dir, "facets"), exist_ok=True)
for sid, (_, mt) in cached_paths.items():
    with open(os.path.join(cache_dir, "facets", f"claude__{sid}.json"), "w", encoding="utf-8") as fh:
        json.dump({
            "session_id": sid, "harness": "claude", "source_mtime": mt,
            "underlying_goal": "g", "goal_categories": {"testing": 1},
            "outcome": "fully_achieved", "satisfaction": "satisfied",
            "friction_counts": {}, "primary_success": "good_debugging",
            "session_type": "single_task", "brief_summary": "ok",
        }, fh)

# Warm prepare with max_new=1: prove 1 bulk SQLite query, 0 per-file lookup_by_source,
# and ONLY muse-parent + muse-child digests read (ZERO reads for cached/trivial/deferred!)
dig_dir_abs = os.path.abspath(os.path.join(cache_dir, "digests")) + os.sep
digest_reads = []
bulk_calls = [0]
per_file_calls = [0]

orig_pip_read = PIP.read_json
orig_bulk = PIP.load_source_index
orig_lookup = PIP.lookup_by_source

def wrap_read(path):
    ap = os.path.abspath(path)
    if ap.startswith(dig_dir_abs):
        digest_reads.append(os.path.basename(ap))
    return orig_pip_read(path)

def wrap_bulk(*a, **kw):
    bulk_calls[0] += 1
    return orig_bulk(*a, **kw)

def wrap_lookup(*a, **kw):
    per_file_calls[0] += 1
    return orig_lookup(*a, **kw)

PIP.read_json = wrap_read
PIP.load_source_index = wrap_bulk
PIP.lookup_by_source = wrap_lookup
try:
    m_warm = run_prepare(max_new=1)
finally:
    PIP.read_json = orig_pip_read
    PIP.load_source_index = orig_bulk
    PIP.lookup_by_source = orig_lookup

assert bulk_calls[0] == 1, f"expected 1 bulk load_source_index call, got {bulk_calls[0]}"
assert per_file_calls[0] == 0, f"expected 0 per-file lookup_by_source calls, got {per_file_calls[0]}"
assert m_warm["facets_already_cached"] == 5 and m_warm["skipped_trivial"] == 2, m_warm
assert m_warm["facets_queued"] == 1 and m_warm["facets_deferred_by_cap"] == 2, m_warm
assert set(digest_reads) == {"muse__muse-parent.json", "muse__muse-child.json"}, f"unexpected digest reads: {digest_reads}"

# Verify child rollup was still attached cleanly onto the selected muse-parent digest
batch_data = json.load(open(m_warm["batch_files"][0], encoding="utf-8"))
assert len(batch_data["digests"]) == 1
assert batch_data["digests"][0]["session_id"] == "muse-parent"
assert batch_data["digests"][0]["rolled_up_children"] == 1
assert batch_data["digests"][0]["child_summaries"][0]["final_note"] == "Child done."

# Warm prepare with max_new=0 -> ZERO digest reads!
digest_reads.clear()
PIP.read_json = wrap_read
try:
    m_zero = run_prepare(max_new=0)
finally:
    PIP.read_json = orig_pip_read
assert m_zero["facets_queued"] == 0 and digest_reads == [], f"expected 0 digest reads, got {digest_reads}"

# Exact invalidation checks on bulk SQLite pre-check:
# (a) Same mtime, changed file size -> must re-extract!
p0, mt0 = cached_paths["cached-00"]
with open(p0, "a", encoding="utf-8") as fh:
    fh.write(json.dumps({"type": "user", "message": {"role": "user", "content": [{"type": "text", "text": "Extra prompt"}]},
                         "timestamp": "2026-12-01T10:00:30.000Z", "sessionId": "cached-00"}) + "\n")
os.utime(p0, (mt0, mt0))  # Preserve exact mtime! Only size changed!
run_prepare(max_new=0)
cm0 = json.load(open(os.path.join(cache_dir, "meta", "claude__cached-00.json"), encoding="utf-8"))
assert cm0["prompts"] == 3, f"size change with same mtime failed to re-extract: {cm0['prompts']}"

# (b) Changed mtime -> must re-extract!
os.utime(p0, (mt0 + 10, mt0 + 10))
run_prepare(max_new=0)
cm0b = json.load(open(os.path.join(cache_dir, "meta", "claude__cached-00.json"), encoding="utf-8"))
assert abs(cm0b["source_mtime"] - (mt0 + 10)) < 1.0, cm0b["source_mtime"]

# (c) Corrupted meta_version in SQLite + meta JSON -> must re-extract!
con = MI.open_meta_index(cache_dir)
con.execute("UPDATE meta_entries SET meta_version = 1 WHERE harness='claude' AND session_id='cached-01'")
con.commit()
con.close()
m1_path = os.path.join(cache_dir, "meta", "claude__cached-01.json")
m1 = json.load(open(m1_path, encoding="utf-8"))
m1["meta_version"] = 1
json.dump(m1, open(m1_path, "w", encoding="utf-8"))
run_prepare(max_new=0)
m1_after = json.load(open(m1_path, encoding="utf-8"))
assert m1_after["meta_version"] == debrief_common.META_SCHEMA_VERSION, m1_after["meta_version"]

# (d) Changed aliases (config_hash) -> must re-extract with new canonical skill name!
alias_file = os.path.join(base, "aliases.tsv")
with open(alias_file, "w", encoding="utf-8") as fh:
    fh.write("alpha\talpha-renamed\n")
debrief_common.configure_aliases(alias_file)
try:
    run_prepare(max_new=0)
finally:
    debrief_common.ALIASES.clear()
cm2 = json.load(open(os.path.join(cache_dir, "meta", "claude__cached-02.json"), encoding="utf-8"))
assert cm2["skill_loads"] == ["alpha-renamed"], cm2["skill_loads"]

# (e) _load_digest_lazy succeeds on read-only cache dir when re-extracting a missing digest
import stat as _stat
ro_dig_cache = os.path.join(base, "ro-dig-cache")
os.makedirs(os.path.join(ro_dig_cache, "digests"), exist_ok=True)
p_ro, mt_ro = cached_paths["cached-03"]
ro_key = "claude__cached-03"
ro_metas = {ro_key: {"id": "cached-03", "harness": "claude", "source_path": p_ro, "source_mtime": mt_ro}}
ro_digs = {}
os.chmod(os.path.join(ro_dig_cache, "digests"), _stat.S_IRUSR | _stat.S_IXUSR)
os.chmod(ro_dig_cache, _stat.S_IRUSR | _stat.S_IXUSR)
try:
    re_dig = PIP._load_digest_lazy(ro_dig_cache, ro_key, ro_metas, ro_digs, {}, {})
    assert isinstance(re_dig, dict) and re_dig.get("session_id") == "cached-03", f"expected re-extracted digest on RO cache, got {re_dig}"
    assert ro_digs.get(ro_key) == re_dig
finally:
    os.chmod(ro_dig_cache, _stat.S_IRWXU)
    os.chmod(os.path.join(ro_dig_cache, "digests"), _stat.S_IRWXU)

# (f) manifest["facets_queued"] matches actual emitted batch item count when a digest cannot be loaded
def _fail_one_lazy(orig_fn):
    def _inner(cdir, key, mbk, dbk, adb, odb):
        if key == "claude__deferred-01":
            return None
        return orig_fn(cdir, key, mbk, dbk, adb, odb)
    return _inner

orig_lazy = PIP._load_digest_lazy
PIP._load_digest_lazy = _fail_one_lazy(orig_lazy)
try:
    m_partial = run_prepare(max_new=10)
finally:
    PIP._load_digest_lazy = orig_lazy
emitted_total = sum(len(json.load(open(bf, encoding="utf-8"))["digests"]) for bf in m_partial["batch_files"])
assert m_partial["facets_queued"] == emitted_total, (
    f"facets_queued ({m_partial['facets_queued']}) diverged from emitted batch count ({emitted_total})"
)
assert emitted_total >= 1, m_partial
PY
	ok "bulk SQLite pre-check (1 query + exact mtime/size/version/config invalidation) & lazy digest loading verified"
else
	no "bulk SQLite pre-check & lazy digest loading"
fi

# ---------------------------------------------------------------------------
# 3. SQLite HEAD-keyed git_cache (_collect_git_stats + discover_changepoints)
# ---------------------------------------------------------------------------
GIT_WORK="${TMP}/gitcache"
mkdir -p "${GIT_WORK}"

if python3 -B - "${LIB}" "${GIT_WORK}" <<'PY'; then
import os, sqlite3, stat, subprocess, sys, time
sys.path.insert(0, sys.argv[1])

import debrief_changepoints as CP
import debrief_hooks as HOOKS
import debrief_meta_index as MI

base = sys.argv[2]
repo = os.path.join(base, "repo")
ext_skills = os.path.join(base, "global-skills")
cache_dir = os.path.join(base, "cache")
os.makedirs(os.path.join(repo, "skills", "sk-one"), exist_ok=True)
os.makedirs(os.path.join(repo, "skills", "sk-two"), exist_ok=True)
os.makedirs(os.path.join(repo, "hooks"), exist_ok=True)
os.makedirs(os.path.join(ext_skills, "ext-skill"), exist_ok=True)
os.makedirs(cache_dir, exist_ok=True)

def git(args, env_extra=None):
    env = os.environ.copy()
    env.update({
        "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t",
        "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@t",
    })
    if env_extra:
        env.update(env_extra)
    subprocess.check_call(["git", "-C", repo] + args, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

subprocess.check_call(["git", "init", "-q", repo])
open(os.path.join(repo, "skills", "sk-one", "SKILL.md"), "w").write("# sk-one v1\n")
open(os.path.join(repo, "skills", "sk-two", "SKILL.md"), "w").write("# sk-two v1\n")
open(os.path.join(repo, "hooks", "guard.sh"), "w").write("#!/bin/bash\nexit 0\n")
git(["add", "-A"])
git(["commit", "-q", "-m", "old commit"], {"GIT_AUTHOR_DATE": "2026-11-05T10:00:00Z", "GIT_COMMITTER_DATE": "2026-11-05T10:00:00Z"})

open(os.path.join(repo, "skills", "sk-one", "SKILL.md"), "w").write("# sk-one v2 updated content\nline2\n")
git(["add", "-A"])
git(["commit", "-q", "-m", "recent commit"], {"GIT_AUTHOR_DATE": "2026-11-28T10:00:00Z", "GIT_COMMITTER_DATE": "2026-11-28T10:00:00Z"})

# Untracked skill inside repo + non-git external skill
os.makedirs(os.path.join(repo, "skills", "sk-untracked"), exist_ok=True)
untracked_md = os.path.join(repo, "skills", "sk-untracked", "SKILL.md")
open(untracked_md, "w").write("# untracked v1\n")
t1 = time.time() - 500
os.utime(untracked_md, (t1, t1))

ext_md = os.path.join(ext_skills, "ext-skill", "SKILL.md")
open(ext_md, "w").write("# external v1\n")
os.utime(ext_md, (t1, t1))

# Uncached reference results
ref_stats_all = HOOKS._collect_git_stats(repo, "")
ref_stats_7d = HOOKS._collect_git_stats(repo, "2026-11-25")
ref_stats_30d = HOOKS._collect_git_stats(repo, "2026-11-01")
assert ref_stats_7d["commits"] == 1 and ref_stats_30d["commits"] == 2, (ref_stats_7d, ref_stats_30d)
ref_cp = CP.discover_changepoints(skills_dirs=[os.path.join(repo, "skills"), ext_skills], repo_paths=[repo])

# Cold cached calls populate git_cache
cold_stats_7d = HOOKS._collect_git_stats(repo, "2026-11-25", cache_dir=cache_dir)
cold_stats_30d = HOOKS._collect_git_stats(repo, "2026-11-01", cache_dir=cache_dir)
cold_cp = CP.discover_changepoints(skills_dirs=[os.path.join(repo, "skills"), ext_skills], repo_paths=[repo], cache_dir=cache_dir)
assert cold_stats_7d == ref_stats_7d, (cold_stats_7d, ref_stats_7d)
assert cold_stats_30d == ref_stats_30d, (cold_stats_30d, ref_stats_30d)
assert cold_cp == ref_cp, (cold_cp, ref_cp)

# Verify git_cache rows exist in meta_index.db
con = sqlite3.connect(os.path.join(cache_dir, "meta_index.db"))
kinds = sorted(r[0] for r in con.execute("SELECT DISTINCT kind FROM git_cache").fetchall())
con.close()
assert kinds == ["changepoints", "git_stats"], kinds

# Warm cached calls: instrument subprocess.run & subprocess.check_output to prove ZERO git log/diff-tree/show!
orig_run = subprocess.run
orig_chk = subprocess.check_output
git_log_calls = []

def track_run(cmd, *a, **kw):
    if isinstance(cmd, (list, tuple)) and "git" in str(cmd[0]) and "log" in cmd:
        git_log_calls.append(cmd)
    return orig_run(cmd, *a, **kw)

def track_chk(cmd, *a, **kw):
    if isinstance(cmd, (list, tuple)) and "git" in str(cmd[0]) and any(x in cmd for x in ("log", "diff-tree", "show")):
        git_log_calls.append(cmd)
    return orig_chk(cmd, *a, **kw)

subprocess.run = track_run
subprocess.check_output = track_chk
try:
    warm_stats_7d = HOOKS._collect_git_stats(repo, "2026-11-25", cache_dir=cache_dir)
    warm_stats_30d = HOOKS._collect_git_stats(repo, "2026-11-01", cache_dir=cache_dir)
    warm_cp = CP.discover_changepoints(skills_dirs=[os.path.join(repo, "skills"), ext_skills], repo_paths=[repo], cache_dir=cache_dir)
finally:
    subprocess.run = orig_run
    subprocess.check_output = orig_chk

assert git_log_calls == [], f"warm git_cache should run 0 git log/diff-tree/show calls, got: {git_log_calls}"
assert warm_stats_7d == ref_stats_7d and warm_stats_30d == ref_stats_30d
assert warm_cp == ref_cp

# Untracked in-repo skill & non-git external skill mtime bump while HEAD unchanged -> MUST reflect live mtime!
t2 = time.time() + 100
os.utime(untracked_md, (t2, t2))
os.utime(ext_md, (t2, t2))
warm_cp_live = CP.discover_changepoints(skills_dirs=[os.path.join(repo, "skills"), ext_skills], repo_paths=[repo], cache_dir=cache_dir)
assert abs(warm_cp_live["skills"]["sk-untracked"]["edited_epoch"] - t2) < 1.0, warm_cp_live["skills"]["sk-untracked"]
assert abs(warm_cp_live["skills"]["ext-skill"]["edited_epoch"] - t2) < 1.0, warm_cp_live["skills"]["ext-skill"]

# Advance HEAD with a new commit -> automatic invalidation for both _collect_git_stats and discover_changepoints!
open(os.path.join(repo, "skills", "sk-two", "SKILL.md"), "w").write("# sk-two v2 brand new\n")
git(["add", "skills/sk-two/SKILL.md"])
git(["commit", "-q", "-m", "advance HEAD"], {"GIT_AUTHOR_DATE": "2026-12-01T12:00:00Z", "GIT_COMMITTER_DATE": "2026-12-01T12:00:00Z"})

after_stats_7d = HOOKS._collect_git_stats(repo, "2026-11-25", cache_dir=cache_dir)
after_cp = CP.discover_changepoints(skills_dirs=[os.path.join(repo, "skills"), ext_skills], repo_paths=[repo], cache_dir=cache_dir)
assert after_stats_7d["commits"] == 2, after_stats_7d
assert after_cp["skills"]["sk-two"]["edited_sha"] != ref_cp["skills"]["sk-two"]["edited_sha"], after_cp["skills"]["sk-two"]
assert after_cp["skills"]["sk-two"]["pre_edit_bytes"] == len("# sk-two v1\n"), after_cp["skills"]["sk-two"]

# Read-only cache directory degrades gracefully with exact output (no crash)
ro_cache = os.path.join(base, "ro-cache")
os.makedirs(ro_cache, exist_ok=True)
os.chmod(ro_cache, stat.S_IRUSR | stat.S_IXUSR)
try:
    ro_stats = HOOKS._collect_git_stats(repo, "2026-11-25", cache_dir=ro_cache)
    ro_cp = CP.discover_changepoints(skills_dirs=[os.path.join(repo, "skills")], repo_paths=[repo], cache_dir=ro_cache)
    assert ro_stats["commits"] == 2 and ro_cp["skills"]["sk-two"]["edited_sha"] == after_cp["skills"]["sk-two"]["edited_sha"]
finally:
    os.chmod(ro_cache, stat.S_IRWXU)

# Symlinked skills & hooks dirs pointing into a git repo: exact cached/uncached parity & zero cache poisoning!
sym_root = os.path.join(base, "symlink-overlay")
os.makedirs(sym_root, exist_ok=True)
sym_skills = os.path.join(sym_root, "skills")
sym_hooks = os.path.join(sym_root, "hooks")
os.symlink(os.path.join(repo, "skills"), sym_skills)
os.symlink(os.path.join(repo, "hooks"), sym_hooks)
sym_cache = os.path.join(base, "sym-cache")
os.makedirs(sym_cache, exist_ok=True)

sym_uncached = CP.discover_changepoints(skills_dirs=[sym_skills], repo_paths=[sym_root])
sym_cached = CP.discover_changepoints(skills_dirs=[sym_skills], repo_paths=[sym_root], cache_dir=sym_cache)
canon_uncached = CP.discover_changepoints(skills_dirs=[os.path.join(repo, "skills")], repo_paths=[repo])
_edit_keys = ("edited_epoch", "edited_at", "edited_sha", "source", "pre_edit_bytes")
def _core_cp(cp):
    return {
        "skills": {k: {ek: v.get(ek) for ek in _edit_keys} for k, v in (cp.get("skills") or {}).items()},
        "hooks": {ek: cp["hooks"].get(ek) for ek in _edit_keys} if cp.get("hooks") else None,
    }
assert _core_cp(sym_uncached) == _core_cp(canon_uncached), (sym_uncached, canon_uncached)
assert sym_cached == sym_uncached, (sym_cached, sym_uncached)
assert sym_cached["skills"]["sk-one"]["source"] == "git" and sym_cached["skills"]["sk-one"]["edited_sha"]
assert sym_cached["skills"]["sk-two"]["source"] == "git" and sym_cached["skills"]["sk-two"]["edited_sha"]
assert sym_cached["hooks"] and sym_cached["hooks"]["source"] == "git" and sym_cached["hooks"]["edited_sha"]

# Subsequent canonical run against same sym_cache must hit warm cache with 0 git log calls and zero poisoning
git_log_calls.clear()
subprocess.run = track_run
subprocess.check_output = track_chk
try:
    canon_after_sym = CP.discover_changepoints(skills_dirs=[os.path.join(repo, "skills")], repo_paths=[repo], cache_dir=sym_cache)
finally:
    subprocess.run = orig_run
    subprocess.check_output = orig_chk
assert git_log_calls == [], f"canonical run after symlink run should hit warm cache, got: {git_log_calls}"
assert canon_after_sym == canon_uncached, (canon_after_sym, canon_uncached)

# Linked git worktree + shared git_memo: single rev-parse call across discover_changepoints + _collect_git_stats
wt_dir = os.path.join(base, "repo-wt")
git(["worktree", "add", "-q", "-b", "wt-test", wt_dir])
wt_cache = os.path.join(base, "wt-cache")
os.makedirs(wt_cache, exist_ok=True)
wt_conn = MI.open_meta_index(wt_cache)
wt_memo = {}
rev_parse_calls = []

def track_rev_parse(cmd, *a, **kw):
    if isinstance(cmd, (list, tuple)) and "git" in str(cmd[0]) and "rev-parse" in cmd:
        rev_parse_calls.append(cmd)
    return orig_chk(cmd, *a, **kw)

subprocess.check_output = track_rev_parse
try:
    wt_cp = CP.discover_changepoints(skills_dirs=[os.path.join(wt_dir, "skills")], repo_paths=[wt_dir], index_conn=wt_conn, git_memo=wt_memo)
    wt_stats = HOOKS._collect_git_stats(wt_dir, "2026-11-25", index_conn=wt_conn, git_memo=wt_memo)
finally:
    subprocess.check_output = orig_chk
    wt_conn.close()

assert len(rev_parse_calls) == 1, f"expected exactly 1 rev-parse across worktree discover_changepoints + _collect_git_stats, got {len(rev_parse_calls)}: {rev_parse_calls}"
assert wt_stats["commits"] == 2, wt_stats
assert wt_cp["skills"]["sk-two"]["edited_sha"] == after_cp["skills"]["sk-two"]["edited_sha"], wt_cp

# Relative since_str bypasses git_cache, and corrupt/incomplete cached git_stats row falls back safely
rel_stats = HOOKS._collect_git_stats(repo, "2 hours ago", cache_dir=cache_dir)
assert not rel_stats.get("unreadable"), rel_stats
con = sqlite3.connect(os.path.join(cache_dir, "meta_index.db"))
rel_rows = con.execute("SELECT scope_key FROM git_cache WHERE kind='git_stats' AND scope_key LIKE '%2 hours ago%'").fetchall()
assert rel_rows == [], f"relative since_str should bypass git_cache, found rows: {rel_rows}"
# Corrupt an existing git_stats row by dropping required keys -> must fall back to live git log cleanly
con.execute("UPDATE git_cache SET payload_json = '{\"commits\": 999}' WHERE kind = 'git_stats'")
con.commit()
con.close()
repaired_stats = HOOKS._collect_git_stats(repo, "2026-11-25", cache_dir=cache_dir)
assert repaired_stats["commits"] == 2 and "deleted" in repaired_stats, repaired_stats

# Multi-repo collect_git_stats_batch (>=2 repos): thread-safe cold miss collection + 0-thread/0-git-log warm hit!
repo2 = os.path.join(base, "repo-two")
os.makedirs(repo2, exist_ok=True)
def git2(args, extra_env=None):
    env = dict(os.environ)
    env.setdefault("GIT_AUTHOR_NAME", "Tester")
    env.setdefault("GIT_AUTHOR_EMAIL", "t@example.com")
    env.setdefault("GIT_COMMITTER_NAME", "Tester")
    env.setdefault("GIT_COMMITTER_EMAIL", "t@example.com")
    if extra_env:
        env.update(extra_env)
    subprocess.check_call(["git", "-C", repo2] + args, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

git2(["init", "-q"])
open(os.path.join(repo2, "README.md"), "w").write("repo2\n")
git2(["add", "README.md"])
git2(["commit", "-q", "-m", "repo2 commit"], {"GIT_AUTHOR_DATE": "2026-11-29T10:00:00Z", "GIT_COMMITTER_DATE": "2026-11-29T10:00:00Z"})

batch_cache = os.path.join(base, "batch-cache")
os.makedirs(batch_cache, exist_ok=True)
batch_conn = MI.open_meta_index(batch_cache)
batch_memo = {}
try:
    batch_cold = HOOKS.collect_git_stats_batch(
        [repo, repo2], "2026-11-25", index_conn=batch_conn, git_memo=batch_memo
    )
    assert len(batch_cold) == 2, batch_cold
    assert not batch_cold[0].get("unreadable") and batch_cold[0]["commits"] == 2, batch_cold[0]
    assert not batch_cold[1].get("unreadable") and batch_cold[1]["commits"] == 1, batch_cold[1]

    # Warm batch: 0 git log calls AND 0 ThreadPoolExecutor instantiations AND 0 SQLite thread errors!
    git_log_calls.clear()
    pool_used = []
    orig_pool = HOOKS.ThreadPoolExecutor
    class _GuardPool:
        def __init__(self, *a, **kw):
            pool_used.append((a, kw))
            raise AssertionError("warm collect_git_stats_batch should not spawn ThreadPoolExecutor")
    subprocess.run = track_run
    subprocess.check_output = track_chk
    HOOKS.ThreadPoolExecutor = _GuardPool
    try:
        batch_warm = HOOKS.collect_git_stats_batch(
            [repo, repo2], "2026-11-25", index_conn=batch_conn, git_memo=batch_memo
        )
    finally:
        HOOKS.ThreadPoolExecutor = orig_pool
        subprocess.run = orig_run
        subprocess.check_output = orig_chk
    assert git_log_calls == [], f"warm batch should run 0 git log calls, got: {git_log_calls}"
    assert pool_used == [], f"warm batch should not spawn workers, got: {pool_used}"
    assert batch_warm == batch_cold, (batch_warm, batch_cold)
finally:
    batch_conn.close()
PY
	ok "HEAD-keyed git_cache: exact parity, 0 warm git-log calls, HEAD invalidation, window isolation, live untracked/external mtimes, and read-only safety"
else
	no "HEAD-keyed git_cache"
fi

# ---------------------------------------------------------------------------
# 4. run_fingerprint, unchanged_since_prev, and no-op snapshot deduplication
# ---------------------------------------------------------------------------
FP_DIR="${TMP}/fp"
FP_CACHE="${FP_DIR}/cache"
FP_REPORTS="${FP_DIR}/reports"
FP_REPO="${FP_DIR}/repo"
FP_LOG="${FP_DIR}/skills-usage.jsonl"
mkdir -p "${FP_CACHE}/meta" "${FP_CACHE}/facets" "${FP_CACHE}/github" "${FP_REPORTS}" "${FP_REPO}/skills/demo-sk"

git -C "${FP_REPO}" init -q
git -C "${FP_REPO}" config user.email "test@example.com"
git -C "${FP_REPO}" config user.name "Test"
git -C "${FP_REPO}" remote add origin "https://github.com/example/demo-repo.git"
printf '# demo-sk v1\n' >"${FP_REPO}/skills/demo-sk/SKILL.md"
git -C "${FP_REPO}" add -A
git -C "${FP_REPO}" commit -q -m "init"

NOW="$(python3 -B -c 'import time; print(int(time.time()))')"
cat >"${FP_LOG}" <<EOF
{"ts":"2026-12-01T10:00:00Z","harness":"claude","session":"s-fp-1","type":"skill-load","detail":{"skill":"demo-sk"}}
EOF

python3 -B - "${FP_CACHE}" "${NOW}" <<'PY'
import json, os, sys
cdir, now = sys.argv[1], int(sys.argv[2])
for idx in range(5):
    sid = f"s-fp-{idx + 1}"
    with open(os.path.join(cdir, "meta", f"claude__{sid}.json"), "w", encoding="utf-8") as fh:
        json.dump({
            "meta_version": 13, "id": sid, "harness": "claude",
            "project": "/repo/demo", "workspaces": ["/repo/demo"],
            "first_ts": "2026-12-01T10:00:00Z", "last_ts": "2026-12-01T10:05:00Z",
            "first_epoch": now - 300 - idx * 10, "last_epoch": now - 100 - idx * 10,
            "source_mtime": now - 100 - idx * 10,
            "prompts": 4, "tool_calls": 8, "errors": {"Bash": 3},
            "error_categories": {"Command Failed": 3}, "tools": {"Read": 5, "Bash": 3},
            "interjection_reasons": {"redirect_goal": 2},
            "tokens_in": 1000, "tokens_out": 500, "cache_read": 2000, "cache_write": 100,
            "skill_loads": ["demo-sk"],
        }, fh)
    with open(os.path.join(cdir, "facets", f"claude__{sid}.json"), "w", encoding="utf-8") as fh:
        json.dump({
            "session_id": sid, "harness": "claude", "source_mtime": now - 100 - idx * 10,
            "underlying_goal": "Demo run", "goal_categories": {"testing": 1},
            "outcome": "partially_achieved", "satisfaction": "unsure",
            "friction_counts": {"tool_failure": 1}, "friction_detail": "minor error",
            "primary_success": "good_debugging", "session_type": "single_task",
            "brief_summary": "Completed demo run.",
        }, fh)
with open(os.path.join(cdir, "github", "example__demo-repo.reviews.json"), "w", encoding="utf-8") as fh:
    json.dump({"schema_version": 1, "repo": "example/demo-repo", "synced_at": "2026-12-01T10:00:00Z", "prs": []}, fh)
PY

AGG_A="${FP_DIR}/agg-a.json"
AGG_B="${FP_DIR}/agg-b.json"
bash "${DEBRIEF}" aggregate --cache-dir "${FP_CACHE}" --log "${FP_LOG}" --repo "${FP_REPO}" --reports-dir "${FP_REPORTS}" --compare-prev --out "${AGG_A}" >/dev/null
R1_JSON="$(bash "${DEBRIEF}" render --aggregate "${AGG_A}" --reports-dir "${FP_REPORTS}" --repo "${FP_REPO}" --json)"

# Identical rerun -> same run_fingerprint, unchanged_since_prev=True, render reuses snapshot without creating a second snap-*.json
bash "${DEBRIEF}" aggregate --cache-dir "${FP_CACHE}" --log "${FP_LOG}" --repo "${FP_REPO}" --reports-dir "${FP_REPORTS}" --compare-prev --out "${AGG_B}" >/dev/null
R2_JSON="$(bash "${DEBRIEF}" render --aggregate "${AGG_B}" --reports-dir "${FP_REPORTS}" --repo "${FP_REPO}" --json)"

# Explicit --snapshot-out override on unchanged run -> writes explicit file, still does NOT add duplicate snap-*.json
EXPLICIT_SNAP="${FP_DIR}/explicit-snap.json"
R3_JSON="$(bash "${DEBRIEF}" render --aggregate "${AGG_B}" --reports-dir "${FP_REPORTS}" --repo "${FP_REPO}" --snapshot-out "${EXPLICIT_SNAP}" --json)"

# --force-snapshot override on unchanged run -> writes a fresh second snap-*.json!
R4_JSON="$(bash "${DEBRIEF}" render --aggregate "${AGG_B}" --reports-dir "${FP_REPORTS}" --repo "${FP_REPO}" --force-snapshot --json)"

# Synthesis with agents_md_additions on same aggregate -> must NOT reuse synthesis-less snapshot!
SYN_FILE="${FP_DIR}/syn.json"
cat >"${SYN_FILE}" <<'EOF'
{
  "agents_md_additions": [
    {"target": "AGENTS.md", "snippet": "Always run targeted unit tests first.", "why": "Prevent recurring regressions"}
  ]
}
EOF
R5_JSON="$(bash "${DEBRIEF}" render --aggregate "${AGG_B}" --synthesis "${SYN_FILE}" --reports-dir "${FP_REPORTS}" --repo "${FP_REPO}" --json)"
# Second identical render with the same synthesis -> DOES reuse R5's snapshot!
R6_JSON="$(bash "${DEBRIEF}" render --aggregate "${AGG_B}" --synthesis "${SYN_FILE}" --reports-dir "${FP_REPORTS}" --repo "${FP_REPO}" --json)"

# Run debrief audit on the unchanged aggregate + rendered HTML
R2_HTML="$(python3 -B -c 'import json,sys; print(json.loads(sys.argv[1])["report"])' "${R2_JSON}")"
bash "${DEBRIEF}" audit --aggregate "${AGG_B}" --html "${R2_HTML}"

if python3 -B - "${AGG_A}" "${AGG_B}" "${R1_JSON}" "${R2_JSON}" "${R3_JSON}" "${R4_JSON}" "${R5_JSON}" "${R6_JSON}" "${FP_REPORTS}/snapshots" "${EXPLICIT_SNAP}" <<'PY'; then
import glob, json, os, sys
agg_a = json.load(open(sys.argv[1], encoding="utf-8"))
agg_b = json.load(open(sys.argv[2], encoding="utf-8"))
r1, r2, r3, r4, r5, r6 = (json.loads(x) for x in sys.argv[3:9])
sdir, explicit_snap = sys.argv[9], sys.argv[10]

fp_a = agg_a["meta"]["run_fingerprint"]
fp_b = agg_b["meta"]["run_fingerprint"]
assert isinstance(fp_a, str) and len(fp_a) == 64, fp_a
assert fp_a == fp_b, (fp_a, fp_b)
assert agg_a["meta"]["unchanged_since_prev"] is False
assert agg_b["meta"]["unchanged_since_prev"] is True, agg_b["meta"]
assert agg_b["diff_from_prev"]["unchanged_since_prev"] is True, agg_b["diff_from_prev"]

snap1 = json.load(open(r1["snapshot"], encoding="utf-8"))
assert snap1["run_fingerprint"] == fp_a, snap1

assert r2.get("snapshot_reused") is True and r2.get("unchanged_since_prev") is True, r2
assert r2["snapshot"] == r1["snapshot"], (r2, r1)

assert r3.get("snapshot_reused") is True and os.path.isfile(explicit_snap), r3
assert json.load(open(explicit_snap, encoding="utf-8"))["run_fingerprint"] == fp_a

assert r4.get("snapshot_reused") is not True, r4
assert r4["snapshot"] != r1["snapshot"], (r4, r1)

# R5 with synthesis must write a fresh snapshot containing the synthesized agents_rule recommendation
assert r5.get("snapshot_reused") is not True, f"synthesis render must not reuse synthesis-less snapshot: {r5}"
assert r5["snapshot"] != r4["snapshot"], (r5, r4)
snap5 = json.load(open(r5["snapshot"], encoding="utf-8"))
agents_recs = [rc for rc in snap5.get("recommendations", []) if rc.get("kind") == "agents_rule"]
assert len(agents_recs) == 1 and agents_recs[0]["target"] == "AGENTS.md", snap5.get("recommendations")

# R6 identical synthesis render must reuse R5's snapshot
assert r6.get("snapshot_reused") is True and r6["snapshot"] == r5["snapshot"], (r6, r5)

snaps = sorted(glob.glob(os.path.join(sdir, "snap-*.json")))
assert len(snaps) == 3, f"expected exactly 3 snap-*.json (initial + --force-snapshot + --synthesis), got {snaps}"
PY
	ok "run_fingerprint stability, unchanged_since_prev flags, no-op snap-*.json dedup, synthesis non-reuse, --snapshot-out/--force-snapshot overrides, and debrief audit pass"
else
	no "run_fingerprint & no-op snapshot dedup"
fi

# Verify snapshot_recommendations_match detects target_sha/location/location_path changes
# (unit test + E2E render with an edited external --skills-dir SKILL.md keeping run_fingerprint identical)
EXT_SKILLS_DIR="${FP_DIR}/ext-skills"
EXT_REPORTS_DIR="${FP_DIR}/ext-reports"
mkdir -p "${EXT_SKILLS_DIR}/demo-sk" "${EXT_REPORTS_DIR}"
printf '# demo-sk external v1\n' >"${EXT_SKILLS_DIR}/demo-sk/SKILL.md"

REXT1_JSON="$(bash "${DEBRIEF}" render --aggregate "${AGG_B}" --reports-dir "${EXT_REPORTS_DIR}" --repo "${FP_REPO}" --skills-dir "${EXT_SKILLS_DIR}" --json)"
REXT2_JSON="$(bash "${DEBRIEF}" render --aggregate "${AGG_B}" --reports-dir "${EXT_REPORTS_DIR}" --repo "${FP_REPO}" --skills-dir "${EXT_SKILLS_DIR}" --json)"
printf '# demo-sk external v2 updated content\n' >"${EXT_SKILLS_DIR}/demo-sk/SKILL.md"
REXT3_JSON="$(bash "${DEBRIEF}" render --aggregate "${AGG_B}" --reports-dir "${EXT_REPORTS_DIR}" --repo "${FP_REPO}" --skills-dir "${EXT_SKILLS_DIR}" --json)"

if python3 -B - "${LIB}" "${REXT1_JSON}" "${REXT2_JSON}" "${REXT3_JSON}" "${EXT_SKILLS_DIR}/demo-sk/SKILL.md" "${EXT_REPORTS_DIR}/snapshots" <<'PY'; then
import glob, hashlib, json, os, sys
sys.path.insert(0, sys.argv[1])
from debrief_diff import snapshot_recommendations_match

r1, r2, r3 = (json.loads(x) for x in sys.argv[2:5])
skill_md, sdir = sys.argv[5], sys.argv[6]

# Unit assertions on snapshot_recommendations_match
base_rec = {
    "rec_id": "rec_abc123456789",
    "kind": "skill_lifecycle",
    "action": "modify",
    "target": "demo-sk",
    "target_sha": "aaa111",
    "location": "global",
    "location_path": "~/.agents/skills/demo-sk/SKILL.md",
    "summary": "Fix command failures",
    "first_seen_at": "2026-12-01T00:00:00+00:00",
    "carry_over_count": 0,
}
# Volatile carry-over fields must NOT trigger mismatch
assert snapshot_recommendations_match(
    {"recommendations": [base_rec]},
    {"recommendations": [{**base_rec, "first_seen_at": "2026-12-02T00:00:00+00:00", "carry_over_count": 3}]},
) is True
# target_sha, location, and location_path changes MUST trigger mismatch
assert snapshot_recommendations_match(
    {"recommendations": [base_rec]},
    {"recommendations": [{**base_rec, "target_sha": "bbb222"}]},
) is False, "snapshot_recommendations_match ignored target_sha change"
assert snapshot_recommendations_match(
    {"recommendations": [base_rec]},
    {"recommendations": [{**base_rec, "location": "repo"}]},
) is False, "snapshot_recommendations_match ignored location change"
assert snapshot_recommendations_match(
    {"recommendations": [base_rec]},
    {"recommendations": [{**base_rec, "location_path": "skills/demo-sk/SKILL.md"}]},
) is False, "snapshot_recommendations_match ignored location_path change"

# E2E render assertions: external SKILL.md edit forces a new snapshot with updated target_sha
assert r1.get("snapshot_reused") is not True, r1
assert r2.get("snapshot_reused") is True and r2["snapshot"] == r1["snapshot"], (r2, r1)
assert r3.get("snapshot_reused") is not True, f"external SKILL.md target_sha edit wrongly reused snapshot: {r3}"
assert r3["snapshot"] != r1["snapshot"], (r3, r1)

snap1 = json.load(open(r1["snapshot"], encoding="utf-8"))
snap3 = json.load(open(r3["snapshot"], encoding="utf-8"))
assert snap1["run_fingerprint"] == snap3["run_fingerprint"], "test setup requires identical run_fingerprint"

rec1 = [rc for rc in snap1.get("recommendations", []) if rc.get("target") == "demo-sk"]
rec3 = [rc for rc in snap3.get("recommendations", []) if rc.get("target") == "demo-sk"]
assert len(rec1) == 1 and len(rec3) == 1, (rec1, rec3)
expected_sha2 = hashlib.sha256(open(skill_md, "rb").read()).hexdigest()
assert rec1[0]["target_sha"] and rec1[0]["target_sha"] != expected_sha2, (rec1[0], expected_sha2)
assert rec3[0]["target_sha"] == expected_sha2, (rec3[0], expected_sha2)

snaps = sorted(glob.glob(os.path.join(sdir, "snap-*.json")))
assert len(snaps) == 2, f"expected 2 snap-*.json (initial + post-edit), got {snaps}"
PY
	ok "snapshot_recommendations_match invalidates reuse on target_sha/location/location_path changes (unit + E2E external --skills-dir render)"
else
	no "snapshot_recommendations_match target_sha invalidation"
fi

# Verify run_fingerprint sensitivity to ALL 5 input classes:
# (1) new session, (2) new facet, (3) new git commit, (4) updated GitHub cache, (5) updated hook log
get_fp() {
	bash "${DEBRIEF}" aggregate --cache-dir "${FP_CACHE}" --log "${FP_LOG}" --repo "${FP_REPO}" --reports-dir "${FP_REPORTS}" |
		python3 -B -c 'import json,sys; print(json.load(sys.stdin)["meta"]["run_fingerprint"])'
}

FP_BASE="$(get_fp)"

# (1) New session
python3 -B - "${FP_CACHE}/meta/claude__s-fp-new.json" "${NOW}" <<'PY'
import json, sys
now = int(sys.argv[2])
with open(sys.argv[1], "w", encoding="utf-8") as fh:
    json.dump({
        "meta_version": 13, "id": "s-fp-new", "harness": "claude",
        "project": "/repo/demo", "workspaces": ["/repo/demo"],
        "first_epoch": now - 90, "last_epoch": now - 50, "source_mtime": now - 50,
        "prompts": 2, "tool_calls": 3, "errors": {}, "tools": {"Read": 3}, "skill_loads": [],
    }, fh)
PY
FP_SESS="$(get_fp)"

# (2) New facet via cache-write for s-fp-new
printf '{"session_id":"s-fp-new","harness":"claude","underlying_goal":"Demo new","goal_categories":{"testing":1},"outcome":"fully_achieved","satisfaction":"satisfied","friction_counts":{},"primary_success":"good_debugging","session_type":"single_task","brief_summary":"Done new"}\n' |
	bash "${DEBRIEF}" cache-write --cache-dir "${FP_CACHE}" - >/dev/null
FP_FACET="$(get_fp)"

# (3) New git commit advancing HEAD
printf '# demo-sk v2\n' >"${FP_REPO}/skills/demo-sk/SKILL.md"
git -C "${FP_REPO}" add -A
git -C "${FP_REPO}" commit -q -m "bump skill"
FP_GIT="$(get_fp)"

# (4) Updated GitHub review cache
python3 -B - "${FP_CACHE}/github/example__demo-repo.reviews.json" <<'PY'
import json, sys
with open(sys.argv[1], "w", encoding="utf-8") as fh:
    json.dump({"schema_version": 1, "repo": "example/demo-repo", "synced_at": "2026-12-02T11:00:00Z", "prs": []}, fh)
PY
FP_GH="$(get_fp)"

# (5) Appended hook log event
printf '{"ts":"2026-12-01T11:00:00Z","harness":"claude","session":"s-fp-2","type":"skill-load","detail":{"skill":"demo-sk"}}\n' >>"${FP_LOG}"
FP_HOOK="$(get_fp)"

if python3 -B - "${LIB}" "${FP_BASE}" "${FP_SESS}" "${FP_FACET}" "${FP_GIT}" "${FP_GH}" "${FP_HOOK}" <<'PY'; then
import sys
sys.path.insert(0, sys.argv[1])
from debrief_diff import compute_run_fingerprint

fps = sys.argv[2:]
assert len(set(fps)) == 6, f"expected 6 distinct fingerprints across 5 mutations, got: {fps}"

# Also verify compute_run_fingerprint changes on source_size, meta_version, and cache_config_hash
base_meta = {
    "claude__s1": {
        "source_mtime": 1700000000.0,
        "source_size": 1000,
        "meta_version": 13,
        "cache_config_hash": "cfg-aaa",
        "last_epoch": 1700000000.0,
        "prompts": 2,
        "tool_calls": 4,
    }
}
m_size = {"claude__s1": {**base_meta["claude__s1"], "source_size": 1024}}
m_ver = {"claude__s1": {**base_meta["claude__s1"], "meta_version": 14}}
m_cfg = {"claude__s1": {**base_meta["claude__s1"], "cache_config_hash": "cfg-bbb"}}
meta_fps = [compute_run_fingerprint(metas=m) for m in (base_meta, m_size, m_ver, m_cfg)]
assert len(set(meta_fps)) == 4, f"expected 4 distinct fingerprints for source_size/meta_version/cache_config_hash mutations, got: {meta_fps}"
PY
	ok "run_fingerprint changes on new session, new facet, new git commit, updated GitHub cache, updated hook log, source_size, meta_version, and cache_config_hash"
else
	no "run_fingerprint sensitivity"
fi

# ---------------------------------------------------------------------------
# 5. Multi-thousand-session (2,000 sessions) cold vs warm benchmark + parity
# ---------------------------------------------------------------------------
BENCH_DIR="${TMP}/bench"
mkdir -p "${BENCH_DIR}"

if python3 -B - "${LIB}" "${BENCH_DIR}" <<'PY'; then
import io, json, os, subprocess, sys, time
from types import SimpleNamespace
sys.path.insert(0, sys.argv[1])

import debrief_aggregate as AGG
import debrief_pipeline as PIP

base = sys.argv[2]
cl_root = os.path.join(base, "claude", "proj-bench")
ag_root = os.path.join(base, "agy", "brain")
mu_root = os.path.join(base, "muse", "sessions")
cache_dir = os.path.join(base, "cache")
out_dir = os.path.join(base, "out")
repo = os.path.join(base, "repo")
empty_log = os.path.join(base, "empty.jsonl")
os.makedirs(cl_root, exist_ok=True)
os.makedirs(ag_root, exist_ok=True)
os.makedirs(mu_root, exist_ok=True)
os.makedirs(cache_dir, exist_ok=True)
os.makedirs(out_dir, exist_ok=True)
open(empty_log, "w", encoding="utf-8").close()

# Create git repo with 20 skills + hooks + commit history (realistic changepoint workload)
os.makedirs(os.path.join(repo, "hooks"), exist_ok=True)
subprocess.check_call(["git", "init", "-q", repo])
git_env = os.environ.copy()
git_env.update({
    "GIT_AUTHOR_NAME": "b", "GIT_AUTHOR_EMAIL": "b@b",
    "GIT_COMMITTER_NAME": "b", "GIT_COMMITTER_EMAIL": "b@b",
    "GIT_AUTHOR_DATE": "2026-11-15T10:00:00Z", "GIT_COMMITTER_DATE": "2026-11-15T10:00:00Z",
})
for i in range(20):
    sd = os.path.join(repo, "skills", f"skill-{i:02d}")
    os.makedirs(sd, exist_ok=True)
    open(os.path.join(sd, "SKILL.md"), "w", encoding="utf-8").write(f"# skill-{i:02d} v1\n")
open(os.path.join(repo, "hooks", "check.sh"), "w", encoding="utf-8").write("#!/bin/bash\nexit 0\n")
subprocess.check_call(["git", "-C", repo, "add", "-A"], env=git_env, stdout=subprocess.DEVNULL)
subprocess.check_call(["git", "-C", repo, "commit", "-q", "-m", "init 20 skills"], env=git_env, stdout=subprocess.DEVNULL)

# Second commit modifying 5 skills
git_env["GIT_AUTHOR_DATE"] = "2026-11-28T10:00:00Z"
git_env["GIT_COMMITTER_DATE"] = "2026-11-28T10:00:00Z"
for i in range(5):
    open(os.path.join(repo, "skills", f"skill-{i:02d}", "SKILL.md"), "w", encoding="utf-8").write(f"# skill-{i:02d} v2\nupdated\n")
subprocess.check_call(["git", "-C", repo, "add", "-A"], env=git_env, stdout=subprocess.DEVNULL)
subprocess.check_call(["git", "-C", repo, "commit", "-q", "-m", "update 5 skills"], env=git_env, stdout=subprocess.DEVNULL)

now = time.time()
recent_ep = int(now - 3600)
recent_iso = "2026-12-01T10:00:00.000Z"
recent_iso_2 = "2026-12-01T10:01:00.000Z"

# Generate 2,000 synthetic sessions: 700 claude + 700 agy + 600 muse
# Plus decoy artifact dirs inside 50 agy & 50 muse sessions (1,000 decoy files)
# Also seed 5 cached facets & realistic redirect/error turns on the first 5 Claude sessions
# so warm facet reuse, What You Wanted, and Coaching Playbook are exercised end-to-end.
os.makedirs(os.path.join(cache_dir, "facets"), exist_ok=True)
for i in range(700):
    sid = f"cl-b-{i:04d}"
    p = os.path.join(cl_root, f"{sid}.jsonl")
    sk = f"skill-{i % 20:02d}"
    with open(p, "w", encoding="utf-8") as fh:
        fh.write(f'{{"type":"user","message":{{"role":"user","content":[{{"type":"text","text":"Task {i}"}}]}},"timestamp":"{recent_iso}","sessionId":"{sid}"}}\n')
        fh.write(f'{{"type":"assistant","message":{{"role":"assistant","model":"claude-sonnet-4-5","usage":{{"input_tokens":100,"output_tokens":30}},"content":[{{"type":"tool_use","id":"t1","name":"Skill","input":{{"skill":"{sk}"}}}},{{"type":"tool_use","id":"t2","name":"Read","input":{{"file_path":"a.py"}}}},{{"type":"tool_use","id":"t3","name":"Read","input":{{"file_path":"b.py"}}}}]}},"timestamp":"{recent_iso}","sessionId":"{sid}"}}\n')
        if i < 5:
            fh.write(f'{{"type":"user","message":{{"role":"user","content":[{{"type":"tool_result","tool_use_id":"t2","is_error":true,"content":"Command exited with code 1"}}]}},"timestamp":"{recent_iso}","sessionId":"{sid}"}}\n')
            fh.write(f'{{"type":"user","message":{{"role":"user","content":[{{"type":"text","text":"Wait, actually stop and instead fix the test failure {i}"}}]}},"timestamp":"{recent_iso_2}","sessionId":"{sid}"}}\n')
        else:
            fh.write(f'{{"type":"user","message":{{"role":"user","content":[{{"type":"text","text":"Done {i}"}}]}},"timestamp":"{recent_iso_2}","sessionId":"{sid}"}}\n')
    mt = now - 7200 + i
    os.utime(p, (mt, mt))
    if i < 5:
        with open(os.path.join(cache_dir, "facets", f"claude__{sid}.json"), "w", encoding="utf-8") as fh:
            json.dump({
                "session_id": sid, "harness": "claude", "source_mtime": mt,
                "underlying_goal": f"Verify benchmark task {i}", "goal_categories": {"testing": 1},
                "outcome": "partially_achieved", "satisfaction": "unsure",
                "friction_counts": {"tool_failure": 1}, "primary_success": "good_debugging",
                "session_type": "single_task", "brief_summary": f"Benchmark session {i}",
            }, fh)

for i in range(700):
    cid = f"ag-b-{i:04d}"
    ldir = os.path.join(ag_root, cid, ".system_generated", "logs")
    os.makedirs(ldir, exist_ok=True)
    p = os.path.join(ldir, "transcript.jsonl")
    with open(p, "w", encoding="utf-8") as fh:
        fh.write(f'{{"created_at":"{recent_iso}","type":"USER_INPUT","content":"Agy {i}"}}\n')
        fh.write(f'{{"created_at":"{recent_iso}","type":"PLANNER_RESPONSE","model":"gemini-flash","input_tokens":80,"output_tokens":20,"tool_calls":[{{"name":"read_file","args":{{"Path":"a.py"}}}}],"response":"ok"}}\n')
        fh.write(f'{{"created_at":"{recent_iso_2}","type":"USER_INPUT","content":"Next"}}\n')
    mt = now - 7200 + i
    os.utime(p, (mt, mt))
    if i < 50:
        decoy = os.path.join(ag_root, cid, "artifacts", "nested", "deep")
        os.makedirs(decoy, exist_ok=True)
        for j in range(10):
            open(os.path.join(decoy, f"f-{j}.bin"), "w").write("d")

for i in range(600):
    sid = f"mu-b-{i:04d}"
    sdir = os.path.join(mu_root, sid)
    os.makedirs(sdir, exist_ok=True)
    p = os.path.join(sdir, "session.jsonl")
    ts_us = recent_ep * 1000000
    with open(p, "w", encoding="utf-8") as fh:
        fh.write(f'{{"record_type":"event","payload_type":"runtime.user_intent.accepted","recorded_at":{ts_us},"stream":{{"id":"{sid}"}},"payload":{{"text":"Muse {i}"}}}}\n')
        fh.write(f'{{"record_type":"event","payload_type":"runtime.user_intent.accepted","recorded_at":{ts_us + 5000000},"stream":{{"id":"{sid}"}},"payload":{{"text":"Next"}}}}\n')
    mt = now - 7200 + i
    os.utime(p, (mt, mt))
    if i < 50:
        decoy = os.path.join(sdir, "scratch", "nested", "deep")
        os.makedirs(decoy, exist_ok=True)
        for j in range(10):
            open(os.path.join(decoy, f"f-{j}.bin"), "w").write("d")

def run_prep():
    args = SimpleNamespace(
        harness="claude,agy,muse", since="", days=None, all_time=True, project="",
        current=False, current_cwd="", session=[], sessions_file="", no_children=False,
        max_new=20, batch_size=10, cache_dir=cache_dir, out_dir=out_dir,
        transcript_root=[cl_root, ag_root, mu_root], claude_facets_dir="",
        no_claude_import=True, aliases="",
    )
    buf = io.StringIO()
    old = sys.stdout
    sys.stdout = buf
    t0 = time.perf_counter()
    try:
        PIP.cmd_prepare(args)
    finally:
        dt = time.perf_counter() - t0
        sys.stdout = old
    return json.loads(buf.getvalue()), dt

def run_agg():
    args = SimpleNamespace(
        harness="claude,agy,muse", since="", days=None, all_time=True, project="",
        current=False, current_cwd="", session=[], sessions_file="", no_children=False,
        cache_dir=cache_dir, log=[empty_log], repo=[repo], skills_dir=[],
        papercuts="", pr_reviews=[], no_github_cache=True,
        evals=[], eval_history=[], trigger_evals=[], routing_evals=[],
        compare_prev=False, compare="", reports_dir=os.path.join(base, "reports"),
        ignore_changepoints=False, since_last_edit=False, out="",
    )
    buf = io.StringIO()
    old = sys.stdout
    sys.stdout = buf
    t0 = time.perf_counter()
    try:
        AGG.cmd_aggregate(args)
    finally:
        dt = time.perf_counter() - t0
        sys.stdout = old
    return json.loads(buf.getvalue()), dt

prep_cold, t_prep_cold = run_prep()
agg_cold, t_agg_cold = run_agg()

prep_warm, t_prep_warm = run_prep()
agg_warm, t_agg_warm = run_agg()

assert prep_cold["sessions_discovered"] == 2000, prep_cold
assert prep_warm["sessions_discovered"] == 2000, prep_warm
assert agg_cold["meta"]["total_sessions"] == 2000, agg_cold["meta"]
assert agg_warm["meta"]["total_sessions"] == 2000, agg_warm["meta"]

# Exact parity between cold and warm aggregate outputs!
assert agg_warm == agg_cold, "cold vs warm aggregate output diverged!"

with open(os.path.join(base, "agg-cold.json"), "w", encoding="utf-8") as fh:
    json.dump(agg_cold, fh)
with open(os.path.join(base, "agg-warm.json"), "w", encoding="utf-8") as fh:
    json.dump(agg_warm, fh)

t_cold_tot = t_prep_cold + t_agg_cold
t_warm_tot = t_prep_warm + t_agg_warm
speedup_prep = t_prep_cold / max(t_prep_warm, 1e-6)
speedup_agg = t_agg_cold / max(t_agg_warm, 1e-6)
speedup_tot = t_cold_tot / max(t_warm_tot, 1e-6)

print(
    f"BENCHMARK (2,000 sessions + 20-skill git repo): "
    f"prepare cold={t_prep_cold*1000:.1f}ms warm={t_prep_warm*1000:.1f}ms ({speedup_prep:.2f}x) | "
    f"aggregate cold={t_agg_cold*1000:.1f}ms warm={t_agg_warm*1000:.1f}ms ({speedup_agg:.2f}x) | "
    f"total cold={t_cold_tot*1000:.1f}ms warm={t_warm_tot*1000:.1f}ms ({speedup_tot:.2f}x)"
)
assert t_prep_warm < t_prep_cold, f"expected warm prepare faster than cold: {t_prep_warm:.3f}s vs {t_prep_cold:.3f}s"
assert t_agg_warm < t_agg_cold, f"expected warm aggregate faster than cold: {t_agg_warm:.3f}s vs {t_agg_cold:.3f}s"
assert speedup_tot >= 2.0, f"expected >=2x total warm speedup on 2,000 sessions, got {speedup_tot:.2f}x"
PY
	ok "2,000-session cold vs warm benchmark proves dramatic warm speedup with exact output parity"
else
	no "2,000-session benchmark"
fi

# E2E cold vs warm rendered HTML parity + debrief audit (0 findings on both)
BENCH_HTML_COLD="${BENCH_DIR}/report-cold.html"
BENCH_HTML_WARM="${BENCH_DIR}/report-warm.html"
bash "${DEBRIEF}" render --aggregate "${BENCH_DIR}/agg-cold.json" --out "${BENCH_HTML_COLD}" --no-snapshot --json >/dev/null
bash "${DEBRIEF}" render --aggregate "${BENCH_DIR}/agg-warm.json" --out "${BENCH_HTML_WARM}" --no-snapshot --json >/dev/null

if bash "${DEBRIEF}" audit --aggregate "${BENCH_DIR}/agg-cold.json" --html "${BENCH_HTML_COLD}" >/dev/null &&
	bash "${DEBRIEF}" audit --aggregate "${BENCH_DIR}/agg-warm.json" --html "${BENCH_HTML_WARM}" >/dev/null &&
	python3 -B - "${BENCH_HTML_COLD}" "${BENCH_HTML_WARM}" <<'PY'; then
import sys
html_cold = open(sys.argv[1], encoding="utf-8").read()
html_warm = open(sys.argv[2], encoding="utf-8").read()
assert len(html_cold) > 5000, f"unexpectedly small rendered HTML ({len(html_cold)} bytes)"
assert html_cold == html_warm, "cold vs warm rendered HTML diverged!"
PY
	ok "E2E cold vs warm rendered HTML is byte-identical and passes debrief audit with 0 findings on both"
else
	no "E2E cold vs warm rendered HTML parity and debrief audit"
fi

echo "PASS test-debrief-warm-perf: ${PASS} passed, ${FAIL} failed"
[ "${FAIL}" -eq 0 ]
