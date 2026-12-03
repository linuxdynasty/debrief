#!/usr/bin/env bash
# scripts/tests/test-debrief-history.sh — Unit + E2E line-by-line accuracy validation for
# Debrief v3 Delta Strip, History & Progress two-tab offline dashboard, and extended auditor.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
DEBRIEF="${ROOT}/scripts/debrief.sh"
LIB="${ROOT}/scripts/lib"

TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT

export HOME="${TMP}/home"
export DEBRIEF_DATA_DIR="${TMP}/data"
export XDG_DATA_HOME="${TMP}/xdg-data"
export XDG_CONFIG_HOME="${TMP}/xdg-config"
mkdir -p "${HOME}" "${DEBRIEF_DATA_DIR}" "${XDG_DATA_HOME}" "${XDG_CONFIG_HOME}"

PASS=0
FAIL=0
ok() {
	PASS=$((PASS + 1))
	echo "ok - $1"
}
no() {
	FAIL=$((FAIL + 1))
	echo "FAIL - $1" >&2
}

# ---------------------------------------------------------------------------
# 1. Unit tests on debrief_history.py
# ---------------------------------------------------------------------------
if python3 -B - "${LIB}" "${TMP}/unit" <<'PY'
import json
import os
import sys

lib_dir, work = sys.argv[1], sys.argv[2]
sys.path.insert(0, lib_dir)

from debrief_diff import build_snapshot
from debrief_history import (
    build_delta_strip,
    build_history_model,
    classify_fix_pill,
    deduplicate_snapshots,
    load_scope_snapshots,
)
from debrief_reviews import review_escape_stats

os.makedirs(os.path.join(work, "reports", "snapshots"), exist_ok=True)
sdir = os.path.join(work, "reports", "snapshots")


def _write_snap(fname, payload):
    with open(os.path.join(sdir, fname), "w", encoding="utf-8") as fh:
        json.dump(payload, fh, indent=2, sort_keys=True)


# 1a. Chronological loading + strict scope_key isolation (scope_B must NEVER bleed into scope_A)
_write_snap("snap-z-early.json", {
    "snapshot_id": "snap-1",
    "recorded_at": "2026-11-01T10:00:00+00:00",
    "run_fingerprint": "fp-1",
    "scope": {"scope_key": "scope_A"},
    "kpis": {"top_level_sessions": 10, "total_sessions": 10, "total_errors": 20, "redirect_goal": 10},
})
_write_snap("snap-a-late.json", {
    "snapshot_id": "snap-2",
    "recorded_at": "2026-11-08T10:00:00+00:00",
    "run_fingerprint": "fp-2",
    "scope": {"scope_key": "scope_A"},
    "kpis": {"top_level_sessions": 10, "total_sessions": 10, "total_errors": 10, "redirect_goal": 5},
})
_write_snap("snap-other-scope.json", {
    "snapshot_id": "snap-other",
    "recorded_at": "2026-11-04T10:00:00+00:00",
    "run_fingerprint": "fp-other",
    "scope": {"scope_key": "scope_B"},
    "kpis": {"top_level_sessions": 99, "total_sessions": 99, "total_errors": 999, "redirect_goal": 99},
})
loaded_a = load_scope_snapshots(reports_dir=os.path.join(work, "reports"), scope_key="scope_A")
assert [s["snapshot_id"] for s in loaded_a] == ["snap-1", "snap-2"], loaded_a

# 1b. Consecutive duplicate deduplication: run_fingerprint + legacy identical runs
dup_chain = [
    {"snapshot_id": "s1", "recorded_at": "2026-11-01T10:00:00Z", "run_fingerprint": "fp-1", "scope": {"scope_key": "k"}, "kpis": {"top_level_sessions": 5, "total_errors": 10}},
    {"snapshot_id": "s1-fp-dup", "recorded_at": "2026-11-01T11:00:00Z", "run_fingerprint": "fp-1", "scope": {"scope_key": "k"}, "kpis": {"top_level_sessions": 5, "total_errors": 10}},
    {"snapshot_id": "s2-leg", "recorded_at": "2026-11-08T10:00:00Z", "run_fingerprint": None, "scope": {"scope_key": "k"}, "repo_heads": {"acme/api": "aaa"}, "kpis": {"top_level_sessions": 8, "total_sessions": 8, "total_errors": 8, "redirect_goal": 4}},
    {"snapshot_id": "s2-leg-dup", "recorded_at": "2026-11-08T12:00:00Z", "run_fingerprint": None, "scope": {"scope_key": "k"}, "repo_heads": {"acme/api": "aaa"}, "kpis": {"top_level_sessions": 8, "total_sessions": 8, "total_errors": 8, "redirect_goal": 4}},
    {"snapshot_id": "s3", "recorded_at": "2026-11-15T10:00:00Z", "run_fingerprint": "fp-3", "scope": {"scope_key": "k"}, "kpis": {"top_level_sessions": 10, "total_errors": 5}},
]
deduped, collapsed = deduplicate_snapshots(dup_chain)
assert [s["snapshot_id"] for s in deduped] == ["s1", "s2-leg", "s3"], deduped
assert collapsed == 2, f"expected 2 collapsed noop runs, got {collapsed}"

# 1c. Zero-session & zero-PR edge cases: NEVER divide by zero or fake 100% clean PRs
zero_snaps = [
    {
        "snapshot_id": "z1",
        "recorded_at": "2026-11-01T10:00:00Z",
        "run_fingerprint": "z-1",
        "scope": {"scope_key": "z"},
        "kpis": {"top_level_sessions": 0, "total_sessions": 0, "total_errors": 0, "redirect_goal": 0, "review_prs_reviewed": 0},
    },
    {
        "snapshot_id": "z2",
        "recorded_at": "2026-11-08T10:00:00Z",
        "run_fingerprint": "z-2",
        "scope": {"scope_key": "z"},
        "kpis": {"top_level_sessions": 0, "total_sessions": 0, "total_errors": 0, "redirect_goal": 0, "review_prs_reviewed": 0},
    },
]
z_hist = build_history_model({"meta": {"scope": {"scope_key": "z"}}}, snapshots=zero_snaps)
assert z_hist["has_history"] is True
assert z_hist["trajectory"]["errors_per_chat"] == {"start": None, "now": None, "delta": None, "improved": None}
assert z_hist["trajectory"]["redirects_per_chat"] == {"start": None, "now": None, "delta": None, "improved": None}
assert z_hist["trajectory"]["clean_prs_pct"] == {"start": None, "now": None, "delta": None, "improved": None}
assert z_hist["trajectory"]["skills_self_loaded_pct"] == {"start": None, "now": None, "delta": None, "improved": None}
assert z_hist["weekly_pr_bugs"] == []

# 1d. Serious P0/P1 filtering strictly excludes CI-timing/sandbox false alarms, P2, advisory, and ungraded
rev_file = os.path.join(work, "reviews.json")
with open(rev_file, "w", encoding="utf-8") as fh:
    json.dump({
        "schema_version": 1,
        "repo": "acme/api",
        "prs": [
            {
                "number": 1, "state": "MERGED", "created_at": "2026-11-10T10:00:00Z",
                "reviews": [{"author": "bot", "state": "COMMENTED", "reviewer_source": "reviewd"}],
                "threads": [
                    {"severity": "P0", "category": "security-bypass", "is_timing_noise": False, "reply_count": 1, "is_resolved": True},
                    {"severity": "P1", "category": "false-green-proof", "is_timing_noise": False, "reply_count": 1, "is_resolved": True},
                    {"severity": "P1", "category": "runtime-proof-gap", "is_timing_noise": True, "reply_count": 0, "is_resolved": False},
                ],
            },
            {
                "number": 2, "state": "MERGED", "created_at": "2026-11-10T11:00:00Z",
                "reviews": [{"author": "bot", "state": "COMMENTED", "reviewer_source": "reviewd"}],
                "threads": [
                    {"severity": "P1", "category": "missing-coverage", "is_timing_noise": False, "reply_count": 1, "is_resolved": True},
                    {"severity": "P1", "category": "runtime-proof-gap", "is_timing_noise": True, "reply_count": 0, "is_resolved": False},
                ],
            },
            {
                "number": 3, "state": "MERGED", "created_at": "2026-11-10T12:00:00Z",
                "reviews": [{"author": "bot", "state": "COMMENTED", "reviewer_source": "reviewd"}],
                "threads": [
                    {"severity": "P2", "category": "general", "is_timing_noise": False, "reply_count": 0, "is_resolved": False},
                    {"severity": "P2", "category": "general", "is_advisory": True, "reply_count": 0, "is_resolved": False},
                ],
            },
            {
                "number": 4, "state": "MERGED", "created_at": "2026-11-10T13:00:00Z",
                "reviews": [{"author": "human", "state": "COMMENTED", "reviewer_source": "human"}],
                "threads": [
                    {"severity": "ungraded", "category": "general", "is_timing_noise": False, "reply_count": 0, "is_resolved": False},
                ],
            },
        ],
    }, fh)
rev_stats = review_escape_stats([rev_file])
assert rev_stats["prs_reviewed"] == 4, rev_stats
assert rev_stats["prs_with_serious_escapes"] == 2, rev_stats
assert rev_stats["clean_prs_pct"] == 50.0, rev_stats
assert rev_stats["real_p0"] == 1 and rev_stats["real_p1"] == 2 and rev_stats["timing_noise_p1"] == 2, rev_stats
snap_rev = build_snapshot({"meta": {"top_level_sessions": 4}, "by_harness": {"claude": {"sessions": 4, "errors": 2}}, "review_escapes": rev_stats})
assert snap_rev["kpis"]["serious_pr_bugs"] == 3, snap_rev["kpis"]
assert snap_rev["kpis"]["clean_prs_pct"] == 50.0, snap_rev["kpis"]
assert snap_rev["serious_pr_bugs_by_repo"] == {"acme/api": 3}, snap_rev["serious_pr_bugs_by_repo"]

# 1e. Strict status pill mapping (regressed/ineffective NEVER get 'Helped')
assert classify_fix_pill("implemented_verified")[0] == "Helped"
assert classify_fix_pill("improved")[0] == "Helped"
assert classify_fix_pill("implemented_pending_data")[0] == "Still watching"
assert classify_fix_pill("awaiting_data")[0] == "Still watching"
assert classify_fix_pill("insufficient_baseline")[0] == "Still watching"
assert classify_fix_pill("unchanged")[0] == "Still watching"
assert classify_fix_pill("implemented_ineffective")[0] == "Needs attention"
assert classify_fix_pill("regressed")[0] == "Needs attention"

# 1f. Delta strip returns None when no prior diff/snapshot
assert build_delta_strip({"meta": {"top_level_sessions": 5}}) is None
PY
then
	ok "debrief_history.py unit tests (scope isolation, dedup, zero-session/zero-PR honesty, P0/P1 noise exclusion, strict pills)"
else
	no "debrief_history.py unit tests"
fi

# ---------------------------------------------------------------------------
# 2. Single-run / fresh-install E2E + 3. Unchanged rerun E2E
# ---------------------------------------------------------------------------
SINGLE_DIR="${TMP}/single"
mkdir -p "${SINGLE_DIR}/cache/meta" "${SINGLE_DIR}/cache/facets" "${SINGLE_DIR}/reports" "${SINGLE_DIR}/skills/demo-sk"
printf -- '---\nname: demo-sk\ndescription: v1\n---\n# Demo v1\n' > "${SINGLE_DIR}/skills/demo-sk/SKILL.md"
: > "${SINGLE_DIR}/hooks.jsonl"

NOW_EP="$(python3 -B -c 'import time; print(int(time.time()))')"
python3 -B - "${SINGLE_DIR}/cache" "${NOW_EP}" <<'PY'
import json, os, sys
cdir, now = sys.argv[1], int(sys.argv[2])
for i in range(5):
    sid = f"single-{i}"
    with open(os.path.join(cdir, "meta", f"claude__{sid}.json"), "w", encoding="utf-8") as fh:
        json.dump({
            "meta_version": 13, "id": sid, "harness": "claude",
            "project": "/tmp/single-app", "workspaces": ["/tmp/single-app"],
            "first_ts": "2026-11-24T10:00:00Z", "last_ts": "2026-11-24T10:15:00Z",
            "first_epoch": now - 600 - i * 10, "last_epoch": now - 300 - i * 10,
            "source_mtime": now - 300 - i * 10,
            "prompts": 3, "tool_calls": 10, "errors": {"Bash": 1},
            "error_categories": {"Command Failed": 1},
            "interjection_reasons": {"redirect_goal": 1},
            "tokens_in": 10000, "tokens_out": 1000, "tokens_in_total": 10000,
            "tokens_cache_read": 7000, "tokens_cache_write": 500,
            "skill_loads": ["demo-sk"],
        }, fh)
    with open(os.path.join(cdir, "facets", f"claude__{sid}.json"), "w", encoding="utf-8") as fh:
        json.dump({
            "session_id": sid, "harness": "claude", "source_mtime": now - 300 - i * 10,
            "underlying_goal": "Single run test", "goal_categories": {"bug_fix": 1},
            "outcome": "fully_achieved", "satisfaction": "satisfied",
            "friction_counts": {}, "friction_detail": "",
            "primary_success": "good_debugging", "session_type": "single_task", "brief_summary": "Done.",
        }, fh)
PY

if (
	bash "${DEBRIEF}" aggregate --days 30 --cache-dir "${SINGLE_DIR}/cache" --log "${SINGLE_DIR}/hooks.jsonl" \
		--skills-dir "${SINGLE_DIR}/skills" --reports-dir "${SINGLE_DIR}/reports" --no-auto-repos --no-github-cache \
		--compare-prev --out "${SINGLE_DIR}/agg1.json" >/dev/null
	bash "${DEBRIEF}" render --aggregate "${SINGLE_DIR}/agg1.json" --reports-dir "${SINGLE_DIR}/reports" \
		--skills-dir "${SINGLE_DIR}/skills" --out "${SINGLE_DIR}/report1.html" >/dev/null
	bash "${DEBRIEF}" audit --aggregate "${SINGLE_DIR}/agg1.json" --html "${SINGLE_DIR}/report1.html" >/dev/null

	# Run 2 immediately on identical state -> unchanged_since_prev=True, no duplicate snap, calm Delta Strip
	bash "${DEBRIEF}" aggregate --days 30 --cache-dir "${SINGLE_DIR}/cache" --log "${SINGLE_DIR}/hooks.jsonl" \
		--skills-dir "${SINGLE_DIR}/skills" --reports-dir "${SINGLE_DIR}/reports" --no-auto-repos --no-github-cache \
		--compare-prev --out "${SINGLE_DIR}/agg2.json" >/dev/null
	R2_JSON="$(bash "${DEBRIEF}" render --aggregate "${SINGLE_DIR}/agg2.json" --reports-dir "${SINGLE_DIR}/reports" \
		--skills-dir "${SINGLE_DIR}/skills" --out "${SINGLE_DIR}/report2.html" --json)"
	bash "${DEBRIEF}" audit --aggregate "${SINGLE_DIR}/agg2.json" --html "${SINGLE_DIR}/report2.html" >/dev/null

	python3 -B - "${SINGLE_DIR}/report1.html" "${SINGLE_DIR}/agg2.json" "${SINGLE_DIR}/report2.html" "${SINGLE_DIR}/reports/snapshots" "${R2_JSON}" <<'PY'
import glob, json, os, sys

h1 = open(sys.argv[1], encoding="utf-8").read()
agg2 = json.load(open(sys.argv[2], encoding="utf-8"))
h2 = open(sys.argv[3], encoding="utf-8").read()
sdir = sys.argv[4]
r2 = json.loads(sys.argv[5])

# Fresh install: NO mode switcher, NO History tab, NO Delta Strip, all 7 operational groups intact
assert 'class="mode-switcher"' not in h1, "fresh install should omit mode switcher"
assert 'id="tab-history"' not in h1 and 'id="panel-history"' not in h1, "fresh install should omit History tab"
assert 'id="section-delta-strip"' not in h1, "fresh install should omit Delta Strip"
for gid in ("g-summary", "g-health", "g-work", "g-flow", "g-skills", "g-coach", "g-next"):
    assert f'id="{gid}"' in h1, f"missing group {gid} on fresh install"

# Unchanged rerun: unchanged_since_prev=True, calm Delta Strip, NO duplicate snap, NO History tab (<2 distinct)
assert agg2["meta"]["unchanged_since_prev"] is True, agg2["meta"]
assert agg2["diff_from_prev"]["unchanged_since_prev"] is True, agg2["diff_from_prev"]
assert r2.get("snapshot_reused") is True, r2
snaps = sorted(glob.glob(os.path.join(sdir, "snap-*.json")))
assert len(snaps) == 1, f"unchanged rerun must not write duplicate snapshot: {snaps}"
assert 'id="section-delta-strip"' in h2 and 'data-unchanged="true"' in h2, "unchanged rerun missing calm Delta Strip"
assert "Nothing Changed Since Your Last Run" in h2
assert 'id="tab-history"' not in h2 and 'id="panel-history"' not in h2, "<2 distinct checkpoints must omit History tab"
PY
)
then
	ok "single-run fresh-install fallback & unchanged rerun E2E pass (zero fake deltas, no dup snapshot, 0 audit findings)"
else
	no "single-run fresh-install / unchanged rerun E2E"
fi

# ---------------------------------------------------------------------------
# 4. Full 3-Checkpoint + Legacy Dup + 2-Repo E2E Line-by-Line Dashboard Validation
# ---------------------------------------------------------------------------
MULTI_DIR="${TMP}/multi"
SKILLS_M="${MULTI_DIR}/skills"
REPORTS_M="${MULTI_DIR}/reports"
mkdir -p "${SKILLS_M}/fix-a" "${SKILLS_M}/fix-b" "${REPORTS_M}"
printf -- '---\nname: fix-a\ndescription: v1\n---\n# Fix A v1\n' > "${SKILLS_M}/fix-a/SKILL.md"
printf -- '---\nname: fix-b\ndescription: v1\n---\n# Fix B v1\n' > "${SKILLS_M}/fix-b/SKILL.md"

# Helper to seed a checkpoint workspace (cache + hook log + PR reviews for acme/api & acme/web)
python3 -B - "${MULTI_DIR}" "${NOW_EP}" <<'PY'
import datetime, json, os, sys

base, now = sys.argv[1], int(sys.argv[2])

def iso_from_epoch(ep):
    return datetime.datetime.fromtimestamp(ep, tz=datetime.timezone.utc).isoformat(timespec="seconds").replace("+00:00", "Z")

def write_checkpoint_inputs(name, sessions_spec, hook_loads, api_prs, web_prs, base_ts_str):
    cdir = os.path.join(base, name, "cache")
    os.makedirs(os.path.join(cdir, "meta"), exist_ok=True)
    os.makedirs(os.path.join(cdir, "facets"), exist_ok=True)
    os.makedirs(os.path.join(cdir, "github"), exist_ok=True)
    idx_counter = 0
    for count, skill, errs, redirs, outcome in sessions_spec:
        for _ in range(count):
            idx_counter += 1
            sid = f"{name}-s-{idx_counter:03d}"
            ep = now - 3600 + idx_counter * 10
            m = {
                "meta_version": 13,
                "id": sid,
                "harness": "claude",
                "project": "/tmp/acme-workspace",
                "workspaces": ["/tmp/acme-workspace"],
                "first_ts": base_ts_str,
                "last_ts": base_ts_str,
                "first_epoch": ep - 120,
                "last_epoch": ep,
                "source_mtime": ep,
                "prompts": 3,
                "tool_calls": 12,
                "errors": {"Bash": errs} if errs else {},
                "error_categories": {"Command Failed": errs} if errs else {},
                "interjection_reasons": {"redirect_goal": redirs} if redirs else {},
                "tokens_in": 10000,
                "tokens_out": 1000,
                "tokens_in_total": 10000,
                "tokens_cache_read": 7500,
                "tokens_cache_write": 500,
                "skill_loads": [skill] if skill else [],
            }
            with open(os.path.join(cdir, "meta", f"claude__{sid}.json"), "w", encoding="utf-8") as fh:
                json.dump(m, fh)
            f = {
                "session_id": sid,
                "harness": "claude",
                "source_mtime": ep,
                "underlying_goal": "Ship feature",
                "goal_categories": {"bug_fix": 1},
                "outcome": outcome,
                "satisfaction": "satisfied" if outcome == "fully_achieved" else "unsure",
                "friction_counts": {"tool_failure": 1} if errs else {},
                "friction_detail": "error" if errs else "",
                "primary_success": "good_debugging",
                "session_type": "single_task",
                "brief_summary": "Checkpoint session.",
            }
            with open(os.path.join(cdir, "facets", f"claude__{sid}.json"), "w", encoding="utf-8") as fh:
                json.dump(f, fh)

    log_path = os.path.join(base, name, "hooks.jsonl")
    with open(log_path, "w", encoding="utf-8") as fh:
        for h_idx, (sk, forced) in enumerate(hook_loads):
            hsess = f"{name}-h-{h_idx + 1:03d}"
            if forced:
                nb_ev = {
                    "ts": iso_from_epoch(now - 620 + h_idx * 2),
                    "harness": "claude",
                    "session": hsess,
                    "type": "nudge-block",
                    "detail": {"skills": [sk]},
                }
                fh.write(json.dumps(nb_ev) + "\n")
            ev = {
                "ts": iso_from_epoch(now - 619 + h_idx * 2),
                "harness": "claude",
                "session": hsess,
                "type": "skill-load",
                "detail": {"skill": sk},
            }
            fh.write(json.dumps(ev) + "\n")

    with open(os.path.join(cdir, "github", "acme__api.reviews.json"), "w", encoding="utf-8") as fh:
        json.dump({"schema_version": 1, "repo": "acme/api", "prs": api_prs}, fh)
    with open(os.path.join(cdir, "github", "acme__web.reviews.json"), "w", encoding="utf-8") as fh:
        json.dump({"schema_version": 1, "repo": "acme/web", "prs": web_prs}, fh)

cp1_pr_iso = iso_from_epoch(now - 14 * 86400)
cp2_pr_iso = iso_from_epoch(now - 7 * 86400)
cp3_pr_iso = iso_from_epoch(now - 1800)

# Checkpoint 1 (Start):
#   10 chats: 5 fix-a (3 err, 2 redir) + 5 fix-b (3 err, 1 redir)
#   -> errors_per_chat = 30/10 = 3.0, redirects_per_chat = 15/10 = 1.5
#   -> hook_loads: 4 forced / 10 total => skills_self_loaded_pct = 60.0%
#   -> PRs (4 reviewed): acme/api has 1 P0 + 2 P1 + 2 CI-timing false alarms; acme/web has 1 P1 + 1 clean P2-only PR
#      Serious P0/P1 = 4 (acme/api: 3, acme/web: 1); 2 CI-timing excluded; clean PRs = 1/4 = 25.0%
write_checkpoint_inputs(
    "cp1",
    sessions_spec=[
        (5, "fix-a", 3, 2, "partially_achieved"),
        (5, "fix-b", 3, 1, "partially_achieved"),
    ],
    hook_loads=(
        [("fix-a", True)] * 1 + [("fix-a", False)] * 4
        + [("fix-b", True)] * 1 + [("fix-b", False)] * 4
        + [("nav-sk", True)] * 6 + [("nav-sk", False)] * 4
    ),
    api_prs=[
        {
            "number": 1, "state": "MERGED", "created_at": cp1_pr_iso,
            "reviews": [{"author": "bot", "state": "COMMENTED", "reviewer_source": "reviewd"}],
            "threads": [
                {"severity": "P0", "category": "security-bypass", "is_timing_noise": False, "reply_count": 1, "is_resolved": True},
                {"severity": "P1", "category": "false-green-proof", "is_timing_noise": False, "reply_count": 1, "is_resolved": True},
                {"severity": "P1", "category": "runtime-proof-gap", "is_timing_noise": True, "reply_count": 0, "is_resolved": False},
            ],
        },
        {
            "number": 2, "state": "MERGED", "created_at": cp1_pr_iso,
            "reviews": [{"author": "bot", "state": "COMMENTED", "reviewer_source": "reviewd"}],
            "threads": [
                {"severity": "P1", "category": "missing-coverage", "is_timing_noise": False, "reply_count": 1, "is_resolved": True},
                {"severity": "P1", "category": "runtime-proof-gap", "is_timing_noise": True, "reply_count": 0, "is_resolved": False},
            ],
        },
    ],
    web_prs=[
        {
            "number": 10, "state": "MERGED", "created_at": cp1_pr_iso,
            "reviews": [{"author": "bot", "state": "COMMENTED", "reviewer_source": "reviewd"}],
            "threads": [
                {"severity": "P1", "category": "contract-mismatch", "is_timing_noise": False, "reply_count": 1, "is_resolved": True},
            ],
        },
        {
            "number": 11, "state": "MERGED", "created_at": cp1_pr_iso,
            "reviews": [{"author": "bot", "state": "COMMENTED", "reviewer_source": "reviewd"}],
            "threads": [
                {"severity": "P2", "category": "general", "is_timing_noise": False, "reply_count": 1, "is_resolved": True},
            ],
        },
    ],
    base_ts_str="2026-11-10T10:00:00Z",
)

# Checkpoint 2 (Middle):
#   12 chats: 3 fix-a (1 err, 1 redir -> <5 samples so implemented_pending_data -> Still watching!)
#           + 5 fix-b (3 err, 1 redir -> still open rec!)
#           + 4 clean (0 err, 1 redir)
#   -> errors_per_chat = 18/12 = 1.5, redirects_per_chat = 12/12 = 1.0
#   -> hook_loads: 2 forced / 10 total => skills_self_loaded_pct = 80.0%
#   -> PRs (4 reviewed): acme/api has 2 real P1 on PR #3 + clean PR #4; acme/web has 2 clean PRs
#      Serious P0/P1 = 2 (acme/api: 2, acme/web: 0); clean PRs = 3/4 = 75.0%
write_checkpoint_inputs(
    "cp2",
    sessions_spec=[
        (3, "fix-a", 1, 1, "mostly_achieved"),
        (5, "fix-b", 3, 1, "partially_achieved"),
        (4, None, 0, 1, "fully_achieved"),
    ],
    hook_loads=(
        [("fix-a", True)] * 1 + [("fix-a", False)] * 4
        + [("fix-b", True)] * 1 + [("fix-b", False)] * 4
        + [("nav-sk", True)] * 2 + [("nav-sk", False)] * 8
    ),
    api_prs=[
        {
            "number": 3, "state": "MERGED", "created_at": cp2_pr_iso,
            "reviews": [{"author": "bot", "state": "COMMENTED", "reviewer_source": "reviewd"}],
            "threads": [
                {"severity": "P1", "category": "missing-coverage", "is_timing_noise": False, "reply_count": 1, "is_resolved": True},
                {"severity": "P1", "category": "correctness-boundary", "is_timing_noise": False, "reply_count": 1, "is_resolved": True},
            ],
        },
        {
            "number": 4, "state": "MERGED", "created_at": cp2_pr_iso,
            "reviews": [{"author": "bot", "state": "APPROVED", "reviewer_source": "human"}],
            "threads": [],
        },
    ],
    web_prs=[
        {
            "number": 12, "state": "MERGED", "created_at": cp2_pr_iso,
            "reviews": [{"author": "bot", "state": "APPROVED", "reviewer_source": "human"}],
            "threads": [],
        },
        {
            "number": 13, "state": "MERGED", "created_at": cp2_pr_iso,
            "reviews": [{"author": "bot", "state": "APPROVED", "reviewer_source": "human"}],
            "threads": [],
        },
    ],
    base_ts_str="2026-11-17T10:00:00Z",
)

# Checkpoint 3 (Now):
#   20 chats: 5 fix-a (0 err, 0 redir -> implemented_verified -> Helped! 3 -> 0 errors/chat)
#           + 5 fix-b (4 err, 1 redir -> edited & worse -> implemented_ineffective -> Needs attention!)
#           + 10 clean (0 err, 0 redir)
#   -> errors_per_chat = 20/20 = 1.0, redirects_per_chat = 5/20 = 0.25
#   -> Delta vs CP2: new_chats = +8 (20 - 12), errors_per_chat = 1.5 -> 1.0 (-0.5), verified_fixes = 1
#   -> hook_loads: 1 forced / 10 total => skills_self_loaded_pct = 90.0%
#   -> PRs (4 reviewed): acme/api has 1 real P1 on PR #5 + clean PR #6; acme/web has 2 clean PRs
#      Serious P0/P1 = 1 (acme/api: 1, acme/web: 0); Delta PR catches vs CP2 = -1 (2 -> 1); clean PRs = 3/4 = 75.0%
write_checkpoint_inputs(
    "cp3",
    sessions_spec=[
        (5, "fix-a", 0, 0, "fully_achieved"),
        (5, "fix-b", 4, 1, "partially_achieved"),
        (10, None, 0, 0, "fully_achieved"),
    ],
    hook_loads=(
        [("fix-a", False)] * 5
        + [("fix-b", True)] * 1 + [("fix-b", False)] * 4
        + [("nav-sk", True)] * 1 + [("nav-sk", False)] * 9
    ),
    api_prs=[
        {
            "number": 5, "state": "MERGED", "created_at": cp3_pr_iso,
            "reviews": [{"author": "bot", "state": "COMMENTED", "reviewer_source": "reviewd"}],
            "threads": [
                {"severity": "P1", "category": "correctness-boundary", "is_timing_noise": False, "reply_count": 1, "is_resolved": True},
            ],
        },
        {
            "number": 6, "state": "MERGED", "created_at": cp3_pr_iso,
            "reviews": [{"author": "bot", "state": "APPROVED", "reviewer_source": "human"}],
            "threads": [],
        },
    ],
    web_prs=[
        {
            "number": 14, "state": "MERGED", "created_at": cp3_pr_iso,
            "reviews": [{"author": "bot", "state": "APPROVED", "reviewer_source": "human"}],
            "threads": [],
        },
        {
            "number": 15, "state": "MERGED", "created_at": cp3_pr_iso,
            "reviews": [{"author": "bot", "state": "APPROVED", "reviewer_source": "human"}],
            "threads": [],
        },
    ],
    base_ts_str="2026-11-24T10:00:00Z",
)
PY

# Run Checkpoint 1
bash "${DEBRIEF}" aggregate --days 30 --cache-dir "${MULTI_DIR}/cp1/cache" --log "${MULTI_DIR}/cp1/hooks.jsonl" \
	--skills-dir "${SKILLS_M}" --reports-dir "${REPORTS_M}" --no-auto-repos --no-github-cache \
	--pr-reviews "${MULTI_DIR}/cp1/cache/github/acme__api.reviews.json" \
	--pr-reviews "${MULTI_DIR}/cp1/cache/github/acme__web.reviews.json" \
	--compare-prev --out "${MULTI_DIR}/agg1.json" >/dev/null
R1_M="$(bash "${DEBRIEF}" render --aggregate "${MULTI_DIR}/agg1.json" --reports-dir "${REPORTS_M}" \
	--skills-dir "${SKILLS_M}" --out "${MULTI_DIR}/report1.html" --json)"

# Backdate Checkpoint 1 to 2026-11-10T10:00:00+00:00 AND inject 1 legacy duplicate (run_fingerprint=None)
python3 -B - "${R1_M}" "${REPORTS_M}/snapshots" <<'PY'
import glob, json, os, sys
r1 = json.loads(sys.argv[1])
sdir = sys.argv[2]
snap1_path = r1["snapshot"]
for p in glob.glob(os.path.join(sdir, "*.json")):
    d = json.load(open(p, encoding="utf-8"))
    d["recorded_at"] = "2026-11-10T10:00:00+00:00"
    json.dump(d, open(p, "w", encoding="utf-8"), indent=2, sort_keys=True)
# Write legacy duplicate of CP1 right after CP1 (must collapse -> collapsed_noop_runs == 1)
leg = json.load(open(snap1_path, encoding="utf-8"))
leg["snapshot_id"] = "snap-20261110-120000-legacy"
leg["recorded_at"] = "2026-11-10T12:00:00+00:00"
leg["run_fingerprint"] = None
json.dump(leg, open(os.path.join(sdir, "snap-20261110-120000-legacy.json"), "w", encoding="utf-8"), indent=2, sort_keys=True)
PY

# Edit fix-a before Checkpoint 2 (only 3 samples -> implemented_pending_data -> Still watching!)
printf -- '---\nname: fix-a\ndescription: v2 improved\n---\n# Fix A v2\n' > "${SKILLS_M}/fix-a/SKILL.md"

bash "${DEBRIEF}" aggregate --days 30 --cache-dir "${MULTI_DIR}/cp2/cache" --log "${MULTI_DIR}/cp2/hooks.jsonl" \
	--skills-dir "${SKILLS_M}" --reports-dir "${REPORTS_M}" --no-auto-repos --no-github-cache \
	--pr-reviews "${MULTI_DIR}/cp2/cache/github/acme__api.reviews.json" \
	--pr-reviews "${MULTI_DIR}/cp2/cache/github/acme__web.reviews.json" \
	--compare-prev --out "${MULTI_DIR}/agg2.json" >/dev/null
R2_M="$(bash "${DEBRIEF}" render --aggregate "${MULTI_DIR}/agg2.json" --reports-dir "${REPORTS_M}" \
	--skills-dir "${SKILLS_M}" --out "${MULTI_DIR}/report2.html" --json)"

# Backdate Checkpoint 2 snapshot & latest pointers to 2026-11-17T10:00:00+00:00
python3 -B - "${R2_M}" "${REPORTS_M}/snapshots" <<'PY'
import glob, json, os, sys
r2 = json.loads(sys.argv[1])
sdir = sys.argv[2]
s2_id = json.load(open(r2["snapshot"], encoding="utf-8"))["snapshot_id"]
for p in glob.glob(os.path.join(sdir, "*.json")):
    d = json.load(open(p, encoding="utf-8"))
    if d.get("snapshot_id") == s2_id:
        d["recorded_at"] = "2026-11-17T10:00:00+00:00"
        json.dump(d, open(p, "w", encoding="utf-8"), indent=2, sort_keys=True)
PY

# Verify CP2 intermediate state: fix-a is implemented_pending_data -> 'Still watching' in CP2 HTML!
if python3 -B - "${MULTI_DIR}/agg2.json" "${MULTI_DIR}/report2.html" <<'PY'
import json, sys
agg2 = json.load(open(sys.argv[1], encoding="utf-8"))
h2 = open(sys.argv[2], encoding="utf-8").read()
by_t = {r["target"]: r for r in agg2["diff_from_prev"]["accountability"]}
assert by_t["fix-a"]["status"] == "implemented_pending_data", by_t["fix-a"]
assert 'data-fix-target="fix-a" data-fix-status="Still watching"' in h2, "CP2 HTML must show fix-a as Still watching"
PY
then
	ok "Checkpoint 2 marks fix-a implemented_pending_data -> 'Still watching'"
else
	no "Checkpoint 2 fix-a Still watching state"
fi

# Edit fix-b before Checkpoint 3 (errors worsen 3 -> 4 => implemented_ineffective -> Needs attention!)
# Meanwhile fix-a now has 5 clean sessions (0 errors => implemented_verified -> Helped!)
printf -- '---\nname: fix-b\ndescription: v2 tweaked\n---\n# Fix B v2\n' > "${SKILLS_M}/fix-b/SKILL.md"

bash "${DEBRIEF}" aggregate --days 30 --cache-dir "${MULTI_DIR}/cp3/cache" --log "${MULTI_DIR}/cp3/hooks.jsonl" \
	--skills-dir "${SKILLS_M}" --reports-dir "${REPORTS_M}" --no-auto-repos --no-github-cache \
	--pr-reviews "${MULTI_DIR}/cp3/cache/github/acme__api.reviews.json" \
	--pr-reviews "${MULTI_DIR}/cp3/cache/github/acme__web.reviews.json" \
	--compare-prev --out "${MULTI_DIR}/agg3.json" >/dev/null
R3_M="$(bash "${DEBRIEF}" render --aggregate "${MULTI_DIR}/agg3.json" --reports-dir "${REPORTS_M}" \
	--skills-dir "${SKILLS_M}" --out "${MULTI_DIR}/report3.html" --json)"

# Backdate Checkpoint 3 to 2026-11-24T10:00:00+00:00 and re-render deterministically so final HTML has exact 2026-11-24 date
python3 -B - "${R3_M}" "${REPORTS_M}/snapshots" <<'PY'
import glob, json, os, sys
r3 = json.loads(sys.argv[1])
sdir = sys.argv[2]
s3_id = json.load(open(r3["snapshot"], encoding="utf-8"))["snapshot_id"]
for p in glob.glob(os.path.join(sdir, "*.json")):
    d = json.load(open(p, encoding="utf-8"))
    if d.get("snapshot_id") == s3_id:
        d["recorded_at"] = "2026-11-24T10:00:00+00:00"
        json.dump(d, open(p, "w", encoding="utf-8"), indent=2, sort_keys=True)
PY

# Render final Checkpoint 3 dashboard (with --no-snapshot so CP3 stays dated 2026-11-24 and matches its persisted snap)
bash "${DEBRIEF}" render --aggregate "${MULTI_DIR}/agg3.json" --reports-dir "${REPORTS_M}" \
	--skills-dir "${SKILLS_M}" --no-snapshot --out "${MULTI_DIR}/final-dashboard.html" >/dev/null

# Audit the final rendered HTML dashboard -> MUST exit 0 with 0 findings!
if bash "${DEBRIEF}" audit --aggregate "${MULTI_DIR}/agg3.json" --html "${MULTI_DIR}/final-dashboard.html" --json > "${MULTI_DIR}/audit3.json"
then
	ok "debrief audit passes on final 3-checkpoint two-tab dashboard (0 findings)"
else
	no "debrief audit failed on final 3-checkpoint two-tab dashboard"
fi

# Line-by-line ground-truth verification of EVERY claim in final-dashboard.html
if python3 -B - "${MULTI_DIR}/agg3.json" "${MULTI_DIR}/final-dashboard.html" "${MULTI_DIR}/audit3.json" "${NOW_EP}" <<'PY'
import datetime
import json
import re
import sys
from html.parser import HTMLParser

agg3 = json.load(open(sys.argv[1], encoding="utf-8"))
html = open(sys.argv[2], encoding="utf-8").read()
audit3 = json.load(open(sys.argv[3], encoding="utf-8"))
now_ep = int(sys.argv[4])

assert audit3["ok"] is True and audit3["checks_failed"] == 0, audit3

class DomExtractor(HTMLParser):
    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.ids = set()
        self.tabs = {}
        self.nav_links = {"current": [], "history": []}
        self.history_kpis = {}
        self.delta_tiles = {}
        self.journey = {}
        self.line_points = {"errors-per-chat": [], "redirects-per-chat": []}
        self.pr_bars = []
        self.pr_totals = []
        self.fixes = []
        self.skipped_runs = None
        self.visible_parts = []
        self.style_parts = []
        self._skip = 0
        self._in_style = False
        self._cur_nav = None
        self._cur_tab = None
        self._tab_buf = []
        self._cur_kpi = None
        self._kpi_buf = []
        self._cur_journey = None
        self._journey_buf = []
        self._cur_chart = None
        self._cur_fix = None
        self._fix_cells = []
        self._in_td = False
        self._td_buf = []
        self._cur_link_href = None
        self._cur_link_buf = []

    def handle_starttag(self, tag, attrs):
        t = tag.lower()
        amap = {k.lower(): (v or "") for k, v in attrs}
        if amap.get("id"):
            self.ids.add(amap["id"])
        if t == "script":
            self._skip += 1
            return
        if t == "style":
            self._skip += 1
            self._in_style = True
            return
        if amap.get("role") == "tab":
            self._cur_tab = amap.get("data-view")
            self._tab_buf = []
        if t == "div" and "nav-links" in amap.get("class", "") and amap.get("data-view-panel"):
            self._cur_nav = amap["data-view-panel"]
        if t == "a" and self._cur_nav and amap.get("href", "").startswith("#"):
            self._cur_link_href = amap["href"]
            self._cur_link_buf = []
        if amap.get("data-history-kpi"):
            self._cur_kpi = amap["data-history-kpi"]
            self._kpi_buf = []
        if amap.get("data-delta-metric"):
            self.delta_tiles[amap["data-delta-metric"]] = {
                "value": amap.get("data-delta-value"),
                "prev": amap.get("data-delta-prev"),
                "curr": amap.get("data-delta-curr"),
            }
        if amap.get("data-journey-metric"):
            self._cur_journey = amap["data-journey-metric"]
            self._journey_buf = []
        if amap.get("data-chart-svg"):
            self._cur_chart = amap["data-chart-svg"]
        if t == "circle" and self._cur_chart in self.line_points and amap.get("data-point-value") is not None:
            self.line_points[self._cur_chart].append({
                "label": amap.get("data-point-label"),
                "value": float(amap["data-point-value"]),
                "sessions": int(amap["data-point-sessions"]),
            })
        if t == "rect" and self._cur_chart == "weekly-pr-bugs" and amap.get("data-repo"):
            self.pr_bars.append({
                "week": amap.get("data-week"),
                "repo": amap.get("data-repo"),
                "count": int(amap["data-count"]),
            })
        if t == "text" and self._cur_chart == "weekly-pr-bugs" and amap.get("data-week-total") is not None:
            self.pr_totals.append((amap.get("data-week-label"), int(amap["data-week-total"])))
        if t == "tr" and amap.get("data-fix-target"):
            self._cur_fix = {"target": amap["data-fix-target"], "status": amap.get("data-fix-status"), "cells": []}
        if t == "td" and self._cur_fix is not None:
            self._in_td = True
            self._td_buf = []
        if amap.get("data-skipped-runs") is not None:
            self.skipped_runs = int(amap["data-skipped-runs"])

    def handle_endtag(self, tag):
        t = tag.lower()
        if t == "script":
            self._skip = max(0, self._skip - 1)
            return
        if t == "style":
            self._in_style = False
            self._skip = max(0, self._skip - 1)
            return
        if t == "button" and self._cur_tab is not None:
            self.tabs[self._cur_tab] = " ".join("".join(self._tab_buf).split())
            self._cur_tab = None
        if t == "a" and self._cur_link_href is not None:
            self.nav_links[self._cur_nav].append((self._cur_link_href, " ".join("".join(self._cur_link_buf).split())))
            self._cur_link_href = None
        if t == "div" and self._cur_nav is not None:
            self._cur_nav = None
        if t == "dd" and self._cur_kpi is not None:
            self.history_kpis[self._cur_kpi] = " ".join("".join(self._kpi_buf).split())
            self._cur_kpi = None
        if t == "div" and self._cur_journey is not None and not self._journey_buf:
            pass
        if t == "svg" and self._cur_chart is not None:
            self._cur_chart = None
        if t == "td" and self._in_td:
            self._cur_fix["cells"].append(" ".join("".join(self._td_buf).split()))
            self._in_td = False
        if t == "tr" and self._cur_fix is not None:
            self.fixes.append(self._cur_fix)
            self._cur_fix = None

    def handle_data(self, data):
        if self._in_style:
            self.style_parts.append(data)
            return
        if self._skip > 0:
            return
        if self._cur_tab is not None:
            self._tab_buf.append(data)
        if self._cur_link_href is not None:
            self._cur_link_buf.append(data)
        if self._cur_kpi is not None:
            self._kpi_buf.append(data)
        if self._in_td:
            self._td_buf.append(data)
        self.visible_parts.append(data)

dom = DomExtractor()
dom.feed(html)
css = "\n".join(dom.style_parts)
vis = " ".join(dom.visible_parts)

# A. Mode switcher + theme-native high-contrast tokens
assert dom.tabs.get("current") == "Current Report (Last 30 Days)", dom.tabs
assert dom.tabs.get("history") == "History & Progress (Start → Now)", dom.tabs
for tok in ("--direction", "--subtle", "--line", "#FFFFFF"):
    assert tok in css, f"missing high-contrast tab CSS token {tok}"

# B. Tab 1 (Current Report): all 7 operational groups + EXACT Delta Strip numbers (CP3 - CP2)
for gid in ("g-summary", "g-health", "g-work", "g-flow", "g-skills", "g-coach", "g-next"):
    assert gid in dom.ids, f"missing Tab 1 group {gid}"

# CP3 (20 chats, 1.0 err/chat, 1 serious PR bug, 1 verified fix) minus CP2 (12 chats, 1.5 err/chat, 2 serious PR bugs):
assert dom.delta_tiles["new-chats"]["value"] == "8", dom.delta_tiles
assert dom.delta_tiles["new-pr-catches"]["value"] == "-1", dom.delta_tiles
assert dom.delta_tiles["verified-fixes"]["value"] == "1", dom.delta_tiles
assert "Chats in window" in vis and "+8 net" in vis and "12 → 20 in window" in vis
assert "Serious PR bugs in window" in vis and "-1 net" in vis and "2 → 1 serious P0/P1 in window" in vis
assert "New chats" not in vis and "New PR catches" not in vis
assert dom.delta_tiles["errors-per-chat"]["prev"] == "1.5", dom.delta_tiles
assert dom.delta_tiles["errors-per-chat"]["curr"] == "1", dom.delta_tiles
assert dom.delta_tiles["errors-per-chat"]["value"] == "-0.5", dom.delta_tiles
# Score movement matches exact radar_diff mean_score * 100
rd = agg3["diff_from_prev"]["radar_diff"]
exp_sc_prev = round(rd["mean_score_prev"] * 100.0, 1)
exp_sc_curr = round(rd["mean_score_curr"] * 100.0, 1)
assert abs(float(dom.delta_tiles["health-score"]["prev"]) - exp_sc_prev) < 0.05, dom.delta_tiles
assert abs(float(dom.delta_tiles["health-score"]["curr"]) - exp_sc_curr) < 0.05, dom.delta_tiles

# C. Tab 2 (History & Progress): Masthead KPIs match EXACT ground truth
assert dom.history_kpis["tracking-since"] == "Nov 10, 2026", dom.history_kpis
assert dom.history_kpis["checkpoints"] == "3", dom.history_kpis
assert dom.history_kpis["errors-per-chat"] == "3 → 1", dom.history_kpis
assert dom.history_kpis["clean-prs"] == "25% → 75%", dom.history_kpis
assert dom.history_kpis["skills-self-loaded"] == "60% → 90%", dom.history_kpis
assert dom.history_kpis["fixes-verified"] == "1", dom.history_kpis

# D. History .site-nav links match exact 4 targets and every #href exists in DOM
assert dom.nav_links["history"] == [
    ("#history-start-now", "Start vs Now"),
    ("#history-mistakes", "Fewer Mistakes"),
    ("#history-pr-bugs", "Cleaner PRs"),
    ("#history-fixes", "Fixes & Impact"),
], dom.nav_links["history"]
for href, _ in dom.nav_links["history"]:
    assert href[1:] in dom.ids, f"broken history nav href {href}"

# E. Section 01: Where You Started vs. Where You Are Now exact values
assert "Where You Started vs. Where You Are Now" in vis
assert "3 → 1" in vis and "Down by 2 per chat" in vis
assert "1.5 → 0.25" in vis and "Down by 1.25 per chat" in vis
assert "25% → 75%" in vis and "Up 50 points" in vis
assert "60% → 90%" in vis and "Up 30 points" in vis

# F. Section 02: Inline SVG line charts match ALL 3 checkpoints EXACTLY
assert dom.line_points["errors-per-chat"] == [
    {"label": "Nov 10", "value": 3.0, "sessions": 10},
    {"label": "Nov 17", "value": 1.5, "sessions": 12},
    {"label": "Nov 24", "value": 1.0, "sessions": 20},
], dom.line_points["errors-per-chat"]
assert dom.line_points["redirects-per-chat"] == [
    {"label": "Nov 10", "value": 1.5, "sessions": 10},
    {"label": "Nov 17", "value": 1.0, "sessions": 12},
    {"label": "Nov 24", "value": 0.25, "sessions": 20},
], dom.line_points["redirects-per-chat"]

# G. Section 03: Inline SVG stacked bars match exact per-PR event-week serious P0/P1 counts by repo AND strictly exclude 2 CI-timing false alarms!
def _monday_lbl(ep):
    dt = datetime.datetime.fromtimestamp(ep, tz=datetime.timezone.utc)
    iy, iw, _ = dt.isocalendar()
    mon = datetime.date.fromisocalendar(iy, iw, 1)
    return f"{mon.strftime('%b')} {mon.day}"

wk1_lbl = _monday_lbl(now_ep - 14 * 86400)
wk2_lbl = _monday_lbl(now_ep - 7 * 86400)
wk3_lbl = _monday_lbl(now_ep - 1800)
assert 'data-pr-bugs-mode="event_week"' in html, "expected event_week mode when PR timestamps exist"
assert "Serious P0/P1 bugs caught after push each week by repository (CI-timing false alarms excluded)" in vis
assert dom.pr_totals == [(wk1_lbl, 4), (wk2_lbl, 2), (wk3_lbl, 1)], dom.pr_totals
bars_map = {(b["week"], b["repo"]): b["count"] for b in dom.pr_bars}
assert bars_map == {
    (wk1_lbl, "acme/api"): 3,
    (wk1_lbl, "acme/web"): 1,
    (wk2_lbl, "acme/api"): 2,
    (wk3_lbl, "acme/api"): 1,
}, bars_map
assert "2 CI-timing/sandbox false alarms excluded" in vis

# H. Section 04: Fixes & Impact timeline + quiet footer for 1 skipped unchanged run
fixes_by_target = {f["target"]: f for f in dom.fixes}
assert fixes_by_target["fix-a"]["status"] == "Helped", fixes_by_target["fix-a"]
assert "3 → 0 errors/chat" in fixes_by_target["fix-a"]["cells"][2], fixes_by_target["fix-a"]
assert fixes_by_target["fix-b"]["status"] == "Needs attention", fixes_by_target["fix-b"]
assert "3 → 4 errors/chat" in fixes_by_target["fix-b"]["cells"][2], fixes_by_target["fix-b"]
assert dom.skipped_runs == 1, dom.skipped_runs
assert "1 unchanged run skipped from this timeline." in vis

# I. Zero internal jargon anywhere in visible rendered HTML text
for forbidden in (
    "auto-deduplicated ledger",
    "run_fingerprint",
    "diff_from_prev",
    "analyzed facets",
    "reviewed facets",
    "missing_path_probe",
    "by_shape_model",
    "unchecked_side_effects",
    "skill_metrics",
):
    assert forbidden not in vis.lower(), f"forbidden internal jargon {forbidden!r} leaked into visible HTML!"
PY
then
	ok "line-by-line ground-truth validation passed on every KPI, delta, SVG trend point, stacked PR bar, fix pill, and zero-jargon invariant"
else
	no "line-by-line ground-truth validation"
fi

# ---------------------------------------------------------------------------
# 5. Negative mutant tests against debrief audit (must exit 1!)
# ---------------------------------------------------------------------------
if python3 -B - "${LIB}" "${MULTI_DIR}/agg3.json" "${MULTI_DIR}/final-dashboard.html" <<'PY'
import json
import sys

sys.path.insert(0, sys.argv[1])
from debrief_audit import audit_report

agg3 = json.load(open(sys.argv[2], encoding="utf-8"))
html_ok = open(sys.argv[3], encoding="utf-8").read()

base = audit_report(agg3, html=html_ok)
assert base["ok"] is True, base

def codes(res):
    return {f["code"] for f in res["findings"]}

# Mutant 1: inject "auto-deduplicated ledger" jargon into History view
m1 = audit_report(agg3, html=html_ok.replace("1 unchanged run skipped", "auto-deduplicated ledger skipped"))
assert not m1["ok"] and "html_schema_jargon" in codes(m1), m1

# Mutant 2: break a History #href anchor
m2 = audit_report(agg3, html=html_ok.replace('href="#history-fixes"', 'href="#history-broken-link"'))
assert not m2["ok"] and "broken_internal_anchors" in codes(m2), m2

# Mutant 3: misreport Delta Strip new-chats count (claim 99 instead of 8)
m3 = audit_report(agg3, html=html_ok.replace('data-delta-metric="new-chats" data-delta-value="8"', 'data-delta-metric="new-chats" data-delta-value="99"'))
assert not m3["ok"] and "delta_strip_chats_mismatch" in codes(m3), m3

# Mutant 4: leak raw snap-20261110 ID inside History panel
m4 = audit_report(agg3, html=html_ok.replace("1 unchanged run skipped", "snap-20261110-120000 skipped"))
assert not m4["ok"] and "html_snapshot_id_jargon" in codes(m4), m4

# Mutant 5: render History tab with Checkpoints == 1
m5 = audit_report(agg3, html=html_ok.replace('data-history-kpi="checkpoints">3<', 'data-history-kpi="checkpoints">1<'))
assert not m5["ok"] and "invalid_history_checkpoint_count" in codes(m5), m5

# Mutant 6: misreport Delta Strip new-pr-catches (-1 mutated to +5)
m6 = audit_report(agg3, html=html_ok.replace('data-delta-metric="new-pr-catches" data-delta-value="-1"', 'data-delta-metric="new-pr-catches" data-delta-value="5"'))
assert not m6["ok"] and "delta_strip_pr_catches_mismatch" in codes(m6), m6

# Mutant 7: misreport Delta Strip health-score value
import re as _re
m7_html = _re.sub(
    r'(data-delta-metric="health-score"[^>]*data-delta-value=")[^"]+(")',
    r'\g<1>99.9\2',
    html_ok,
    count=1,
)
assert m7_html != html_ok, "health-score tile not found for mutation"
m7 = audit_report(agg3, html=m7_html)
assert not m7["ok"] and "delta_strip_health_score_mismatch" in codes(m7), m7
PY
then
	ok "negative mutant tests prove debrief audit catches jargon, broken History anchors, Delta Strip drift (chats, PR catches, health score), snapshot ID leaks, and <2 checkpoints"
else
	no "negative mutant tests on v3 dashboard"
fi

# Verify CLI `debrief audit` exits 1 on mutated dashboards (jargon, new-pr-catches, health-score)
MUT_HTML="${MULTI_DIR}/mutated.html"
MUT_PR_HTML="${MULTI_DIR}/mutated-pr.html"
MUT_HS_HTML="${MULTI_DIR}/mutated-hs.html"
python3 -B - "${MULTI_DIR}/final-dashboard.html" "${MUT_HTML}" "${MUT_PR_HTML}" "${MUT_HS_HTML}" <<'PY'
import re, sys
s = open(sys.argv[1], encoding="utf-8").read()
open(sys.argv[2], "w", encoding="utf-8").write(s.replace("1 unchanged run skipped", "auto-deduplicated ledger"))
s_pr = s.replace('data-delta-metric="new-pr-catches" data-delta-value="-1"', 'data-delta-metric="new-pr-catches" data-delta-value="7"')
assert s_pr != s
open(sys.argv[3], "w", encoding="utf-8").write(s_pr)
s_hs = re.sub(
    r'(data-delta-metric="health-score"[^>]*data-delta-curr=")[^"]+(")',
    r'\g<1>12.3\2',
    s,
    count=1,
)
assert s_hs != s
open(sys.argv[4], "w", encoding="utf-8").write(s_hs)
PY
set +e
bash "${DEBRIEF}" audit --aggregate "${MULTI_DIR}/agg3.json" --html "${MUT_HTML}" >/dev/null 2>&1
rc_mut=$?
bash "${DEBRIEF}" audit --aggregate "${MULTI_DIR}/agg3.json" --html "${MUT_PR_HTML}" >/dev/null 2>&1
rc_mut_pr=$?
bash "${DEBRIEF}" audit --aggregate "${MULTI_DIR}/agg3.json" --html "${MUT_HS_HTML}" >/dev/null 2>&1
rc_mut_hs=$?
set -e
if [ "${rc_mut}" -eq 1 ] && [ "${rc_mut_pr}" -eq 1 ] && [ "${rc_mut_hs}" -eq 1 ]; then
	ok "debrief audit CLI exits 1 on mutated jargon, new-pr-catches, and health-score tiles"
else
	no "debrief audit CLI expected exit 1 on all 3 mutants, got jargon=${rc_mut} pr=${rc_mut_pr} hs=${rc_mut_hs}"
fi

# ---------------------------------------------------------------------------
# 6. Regression suite for Fix Round 1 (all 10 audit findings)
# ---------------------------------------------------------------------------
if python3 -B - "${LIB}" "${TMP}/reg" "${MULTI_DIR}/agg3.json" <<'PY'
import json
import os
import re
import sys

lib_dir, work, agg3_path = sys.argv[1], sys.argv[2], sys.argv[3]
sys.path.insert(0, lib_dir)
os.makedirs(work, exist_ok=True)

from debrief_audit import audit_report
from debrief_diff import build_snapshot, diff_snapshots
from debrief_history import _snap_clean_prs_pct, build_delta_strip, build_history_model
from debrief_render import render_html
from debrief_render_history import _render_line_trend_svg, _render_pr_bugs_stacked_svg, render_history_panel

# R1 + R2 + R5: Legacy pre-v3 snapshot + v3 snapshot honesty
legacy_snap = {
    "snapshot_id": "snap-20261101-100000",
    "recorded_at": "2026-11-01T10:00:00+00:00",
    "run_fingerprint": None,
    "scope": {"scope_key": "leg_scope"},
    "kpis": {
        "top_level_sessions": 10,
        "total_sessions": 10,
        "total_errors": 20,
        "redirect_goal": 5,
        # Pre-v3 legacy snapshot: only has all-severity review_escape_rate_pct, NO P0/P1 serious counts
        "review_prs_reviewed": 5,
        "review_escape_rate_pct": 40.0,
    },
}
v3_snap = {
    "snapshot_id": "snap-20261110-100000",
    "recorded_at": "2026-11-10T10:00:00+00:00",
    "run_fingerprint": "fp-v3",
    "scope": {"scope_key": "leg_scope"},
    "kpis": {
        "top_level_sessions": 12,
        "total_sessions": 12,
        "total_errors": 12,
        "redirect_goal": 3,
        "review_prs_reviewed": 5,
        "serious_pr_bugs": 3,
        "clean_prs_pct": 80.0,
    },
    "serious_pr_bugs_by_repo": {"acme/api": 3},
    "review_summary": {
        "prs_reviewed": 5,
        "prs_with_serious_escapes": 1,
        "clean_prs_pct": 80.0,
        "real_p0": 1,
        "real_p1": 2,
        "timing_noise_p1": 0,
        "serious_by_repo": {"acme/api": 3},
    },
}
unsynced_v3_snap = {
    "snapshot_id": "snap-20261117-100000",
    "recorded_at": "2026-11-17T10:00:00+00:00",
    "run_fingerprint": "fp-v3-noprs",
    "scope": {"scope_key": "leg_scope"},
    "kpis": {
        "top_level_sessions": 14,
        "total_sessions": 14,
        "total_errors": 10,
        "redirect_goal": 2,
        "review_prs_reviewed": 0,
    },
}

# Finding 5: _snap_clean_prs_pct MUST return None for pre-v3 snapshot lacking P0/P1 escape counts
assert _snap_clean_prs_pct(legacy_snap) is None, f"expected None, got {_snap_clean_prs_pct(legacy_snap)}"
assert _snap_clean_prs_pct(v3_snap) == 80.0

# Finding 1: weekly_pr_bugs MUST ONLY include measured PR review weeks (never fabricate a 0 bar for legacy or unsynced weeks)
leg_hist = build_history_model(
    {"meta": {"scope": {"scope_key": "leg_scope"}}},
    snapshots=[legacy_snap, v3_snap, unsynced_v3_snap],
)
assert len(leg_hist["weekly_pr_bugs"]) == 1, f"fabricated fake 0 bar for unmeasured weeks: {leg_hist['weekly_pr_bugs']}"
assert leg_hist["weekly_pr_bugs"][0]["total"] == 3 and leg_hist["weekly_pr_bugs"][0]["by_repo"] == {"acme/api": 3}
assert leg_hist["trajectory"]["clean_prs_pct"]["start"] is None, leg_hist["trajectory"]["clean_prs_pct"]

# Finding 2: Delta Strip omits new_pr_catches whenever EITHER side lacks PR review baselines
# Case 2a: prev is legacy (no serious PR baseline), curr has 3 serious PR bugs -> MUST NOT fabricate +3 (0 -> 3)
ds_leg_to_v3 = build_delta_strip(
    {
        "meta": {"top_level_sessions": 12},
        "review_escapes": {"prs_reviewed": 5, "real_p0": 1, "real_p1": 2},
    },
    prev_snap=legacy_snap,
)
assert ds_leg_to_v3 is not None and ds_leg_to_v3["new_pr_catches"] is None, ds_leg_to_v3
# Case 2b: prev has 3 serious PR bugs, curr ran without PR reviews -> MUST NOT fabricate green -3 (3 -> 0)
ds_v3_to_noprs = build_delta_strip(
    {
        "meta": {"top_level_sessions": 14},
        "review_escapes": None,
    },
    prev_snap=v3_snap,
)
assert ds_v3_to_noprs is not None and ds_v3_to_noprs["new_pr_catches"] is None, ds_v3_to_noprs
# Case 2c: BOTH sides have measured PR baselines -> computes exact delta
ds_both = build_delta_strip(
    {
        "meta": {"top_level_sessions": 14},
        "review_escapes": {"prs_reviewed": 5, "real_p0": 0, "real_p1": 1},
    },
    prev_snap=v3_snap,
)
assert ds_both is not None and ds_both["new_pr_catches"] == -2, ds_both

# R3: _render_line_trend_svg NEVER clips data points above plot area (raw_max = 4.5, 4.9, 8.2)
for peak in (4.5, 4.9, 8.2):
    pts = [
        {"week": "2026-W45", "week_label": "Nov 2", "errors_per_chat": 1.0, "sessions": 10},
        {"week": "2026-W46", "week_label": "Nov 9", "errors_per_chat": peak, "sessions": 10},
    ]
    svg_html = _render_line_trend_svg("Errors", "errors-per-chat", pts, "errors_per_chat", "errors/chat")
    cys = [float(m.group(1)) for m in re.finditer(r'<circle[^>]*\bcy="([^"]+)"', svg_html)]
    assert len(cys) == 2, f"expected 2 circles for peak={peak}, got {cys}"
    for cy in cys:
        assert 24.0 <= cy <= 188.0, f"circle cy={cy} clipped outside plot area [24.0, 188.0] for raw_max={peak}"

# R4: 3-checkpoint implemented_pending_data carry-forward when skill STILL appears in CP2 skill_recommendations
sk_dir = os.path.join(work, "skills")
os.makedirs(os.path.join(sk_dir, "sticky-sk"), exist_ok=True)
sk_file = os.path.join(sk_dir, "sticky-sk", "SKILL.md")
with open(sk_file, "w", encoding="utf-8") as fh:
    fh.write("---\nname: sticky-sk\n---\n# v1\n")

agg_cp1 = {
    "meta": {"top_level_sessions": 10, "scope": {"scope_key": "r4"}},
    "by_harness": {"claude": {"sessions": 10, "errors": 15}},
    "skill_table": [{"skill": "sticky-sk", "mined_loads": 5, "error_rate_per_session": 3.0, "redirect_interjections": 0, "hook_loads": 0}],
    "skill_recommendations": [{"action": "modify", "target": "sticky-sk", "suggestion": "Tighten error handling"}],
}
snap_cp1 = build_snapshot(agg_cp1, skills_dirs=[sk_dir], snapshot_id="snap-r4-1")

# Edit skill between CP1 and CP2
with open(sk_file, "w", encoding="utf-8") as fh:
    fh.write("---\nname: sticky-sk\n---\n# v2 improved\n")

# CP2: only 3 post-edit sessions AND sticky-sk STILL appears in skill_recommendations!
agg_cp2 = {
    "meta": {"top_level_sessions": 10, "scope": {"scope_key": "r4"}},
    "by_harness": {"claude": {"sessions": 10, "errors": 6}},
    "skill_table": [{"skill": "sticky-sk", "mined_loads": 3, "error_rate_per_session": 2.0, "redirect_interjections": 0, "hook_loads": 0}],
    "skill_recommendations": [{"action": "modify", "target": "sticky-sk", "suggestion": "Still noisy"}],
}
snap_cp2_prelim = build_snapshot(agg_cp2, skills_dirs=[sk_dir], snapshot_id="snap-r4-2")
diff_1_2 = diff_snapshots(snap_cp1, snap_cp2_prelim, skills_dirs=[sk_dir])
by_t_12 = {r["target"]: r for r in diff_1_2["accountability"]}
assert by_t_12["sticky-sk"]["status"] == "implemented_pending_data", by_t_12["sticky-sk"]

# Rebuild persisted CP2 snapshot with diff_from_prev attached (as real pipeline does)
agg_cp2["diff_from_prev"] = diff_1_2
snap_cp2 = build_snapshot(agg_cp2, skills_dirs=[sk_dir], snapshot_id="snap-r4-2")
rec_cp2 = [r for r in snap_cp2["recommendations"] if r["target"] == "sticky-sk"][0]
rec_cp1 = [r for r in snap_cp1["recommendations"] if r["target"] == "sticky-sk"][0]
assert rec_cp2["target_sha"] == rec_cp1["target_sha"], "CP2 overwrote pre-edit target_sha when skill still appeared in skill_recommendations!"
assert rec_cp2["target_metric"]["baseline"] == 3.0, rec_cp2["target_metric"]

# CP3: 5 clean post-edit sessions -> sticky-sk no longer in skill_recommendations -> MUST classify as implemented_verified (Helped)!
agg_cp3 = {
    "meta": {"top_level_sessions": 12, "scope": {"scope_key": "r4"}},
    "by_harness": {"claude": {"sessions": 12, "errors": 0}},
    "skill_table": [{"skill": "sticky-sk", "mined_loads": 5, "error_rate_per_session": 0.0, "redirect_interjections": 0, "hook_loads": 0}],
    "skill_recommendations": [],
}
snap_cp3 = build_snapshot(agg_cp3, skills_dirs=[sk_dir], snapshot_id="snap-r4-3")
diff_2_3 = diff_snapshots(snap_cp2, snap_cp3, skills_dirs=[sk_dir])
by_t_23 = {r["target"]: r for r in diff_2_3["accountability"]}
assert by_t_23["sticky-sk"]["status"] == "implemented_verified", f"expected implemented_verified, got {by_t_23['sticky-sk']}"

# R6: 4 checkpoints across 2 ISO weeks -> Section 02 footer honestly reports "2 weeks (4 checkpoints)"
four_cp_two_wk = [
    {"snapshot_id": "w1-a", "recorded_at": "2026-11-09T10:00:00Z", "run_fingerprint": "f1", "scope": {"scope_key": "wk2"}, "kpis": {"top_level_sessions": 10, "total_errors": 30, "redirect_goal": 10}},
    {"snapshot_id": "w1-b", "recorded_at": "2026-11-11T10:00:00Z", "run_fingerprint": "f2", "scope": {"scope_key": "wk2"}, "kpis": {"top_level_sessions": 10, "total_errors": 25, "redirect_goal": 8}},
    {"snapshot_id": "w2-a", "recorded_at": "2026-11-16T10:00:00Z", "run_fingerprint": "f3", "scope": {"scope_key": "wk2"}, "kpis": {"top_level_sessions": 10, "total_errors": 15, "redirect_goal": 5}},
    {"snapshot_id": "w2-b", "recorded_at": "2026-11-18T10:00:00Z", "run_fingerprint": "f4", "scope": {"scope_key": "wk2"}, "kpis": {"top_level_sessions": 10, "total_errors": 10, "redirect_goal": 2}},
]
h_wk2 = build_history_model({"meta": {"scope": {"scope_key": "wk2"}}}, snapshots=four_cp_two_wk)
assert h_wk2["checkpoints"] == 4 and h_wk2["bucket_granularity"] == "week" and len(h_wk2["weekly_mistakes"]) == 2
panel_wk2 = render_history_panel(h_wk2)
assert "measured across 2 weeks (4 checkpoints)." in panel_wk2, panel_wk2

# R7: Missing recorded_at MUST NEVER leak snap-... into SVG/HTML and MUST pass debrief audit
agg_nots = json.load(open(agg3_path, encoding="utf-8"))
nots_scope = agg_nots["meta"]["scope"]["scope_key"]
missing_ts_snaps = [
    {"snapshot_id": "snap-20261001-000000-notimestamp", "recorded_at": None, "run_fingerprint": "m1", "scope": {"scope_key": nots_scope}, "kpis": {"top_level_sessions": 5, "total_errors": 15, "redirect_goal": 5}},
    {"snapshot_id": "snap-20261110-100000", "recorded_at": "2026-11-10T10:00:00Z", "run_fingerprint": "m2", "scope": {"scope_key": nots_scope}, "kpis": {"top_level_sessions": 8, "total_errors": 16, "redirect_goal": 4}},
    {"snapshot_id": "snap-20261117-100000", "recorded_at": "2026-11-17T10:00:00Z", "run_fingerprint": "m3", "scope": {"scope_key": nots_scope}, "kpis": {"top_level_sessions": 10, "total_errors": 10, "redirect_goal": 2}},
]
h_nots = build_history_model(agg_nots, snapshots=missing_ts_snaps)
panel_nots = render_history_panel(h_nots)
assert "snap-" not in panel_nots, "raw snap-... ID leaked into rendered History SVG/HTML when recorded_at was missing!"
html_nots = render_html(agg_nots, history=h_nots)
assert "snap-20261001" not in html_nots, "missing-recorded_at snapshot ID leaked into rendered HTML!"
audit_nots = audit_report(agg_nots, html=html_nots)
assert audit_nots["ok"] is True, f"debrief audit failed on missing recorded_at report: {audit_nots}"

# R8: Older CP1 'improved' changepoint MUST NOT falsely upgrade a newer CP2 'implemented_pending_data' fix to 'Helped'
cp_old_new_snaps = [
    {
        "snapshot_id": "s-old-1",
        "recorded_at": "2026-11-10T10:00:00Z",
        "run_fingerprint": "cp-old",
        "scope": {"scope_key": "cpord"},
        "kpis": {"top_level_sessions": 10, "total_errors": 20, "redirect_goal": 5},
        "changepoints_summary": [
            {
                "kind": "skill",
                "target": "fix-z",
                "edited_at": "2026-11-08T10:00:00Z",
                "edited_sha": "oldsha1",
                "verdict": "improved",
                "pre": {"errors_per_session": 4.0},
                "post": {"errors_per_session": 2.0},
            }
        ],
    },
    {
        "snapshot_id": "s-new-2",
        "recorded_at": "2026-11-17T10:00:00Z",
        "run_fingerprint": "cp-new",
        "scope": {"scope_key": "cpord"},
        "kpis": {"top_level_sessions": 12, "total_errors": 12, "redirect_goal": 3},
        "accountability_summary": [
            {
                "rec_id": "rec_fix_z_v2",
                "target": "fix-z",
                "action": "modify",
                "summary": "New fix-z revision",
                "status": "implemented_pending_data",
                "metric": {"name": "errors_per_session", "prev": 2.0, "curr": None},
                "recorded_at": "2026-11-17T10:00:00Z",
            }
        ],
    },
]
h_cpord = build_history_model({"meta": {"scope": {"scope_key": "cpord"}}}, snapshots=cp_old_new_snaps)
fix_z_rows = [f for f in h_cpord["fixes_timeline"] if f["target"] == "fix-z"]
assert len(fix_z_rows) == 1, fix_z_rows
assert fix_z_rows[0]["status_pill"] == "Still watching" and fix_z_rows[0]["status_raw"] == "implemented_pending_data", fix_z_rows[0]

# R10: Strictly even integer Y-ticks in _render_pr_bugs_stacked_svg (never 0, 1, 2, 4, 5)
for peak_bugs, expected_ticks in (
    (3, [0, 1, 2, 3, 4]),
    (4, [0, 2, 4, 6, 8]),
    (5, [0, 2, 4, 6, 8]),
    (9, [0, 3, 6, 9, 12]),
):
    svg_pr = _render_pr_bugs_stacked_svg(
        [{"week": "2026-W46", "week_label": "Nov 10", "total": peak_bugs, "by_repo": {"acme/api": peak_bugs}, "timing_noise_excluded": 0}],
        ["acme/api"],
    )
    yt = [
        int(m.group(1))
        for m in re.finditer(r'text-anchor="end"[^>]*class="plot-tick"[^>]*>(\d+)</text>', svg_pr)
    ]
    assert yt == expected_ticks, f"for peak={peak_bugs} expected even Y-ticks {expected_ticks}, got {yt}"
    diffs = {yt[i + 1] - yt[i] for i in range(len(yt) - 1)}
    assert len(diffs) == 1 and next(iter(diffs)) >= 1, f"uneven Y-ticks for peak={peak_bugs}: {yt}"
PY
then
	ok "Fix Round 1 regression suite passed for all 10 findings (legacy honesty, SVG bounds, pending carry-forward, weekly footer, missing recorded_at, changepoint ordering, even Y-ticks)"
else
	no "Fix Round 1 regression suite"
fi

# ---------------------------------------------------------------------------
# 7. Regression suite for Fix Round 2 (PR #65 Codex P2 findings)
# ---------------------------------------------------------------------------
if python3 -B - "${LIB}" "${TMP}/reg2" "${MULTI_DIR}/agg3.json" <<'PY'
import json
import os
import sys

lib_dir, work, agg3_path = sys.argv[1], sys.argv[2], sys.argv[3]
sys.path.insert(0, lib_dir)
os.makedirs(work, exist_ok=True)

from debrief_audit import audit_report
from debrief_diff import build_snapshot
from debrief_history import build_delta_strip, build_history_model
from debrief_render import render_html
from debrief_render_history import render_delta_strip, render_history_panel
from debrief_reviews import review_escape_stats

# R2-1: Delta Strip honest net window delta (negative, zero, positive) + debrief audit pass + mutant guard
agg_neg = json.load(open(agg3_path, encoding="utf-8"))
agg_neg["diff_from_prev"]["kpi_deltas"]["top_level_sessions"] = {"prev": 40, "curr": 38, "delta": -2, "improved": None}
agg_neg["diff_from_prev"]["kpi_deltas"]["serious_pr_bugs"] = {"prev": 5, "curr": 3, "delta": -2, "improved": True}
ds_neg = build_delta_strip(agg_neg)
assert ds_neg is not None and ds_neg["is_net_window_delta"] is True, ds_neg
assert ds_neg["new_chats"] == -2 and ds_neg["prev_chats"] == 40 and ds_neg["curr_chats"] == 38, ds_neg
assert ds_neg["new_pr_catches"] == -2 and ds_neg["prev_pr_catches"] == 5 and ds_neg["curr_pr_catches"] == 3, ds_neg
ds_neg_html = render_delta_strip(ds_neg)
assert "Chats in window" in ds_neg_html and "-2 net" in ds_neg_html and "40 &rarr; 38 in window" in ds_neg_html, ds_neg_html
assert "Serious PR bugs in window" in ds_neg_html and "5 &rarr; 3 serious P0/P1 in window" in ds_neg_html, ds_neg_html
assert "New chats" not in ds_neg_html and "New PR catches" not in ds_neg_html, ds_neg_html

# Zero net window change (e.g. 1 added + 1 aged out = 0 net)
ds_zero = build_delta_strip({
    "meta": {"top_level_sessions": 40},
    "diff_from_prev": {
        "prev_snapshot_id": "snap-prev",
        "prev_recorded_at": "2026-11-10T10:00:00Z",
        "kpi_deltas": {
            "top_level_sessions": {"prev": 40, "curr": 40, "delta": 0, "improved": None},
            "serious_pr_bugs": {"prev": 3, "curr": 3, "delta": 0, "improved": None},
        },
    },
})
ds_zero_html = render_delta_strip(ds_zero)
assert ds_zero["is_net_window_delta"] is True
assert ">0 net<" in ds_zero_html and "40 &rarr; 40 in window" in ds_zero_html, ds_zero_html

# Full render + debrief audit with negative net turnover passes with 0 findings
hist_neg = build_history_model(agg_neg, snapshots=[])
html_neg = render_html(agg_neg, history=hist_neg)
assert "-2 net" in html_neg and "Chats in window" in html_neg
aud_neg = audit_report(agg_neg, html=html_neg)
assert aud_neg["ok"] is True and aud_neg["checks_failed"] == 0, aud_neg
# Mutant: reverting label to literal 'New chats' MUST fail debrief audit
aud_bad_lbl = audit_report(agg_neg, html=html_neg.replace("Chats in window", "New chats"))
assert not aud_bad_lbl["ok"] and "misleading_delta_strip_window_label" in {f["code"] for f in aud_bad_lbl["findings"]}, aud_bad_lbl

# R2-2: True per-week PR bucketing (debrief_reviews -> build_snapshot -> build_history_model -> render_history_panel)
# Two overlapping 30-day snapshots containing the SAME P1 PR from 2026-W45 MUST count it ONCE in 2026-W45
# (NOT duplicated into 2026-W46!) while strictly excluding CI-timing false alarms.
rev_w45_path = os.path.join(work, "rev-w45.json")
with open(rev_w45_path, "w", encoding="utf-8") as fh:
    json.dump({
        "schema_version": 1,
        "repo": "acme/api",
        "prs": [
            {
                "number": 42,
                "state": "MERGED",
                "merged_at": "2026-11-04T15:00:00Z",  # 2026-W45
                "created_at": "2026-11-03T10:00:00Z",
                "reviews": [{"author": "bot", "state": "COMMENTED", "reviewer_source": "reviewd"}],
                "threads": [
                    {"severity": "P1", "category": "correctness-boundary", "is_timing_noise": False, "reply_count": 1, "is_resolved": True},
                    {"severity": "P1", "category": "runtime-proof-gap", "is_timing_noise": True, "reply_count": 0, "is_resolved": False},
                    {"severity": "P2", "category": "general", "is_timing_noise": False, "reply_count": 0, "is_resolved": False},
                ],
            }
        ],
    }, fh)

rev_s1 = review_escape_stats([rev_w45_path])
assert rev_s1["weekly_serious_by_repo"] == {"2026-W45": {"acme/api": 1}}, rev_s1["weekly_serious_by_repo"]
assert rev_s1["weekly_timing_noise_p1"] == {"2026-W45": 1}, rev_s1["weekly_timing_noise_p1"]

snap_ov1 = build_snapshot(
    {
        "meta": {"top_level_sessions": 10, "scope": {"scope_key": "ov30", "days": 30}},
        "by_harness": {"claude": {"sessions": 10, "errors": 10}},
        "review_escapes": rev_s1,
    },
    snapshot_id="snap-ov-1",
)
snap_ov1["recorded_at"] = "2026-11-10T10:00:00+00:00"  # 2026-W46
snap_ov1["run_fingerprint"] = "ov-fp-1"
assert snap_ov1["review_summary"]["weekly_serious_by_repo"] == {"2026-W45": {"acme/api": 1}}, snap_ov1["review_summary"]

# Snapshot 2 taken 1 week later (2026-W47) with overlapping 30-day window containing the EXACT SAME PR #42 from 2026-W45
snap_ov2 = build_snapshot(
    {
        "meta": {"top_level_sessions": 14, "scope": {"scope_key": "ov30", "days": 30}},
        "by_harness": {"claude": {"sessions": 14, "errors": 7}},
        "review_escapes": rev_s1,
    },
    snapshot_id="snap-ov-2",
)
snap_ov2["recorded_at"] = "2026-11-17T10:00:00+00:00"  # 2026-W47
snap_ov2["run_fingerprint"] = "ov-fp-2"

h_ov = build_history_model({"meta": {"scope": {"scope_key": "ov30", "days": 30}}}, snapshots=[snap_ov1, snap_ov2])
assert h_ov["pr_bugs_mode"] == "event_week", h_ov
assert len(h_ov["weekly_pr_bugs"]) == 1, f"overlapping 30d snapshots duplicated PR across weeks: {h_ov['weekly_pr_bugs']}"
b0 = h_ov["weekly_pr_bugs"][0]
assert b0["week"] == "2026-W45" and b0["total"] == 1 and b0["by_repo"] == {"acme/api": 1} and b0["timing_noise_excluded"] == 1, b0
panel_ov = render_history_panel(h_ov)
assert 'data-pr-bugs-mode="event_week"' in panel_ov, panel_ov
assert "Serious P0/P1 bugs caught after push each week by repository (CI-timing false alarms excluded)" in panel_ov, panel_ov
assert "rolling window totals" not in panel_ov, panel_ov
assert "1 CI-timing/sandbox false alarm excluded" in panel_ov, panel_ov

# Partial boundary week aging out: full-week coverage in snap_a beats partial aged-out coverage in snap_b
snap_cov_a = {
    "snapshot_id": "snap-cov-a",
    "recorded_at": "2026-11-10T10:00:00+00:00",  # window [Oct 11, Nov 10] -> covers 100% of 2026-W43 (Oct 19-25)
    "run_fingerprint": "cov-a",
    "scope": {"scope_key": "cov30", "days": 30},
    "kpis": {"top_level_sessions": 10, "total_errors": 20, "redirect_goal": 5, "review_prs_reviewed": 4, "serious_pr_bugs": 4},
    "review_summary": {
        "prs_reviewed": 4,
        "weekly_serious_by_repo": {"2026-W43": {"acme/api": 3}, "2026-W45": {"acme/api": 1}},
        "weekly_timing_noise_p1": {"2026-W43": 0, "2026-W45": 1},
    },
}
snap_cov_b = {
    "snapshot_id": "snap-cov-b",
    "recorded_at": "2026-11-22T10:00:00+00:00",  # window [Oct 23, Nov 22] -> only covers partial 2026-W43
    "run_fingerprint": "cov-b",
    "scope": {"scope_key": "cov30", "days": 30},
    "kpis": {"top_level_sessions": 12, "total_errors": 12, "redirect_goal": 3, "review_prs_reviewed": 4, "serious_pr_bugs": 4},
    "review_summary": {
        "prs_reviewed": 4,
        "weekly_serious_by_repo": {"2026-W43": {"acme/api": 1}, "2026-W45": {"acme/api": 1}, "2026-W46": {"acme/web": 2}},
        "weekly_timing_noise_p1": {"2026-W43": 0, "2026-W45": 1, "2026-W46": 0},
    },
}
h_cov = build_history_model({"meta": {"scope": {"scope_key": "cov30", "days": 30}}}, snapshots=[snap_cov_a, snap_cov_b])
assert h_cov["pr_bugs_mode"] == "event_week"
cov_by_wk = {b["week"]: b for b in h_cov["weekly_pr_bugs"]}
assert cov_by_wk["2026-W43"]["by_repo"] == {"acme/api": 3, "acme/web": 0}, cov_by_wk
assert cov_by_wk["2026-W45"]["by_repo"] == {"acme/api": 1, "acme/web": 0}, cov_by_wk
assert cov_by_wk["2026-W46"]["by_repo"] == {"acme/api": 0, "acme/web": 2}, cov_by_wk

# R2-3: Snapshot-window fallback when weekly_serious_by_repo is absent (older/synthetic snapshots)
snap_win1 = {
    "snapshot_id": "snap-win-1",
    "recorded_at": "2026-11-10T10:00:00+00:00",
    "run_fingerprint": "win-1",
    "scope": {"scope_key": "win30", "days": 30},
    "kpis": {"top_level_sessions": 10, "total_errors": 20, "redirect_goal": 5, "review_prs_reviewed": 5, "serious_pr_bugs": 4},
    "serious_pr_bugs_by_repo": {"acme/api": 3, "acme/web": 1},
    "review_summary": {"prs_reviewed": 5, "serious_by_repo": {"acme/api": 3, "acme/web": 1}, "timing_noise_p1": 1},
}
snap_win2 = {
    "snapshot_id": "snap-win-2",
    "recorded_at": "2026-11-17T10:00:00+00:00",
    "run_fingerprint": "win-2",
    "scope": {"scope_key": "win30", "days": 30},
    "kpis": {"top_level_sessions": 12, "total_errors": 12, "redirect_goal": 3, "review_prs_reviewed": 5, "serious_pr_bugs": 2},
    "serious_pr_bugs_by_repo": {"acme/api": 2, "acme/web": 0},
    "review_summary": {"prs_reviewed": 5, "serious_by_repo": {"acme/api": 2, "acme/web": 0}, "timing_noise_p1": 0},
}
h_win = build_history_model({"meta": {"scope": {"scope_key": "win30", "days": 30}}}, snapshots=[snap_win1, snap_win2])
assert h_win["pr_bugs_mode"] == "snapshot_window", h_win
assert [(b["week_label"], b["total"]) for b in h_win["weekly_pr_bugs"]] == [("Nov 10", 4), ("Nov 17", 2)], h_win["weekly_pr_bugs"]
panel_win = render_history_panel(h_win)
assert 'data-pr-bugs-mode="snapshot_window"' in panel_win, panel_win
assert "Serious P0/P1 bugs per snapshot window by repository (rolling window totals; CI-timing false alarms excluded)" in panel_win, panel_win
assert "caught after push each week" not in panel_win, panel_win
PY
then
	ok "Fix Round 2 regression suite passed (honest net window deltas + negative turnover, deduplicated per-PR event-week bucketing, snapshot-window fallback copy)"
else
	no "Fix Round 2 regression suite"
fi

# ---------------------------------------------------------------------------
# 8. Regression suite for Issue #66 (live dashboard accuracy fixes #1 & #3)
# ---------------------------------------------------------------------------
if python3 -B - "${LIB}" "${TMP}/reg66" "${MULTI_DIR}/agg3.json" <<'PY'
import json
import os
import sys

lib_dir, work, agg3_path = sys.argv[1], sys.argv[2], sys.argv[3]
sys.path.insert(0, lib_dir)
os.makedirs(work, exist_ok=True)

from debrief_audit import audit_report
from debrief_history import build_history_model
from debrief_render import render_html
from debrief_render_history import render_history_masthead, render_history_panel
from debrief_reviews import review_escape_stats

# 66-1: Legacy pre-v3 start_snap (None) + measured CP2 + measured now_snap
#   - clean_prs_pct measured ONLY on now_snap (79.6% on Dec 3) -> baseline_only, renders "79.6%" + "baseline starts Dec 3, 2026"
#   - skills_self_loaded_pct measured on CP2 & now_snap (100% since Dec 2) -> renders "100% → 100%" + "No change (since Dec 2, 2026)"
agg_live = json.load(open(agg3_path, encoding="utf-8"))
live_scope = agg_live["meta"]["scope"]["scope_key"]
snaps_pre_v3 = [
    {
        "snapshot_id": "snap-20261125-100000",
        "recorded_at": "2026-11-25T10:00:00+00:00",
        "run_fingerprint": "pre-v3-1",
        "scope": {"scope_key": live_scope, "since": "2026-11-03", "days": 30, "all_time": False},
        "kpis": {
            "top_level_sessions": 10,
            "total_sessions": 10,
            "total_errors": 25,
            "redirect_goal": 10,
            "review_prs_reviewed": 5,
            "review_escape_rate_pct": 30.0,
        },
    },
    {
        "snapshot_id": "snap-20261202-100000",
        "recorded_at": "2026-12-02T10:00:00+00:00",
        "run_fingerprint": "v3-2",
        "scope": {"scope_key": live_scope, "since": "2026-11-03", "days": 30, "all_time": False},
        "kpis": {
            "top_level_sessions": 15,
            "total_sessions": 15,
            "total_errors": 22,
            "redirect_goal": 8,
            "skills_self_loaded_pct": 100.0,
        },
    },
    {
        "snapshot_id": "snap-20261203-100000",
        "recorded_at": "2026-12-03T10:00:00+00:00",
        "run_fingerprint": "v3-3",
        "scope": {"scope_key": live_scope, "since": "2026-11-03", "days": 30, "all_time": False},
        "kpis": {
            "top_level_sessions": 20,
            "total_sessions": 20,
            "total_errors": 20,
            "redirect_goal": 5,
            "skills_self_loaded_pct": 100.0,
            "review_prs_reviewed": 475,
            "clean_prs_pct": 79.6,
            "serious_pr_bugs": 97,
        },
        "review_summary": {
            "prs_reviewed": 475,
            "prs_with_serious_escapes": 97,
            "clean_prs_pct": 79.6,
            "real_p0": 5,
            "real_p1": 92,
            "timing_noise_p1": 0,
            "weekly_serious_by_repo": {
                "2026-W36": {"acme/stale-zero": 0},
                "2026-W45": {"acme/api": 0},
                "2026-W46": {"acme/api": 3},
            },
            "weekly_timing_noise_p1": {"2026-W36": 0, "2026-W45": 0, "2026-W46": 0},
        },
    },
]

h_live = build_history_model(agg_live, snapshots=snaps_pre_v3)
traj = h_live["trajectory"]
assert traj["clean_prs_pct"] == {
    "start": None,
    "now": 79.6,
    "delta": None,
    "improved": None,
    "baseline_only": True,
    "baseline_date": "Dec 3, 2026",
}, traj["clean_prs_pct"]
assert traj["skills_self_loaded_pct"] == {
    "start": 100.0,
    "now": 100.0,
    "delta": 0.0,
    "improved": None,
    "since_date": "Dec 2, 2026",
}, traj["skills_self_loaded_pct"]

_, mast_kpi = render_history_masthead(agg_live, h_live)
assert 'data-history-kpi="clean-prs">79.6%<' in mast_kpi, mast_kpi
assert 'data-history-kpi="skills-self-loaded">100% &rarr; 100%<' in mast_kpi, mast_kpi

panel_live = render_history_panel(h_live)
assert ">79.6%<" in panel_live, panel_live
assert "Now 79.6% · baseline starts Dec 3, 2026" in panel_live, panel_live
assert "No PR reviews synced yet" not in panel_live, panel_live
assert ">100% &rarr; 100%<" in panel_live, panel_live
assert "No change (since Dec 2, 2026)" in panel_live, panel_live
assert "Not measured yet" not in panel_live, panel_live

# Non-zero delta measured since CP2 appends "(since Dec 2, 2026)" cleanly
snaps_moved = json.loads(json.dumps(snaps_pre_v3))
snaps_moved[1]["kpis"]["skills_self_loaded_pct"] = 90.0
snaps_moved[2]["kpis"]["skills_self_loaded_pct"] = 95.0
h_moved = build_history_model(agg_live, snapshots=snaps_moved)
panel_moved = render_history_panel(h_moved)
assert ">90% &rarr; 95%<" in panel_moved and "Up 5 points (since Dec 2, 2026)" in panel_moved, panel_moved

# Full HTML render + debrief audit passes (0 findings), and negative mutants catch masthead/Section-01 drift
html_live = render_html(agg_live, history=h_live)
aud_live = audit_report(agg_live, html=html_live)
assert aud_live["ok"] is True and aud_live["checks_failed"] == 0, aud_live

mut_kpi_drift = html_live.replace('data-history-kpi="clean-prs">79.6%<', 'data-history-kpi="clean-prs">—<', 1)
assert mut_kpi_drift != html_live
aud_drift = audit_report(agg_live, html=mut_kpi_drift)
assert not aud_drift["ok"] and "history_kpi_journey_mismatch" in {f["code"] for f in aud_drift["findings"]}, aud_drift

mut_empty_note = html_live.replace("Now 79.6% · baseline starts Dec 3, 2026", "No PR reviews synced yet", 1)
assert mut_empty_note != html_live
aud_empty = audit_report(agg_live, html=mut_empty_note)
assert not aud_empty["ok"] and "history_measured_metric_empty_note" in {f["code"] for f in aud_empty["findings"]}, aud_empty

# Deleting a History masthead KPI or Section 01 journey card must fail audit (never silent all-clear)
import re
mut_drop_kpi = re.sub(r'<dd[^>]*data-history-kpi="clean-prs"[^>]*>.*?</dd>', "", html_live, count=1, flags=re.S)
assert mut_drop_kpi != html_live
aud_drop_kpi = audit_report(agg_live, html=mut_drop_kpi)
assert not aud_drop_kpi["ok"] and "history_kpi_journey_missing" in {f["code"] for f in aud_drop_kpi["findings"]}, aud_drop_kpi

mut_drop_card = re.sub(
    r'<div class="journey-card" data-journey-metric="clean-prs-pct">.*?</div>\s*</div>',
    "",
    html_live,
    count=1,
    flags=re.S,
)
assert mut_drop_card != html_live
aud_drop_card = audit_report(agg_live, html=mut_drop_card)
assert not aud_drop_card["ok"] and "history_kpi_journey_missing" in {f["code"] for f in aud_drop_card["findings"]}, aud_drop_card

# 66-3a: _build_weekly_pr_bugs_from_events drops stale pre-window all-zero week (2026-W36 < 2026-W45)
# while preserving genuine in-window clean 0 week (2026-W45) and excluding acme/stale-zero from legend
assert [b["week"] for b in h_live["weekly_pr_bugs"]] == ["2026-W45", "2026-W46"], h_live["weekly_pr_bugs"]
assert h_live["weekly_pr_bugs"][0]["total"] == 0, h_live["weekly_pr_bugs"][0]
assert h_live["pr_bug_repos"] == ["acme/api"], h_live["pr_bug_repos"]

# Under all_time=True, pre-window weeks are NOT dropped
snaps_all_time = json.loads(json.dumps(snaps_pre_v3))
for _s in snaps_all_time:
    _s["scope"]["all_time"] = True
h_at = build_history_model(agg_live, snapshots=snaps_all_time)
assert [b["week"] for b in h_at["weekly_pr_bugs"]] == ["2026-W36", "2026-W45", "2026-W46"], h_at["weekly_pr_bugs"]

# 66-3b: review_escape_stats bounds weekly_serious_by_repo to >= since ISO week (2026-11-03 -> 2026-W45)
rev_bound_path = os.path.join(work, "rev-bound.json")
with open(rev_bound_path, "w", encoding="utf-8") as fh:
    json.dump({
        "schema_version": 1,
        "repo": "acme/api",
        "prs": [
            {
                "number": 10,
                "state": "OPEN",
                "created_at": "2026-09-01T10:00:00Z",  # 2026-W36 (months before window)
                "updated_at": "2026-11-20T10:00:00Z",  # recently updated so in rolling --days 30 set
                "reviews": [{"author": "human", "state": "APPROVED", "reviewer_source": "human"}],
                "threads": [],
            },
            {
                "number": 11,
                "state": "MERGED",
                "merged_at": "2026-11-04T10:00:00Z",  # 2026-W45 (in-window clean 0-bug week!)
                "created_at": "2026-11-04T09:00:00Z",
                "updated_at": "2026-11-04T10:00:00Z",
                "reviews": [{"author": "human", "state": "APPROVED", "reviewer_source": "human"}],
                "threads": [],
            },
            {
                "number": 12,
                "state": "MERGED",
                "merged_at": "2026-11-11T10:00:00Z",  # 2026-W46 (in-window 2 serious bugs)
                "created_at": "2026-11-11T09:00:00Z",
                "updated_at": "2026-11-11T10:00:00Z",
                "reviews": [{"author": "bot", "state": "COMMENTED", "reviewer_source": "reviewd"}],
                "threads": [
                    {"severity": "P0", "category": "security-bypass", "is_timing_noise": False, "reply_count": 1, "is_resolved": True},
                    {"severity": "P1", "category": "false-green-proof", "is_timing_noise": False, "reply_count": 1, "is_resolved": True},
                ],
            },
        ],
    }, fh)

rev_bounded = review_escape_stats([rev_bound_path], since_str="2026-11-03")
assert "2026-W36" not in rev_bounded["weekly_serious_by_repo"], rev_bounded["weekly_serious_by_repo"]
assert rev_bounded["weekly_serious_by_repo"] == {
    "2026-W45": {"acme/api": 0},
    "2026-W46": {"acme/api": 2},
}, rev_bounded["weekly_serious_by_repo"]
assert "2026-W36" not in rev_bounded["weekly_timing_noise_p1"], rev_bounded["weekly_timing_noise_p1"]

# Without since_str (all-time), 2026-W36 remains included
rev_unbounded = review_escape_stats([rev_bound_path], since_str="")
assert "2026-W36" in rev_unbounded["weekly_serious_by_repo"], rev_unbounded["weekly_serious_by_repo"]

# Per-snapshot min_week pruning (per-snapshot union semantics):
# An older snap0 (since=2026-09-20) with no weekly PR data does not loosen snap1's own
# min_week bound (2026-11-03 -> W45), so W40 on snap1 is pruned; conversely, when snap0
# itself records W40 inside snap0's own window, the union retains W40.
from debrief_history import _build_weekly_pr_bugs_from_events, _snapshot_min_iso_week
assert _snapshot_min_iso_week({"scope": {"days": 30, "all_time": False}, "recorded_at": None}) is None
assert _snapshot_min_iso_week({"scope": {"days": 30, "all_time": False}, "recorded_at": "invalid"}) is None
# Positive days-only fallback test (scope.days without scope.since):
# recorded_at=2026-11-22 - 30d = 2026-10-23 (2026-W43) -> drops W40:0, keeps W45:0
snap_days_only = {
    "snapshot_id": "snap-days-only",
    "recorded_at": "2026-11-22T10:00:00+00:00",
    "scope": {"days": 30, "all_time": False},
    "kpis": {"top_level_sessions": 8, "errors": 2},
    "review_summary": {
        "weekly_serious_by_repo": {
            "2026-W40": {"acme/old-zero": 0},
            "2026-W45": {"acme/api": 0},
        },
        "weekly_timing_noise_p1": {"2026-W40": 0, "2026-W45": 0},
    },
}
assert _snapshot_min_iso_week(snap_days_only) == "2026-W43", _snapshot_min_iso_week(snap_days_only)
pr_bd, pr_rd = _build_weekly_pr_bugs_from_events([snap_days_only])
assert [b["week"] for b in pr_bd] == ["2026-W45"], pr_bd
assert pr_rd == ["acme/api"], pr_rd

snap_older = {
    "snapshot_id": "snap-older-0",
    "recorded_at": "2026-10-20T10:00:00+00:00",
    "scope": {"since": "2026-09-20", "days": 30, "all_time": False},
    "kpis": {"top_level_sessions": 10, "errors": 5},
}
snap_newer = {
    "snapshot_id": "snap-newer-1",
    "recorded_at": "2026-12-03T10:00:00+00:00",
    "scope": {"since": "2026-11-03", "days": 30, "all_time": False},
    "kpis": {"top_level_sessions": 12, "errors": 4},
    "review_summary": {
        "weekly_serious_by_repo": {
            "2026-W36": {"acme/stale-nonzero-pr": 2},
            "2026-W40": {"acme/stale-old-pr": 0},
            "2026-W45": {"acme/api": 0},
            "2026-W46": {"acme/api": 2},
        },
        "weekly_timing_noise_p1": {"2026-W36": 1, "2026-W40": 0, "2026-W45": 0, "2026-W46": 0},
    },
}
pr_b2, pr_r2 = _build_weekly_pr_bugs_from_events([snap_older, snap_newer])
assert [b["week"] for b in pr_b2] == ["2026-W45", "2026-W46"], pr_b2
assert pr_r2 == ["acme/api"], pr_r2

snap_older_with_w40 = dict(
    snap_older,
    review_summary={
        "weekly_serious_by_repo": {"2026-W40": {"acme/in-window-old": 0}},
        "weekly_timing_noise_p1": {"2026-W40": 0},
    },
)
pr_b3, pr_r3 = _build_weekly_pr_bugs_from_events([snap_older_with_w40, snap_newer])
assert [b["week"] for b in pr_b3] == ["2026-W40", "2026-W45", "2026-W46"], pr_b3
assert pr_r3 == ["acme/api", "acme/in-window-old"], pr_r3

# TZ=Asia/Tokyo (UTC+9) must NOT shift Monday YYYY-MM-DD since_str back into previous ISO week
import subprocess
tz_res = subprocess.run(
    [
        sys.executable, "-B", "-c",
        "import sys; sys.path.insert(0, sys.argv[1]); "
        "from debrief_reviews import _iso_week_from_ts; "
        "assert _iso_week_from_ts('2026-11-02') == '2026-W45', _iso_week_from_ts('2026-11-02'); "
        "assert _iso_week_from_ts('2026-11-02T00:00:00') == '2026-W45', _iso_week_from_ts('2026-11-02T00:00:00')",
        lib_dir,
    ],
    env={**os.environ, "TZ": "Asia/Tokyo"},
    capture_output=True,
    text=True,
    check=False,
)
assert tz_res.returncode == 0, f"TZ=Asia/Tokyo ISO week failed: {tz_res.stderr}"
PY
then
	ok "Issue #66 regressions passed (measured pre-v3 baselines + audit guards, and >= since ISO week PR bucketing)"
else
	no "Issue #66 regressions (pre-v3 baselines / >= since ISO week PR bucketing)"
fi

# Verify CLI `debrief aggregate --since 2026-11-03` wires since_str into weekly_serious_by_repo
if (
	AGG_BOUND="${TMP}/reg66/agg-bound.json"
	bash "${DEBRIEF}" aggregate --since 2026-11-03 --cache-dir "${SINGLE_DIR}/cache" --log "${SINGLE_DIR}/hooks.jsonl" \
		--skills-dir "${SINGLE_DIR}/skills" --no-auto-repos --no-github-cache \
		--pr-reviews "${TMP}/reg66/rev-bound.json" --out "${AGG_BOUND}" >/dev/null
	python3 -B - "${AGG_BOUND}" <<'PY'
import json, sys
agg = json.load(open(sys.argv[1], encoding="utf-8"))
wks = agg["review_escapes"]["weekly_serious_by_repo"]
assert "2026-W36" not in wks, wks
assert wks == {"2026-W45": {"acme/api": 0}, "2026-W46": {"acme/api": 2}}, wks
PY
)
then
	ok "debrief aggregate --since bounds weekly_serious_by_repo to >= since ISO week while keeping clean 0-bug weeks"
else
	no "debrief aggregate --since weekly_serious_by_repo bounding"
fi

echo ""
echo "PASS test-debrief-history: ${PASS} passed, ${FAIL} failed"
[ "${FAIL}" -eq 0 ]
