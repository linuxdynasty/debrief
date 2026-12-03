#!/usr/bin/env bash
# scripts/tests/test-debrief-pr-blame.sh — Behavioral regressions for Wave B2:
# 1) WORD_SEV_RE negation & benign compound handling + no hardcoded repo DSN strings
# 2) normalize_pr_node first_review_at extraction + causal blame excluding post-review fix sessions
# 3) Multi-session PR deduplication in by_harness, per_skill, and routing scorecard cells/totals
# 4) Honest n/a vs 0 PR-escape rendering for harnesses with vs without joinable signals
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
LIB="${ROOT}/scripts/lib"

PASS=0
FAIL=0
ok() {
	PASS=$((PASS + 1))
	printf 'ok - %s\n' "$1"
}
no() {
	FAIL=$((FAIL + 1))
	printf 'not ok - %s\n' "$1" >&2
}

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

# 1. WORD_SEV_RE negation, benign compounds, genuine P1s, and no hardcoded eshu DSN string.
if python3 -B - "${LIB}" <<'PYEOF'
import os
import sys

sys.path.insert(0, sys.argv[1])
import debrief_github as gh

# Negated / benign comments MUST NOT classify as P1
for body in [
    "This is not blocking, feel free to merge.",
    "Non-blocking nit: rename helper variable.",
    "High-level question about the module boundary.",
    "Not critical, can follow up later.",
    "This isn't blocking anything in CI.",
    "Not a blocker for this release.",
    "Non-critical cleanup suggestion.",
    "High confidence that this matches the spec.",
    "Not a real blocker for this release.",
    "Not much of a blocker here.",
    "Not really such a blocker in practice.",
    "Not quite blocking, just a note.",
]:
    meta = gh.parse_finding_meta(body, author_login="reviewer")
    assert meta["severity"] != "P1", (body, meta)

# Non-blocking nit still classifies as P3 (not P1) and advisory
nit_meta = gh.parse_finding_meta("Non-blocking nit: rename helper variable.", author_login="reviewer")
assert nit_meta["severity"] == "P3" and nit_meta["is_advisory"] is True, nit_meta

# Curly apostrophe "isn’t blocking" is negated AND advisory
curly_meta = gh.parse_finding_meta("This isn\u2019t blocking anything in CI.", author_login="reviewer")
assert curly_meta["severity"] != "P1" and curly_meta["is_advisory"] is True, curly_meta

# Genuine P1 comments DO classify as P1
for body in [
    "Found a blocking bug in the retry loop.",
    "P1: nil pointer dereference when config is empty.",
    "Critical: drops uncommitted writes on restart.",
    "Blocker: missing auth check on admin endpoint.",
]:
    meta = gh.parse_finding_meta(body, author_login="reviewer")
    assert meta["severity"] == "P1", (body, meta)

# No hardcoded repo-specific eshu string remains in debrief_github.py
with open(gh.__file__, encoding="utf-8") as fh:
    src = fh.read().lower()
assert "eshu" not in src, "hardcoded eshu reference still present in debrief_github.py"

# Generic test_dsn phrase + DEBRIEF_TIMING_NOISE_PHRASES env override work
for dsn_body in [
    "**P1** · runtime-proof-gap\nNeeds POSTGRES_TEST_DSN to run integration test.",
    "**P1** · runtime-proof-gap: skipped because TEST_DSN is unset",
]:
    dsn_meta = gh.parse_finding_meta(dsn_body, author_login="reviewer")
    assert dsn_meta["is_timing_noise"] is True, (dsn_body, dsn_meta)

# Prose P1 mentioning test_dsn must NOT be coerced into runtime-proof-gap timing noise
dsn_prose_meta = gh.parse_finding_meta(
    "Critical: test_dsn is committed in plaintext in CI config",
    author_login="reviewer",
)
assert dsn_prose_meta["severity"] == "P1" and dsn_prose_meta["is_timing_noise"] is False, dsn_prose_meta

os.environ["DEBRIEF_TIMING_NOISE_PHRASES"] = "custom sandbox skip,offline lab"
try:
    env_meta = gh.parse_finding_meta(
        "**P1** · runtime-proof-gap\nSkipped because custom sandbox skip applies.",
        author_login="reviewer",
    )
    assert env_meta["is_timing_noise"] is True, env_meta
finally:
    os.environ.pop("DEBRIEF_TIMING_NOISE_PHRASES", None)

# normalize_pr_node extracts first_review_at:
# (a) Earliest real P0/P1 thread wins over earlier non-P0/P1 review
pr_p1 = gh.normalize_pr_node({
    "number": 40, "state": "OPEN", "headRefName": "feat/t",
    "createdAt": "2026-11-28T09:00:00Z", "updatedAt": "2026-11-28T12:00:00Z",
    "reviews": {"nodes": [
        {"author": {"login": "alice"}, "state": "COMMENTED", "submittedAt": "2026-11-28T09:30:00Z", "body": "Looks good overall"},
        {"author": {"login": "bob"}, "state": "CHANGES_REQUESTED", "submittedAt": "2026-11-28T11:00:00Z", "body": "Found bug"},
    ]},
    "reviewThreads": {"nodes": [
        {"id": "t1", "path": "a.py", "line": 1, "isResolved": False, "isOutdated": False,
         "comments": {"nodes": [{"author": {"login": "bob"}, "createdAt": "2026-11-28T10:30:00Z", "body": "**P1** · concurrency\nRace on map."}]}},
        {"id": "t2", "path": "b.py", "line": 2, "isResolved": False, "isOutdated": False,
         "comments": {"nodes": [{"author": {"login": "bob"}, "createdAt": "2026-11-28T11:15:00Z", "body": "**P1** · security\nMissing check."}]}},
    ]},
}, repo_slug="acme/demo")
assert pr_p1["first_review_at"] == "2026-11-28T10:30:00Z", pr_p1

# (b) Empty-body review submission fallback when no P0/P1 threads exist
pr_empty_rev = gh.normalize_pr_node({
    "number": 41, "state": "OPEN", "headRefName": "feat/t2",
    "createdAt": "2026-11-28T09:00:00Z", "updatedAt": "2026-11-28T12:00:00Z",
    "reviews": {"nodes": [
        {"author": {"login": "alice"}, "state": "CHANGES_REQUESTED", "submittedAt": "2026-11-28T10:05:00Z", "body": ""},
    ]},
    "reviewThreads": {"nodes": [
        {"id": "t3", "path": "a.py", "line": 3, "isResolved": False, "isOutdated": False,
         "comments": {"nodes": [{"author": {"login": "alice"}, "createdAt": "2026-11-28T10:10:00Z", "body": "Medium: missing test."}]}},
    ]},
}, repo_slug="acme/demo")
assert pr_empty_rev["first_review_at"] == "2026-11-28T10:05:00Z", pr_empty_rev

# (c) Thread createdAt fallback when reviews list is empty
pr_thread_only = gh.normalize_pr_node({
    "number": 42, "state": "OPEN", "headRefName": "feat/t3",
    "createdAt": "2026-11-28T09:00:00Z", "updatedAt": "2026-11-28T12:00:00Z",
    "reviews": {"nodes": []},
    "reviewThreads": {"nodes": [
        {"id": "t4", "path": "a.py", "line": 4, "isResolved": False, "isOutdated": False,
         "comments": {"nodes": [{"author": {"login": "alice"}, "createdAt": "2026-11-28T10:20:00Z", "body": "Consider edge case."}]}},
    ]},
}, repo_slug="acme/demo")
assert pr_thread_only["first_review_at"] == "2026-11-28T10:20:00Z", pr_thread_only
PYEOF
then
	ok "WORD_SEV_RE negation/benign filtering, repo-agnostic DSN noise, and first_review_at extraction"
else
	no "WORD_SEV_RE negation/benign filtering, repo-agnostic DSN noise, and first_review_at extraction"
fi

# 2. Causal blame: post-review fix sessions excluded (including all-post-review PRs and legacy fallback).
if python3 -B - "${LIB}" "${WORK}" <<'PYEOF'
import json
import os
import sys

sys.path.insert(0, sys.argv[1])
work = sys.argv[2]

from debrief_github import parse_iso_epoch
from debrief_reviews import review_escape_stats
from debrief_routing_scorecard import compute_routing_scorecard

T_ISO = "2026-11-28T12:00:00Z"
T_EP = parse_iso_epoch(T_ISO)

rev_path = os.path.join(work, "reviews-blame.json")
with open(rev_path, "w", encoding="utf-8") as fh:
    json.dump({
        "repo": "acme/demo",
        "prs": [
            # PR #50: first_review_at = T with 2 real_p1s; Session A (< T) blamed, Session B (> T) excluded!
            {
                "repo": "acme/demo", "number": 50, "state": "MERGED", "branch": "feat/pr-50",
                "first_review_at": T_ISO,
                "created_at": "2026-11-28T10:00:00Z", "updated_at": "2026-11-28T14:00:00Z",
                "commits": ["aaa11111bbbb"],
                "reviews": [{"reviewer_source": "reviewd", "state": "CHANGES_REQUESTED", "submitted_at": T_ISO, "counts": {"P1": 2}}],
                "threads": [
                    {"severity": "P1", "category": "concurrency", "is_timing_noise": False, "is_repeat": False, "is_advisory": False, "reply_count": 1, "is_resolved": True, "created_at": T_ISO},
                    {"severity": "P1", "category": "missing-coverage", "is_timing_noise": False, "is_repeat": False, "is_advisory": False, "reply_count": 1, "is_resolved": True, "created_at": T_ISO},
                ],
            },
            # PR #52: ONLY post-review session exists locally -> PR total keeps real_p1, zero session blame!
            {
                "repo": "acme/demo", "number": 52, "state": "OPEN", "branch": "feat/pr-52",
                "first_review_at": T_ISO,
                "created_at": "2026-11-28T09:00:00Z", "updated_at": "2026-11-28T14:00:00Z",
                "commits": [],
                "reviews": [{"reviewer_source": "human", "state": "CHANGES_REQUESTED", "submitted_at": T_ISO, "counts": {"P1": 1}}],
                "threads": [
                    {"severity": "P1", "category": "security", "is_timing_noise": False, "is_repeat": False, "is_advisory": False, "reply_count": 0, "is_resolved": False, "created_at": T_ISO},
                ],
            },
            # PR #53: legacy snapshot WITHOUT first_review_at / timestamps -> graceful fallback blames matched session
            {
                "repo": "acme/demo", "number": 53, "state": "OPEN", "branch": "feat/pr-53-legacy",
                "created_at": "2026-11-28T09:00:00Z", "updated_at": "2026-11-28T14:00:00Z",
                "commits": [],
                "reviews": [{"reviewer_source": "human", "state": "CHANGES_REQUESTED", "counts": {"P1": 1}}],
                "threads": [
                    {"severity": "P1", "category": "contract-mismatch", "is_timing_noise": False, "is_repeat": False, "is_advisory": False, "reply_count": 0, "is_resolved": False},
                ],
            },
        ],
    }, fh)

metas = {
    "claude__sess-a": {
        "id": "sess-a", "harness": "claude", "project": "/work/demo", "workspaces": ["/work/demo"],
        "branch": "feat/pr-50", "branches": ["feat/pr-50"], "commits": [], "pr_refs": [],
        "first_epoch": T_EP - 3600, "last_epoch": T_EP - 600,
        "primary_model": "claude-sonnet-4-6", "model_tier": "standard", "task_shape": "multi_file_impl",
        "tool_calls": 10, "tools": {"Edit": 5, "Bash": 5}, "errors": {},
        "skill_loads": ["golang-engineering"],
    },
    "codex__sess-b": {
        "id": "sess-b", "harness": "codex", "project": "/work/demo", "workspaces": ["/work/demo"],
        "branch": "feat/pr-50", "branches": ["feat/pr-50"], "commits": [], "pr_refs": [],
        "first_epoch": T_EP + 600, "last_epoch": T_EP + 1800,
        "primary_model": "gpt-5.2-codex", "model_tier": "frontier", "task_shape": "debugging",
        "tool_calls": 8, "tools": {"exec_command": 8}, "errors": {},
        "skill_loads": ["resolve-review-threads"],
    },
    "muse__sess-post-only": {
        "id": "sess-post-only", "harness": "muse", "project": "/work/demo", "workspaces": ["/work/demo"],
        "branch": "feat/pr-52", "branches": ["feat/pr-52"], "commits": [], "pr_refs": [],
        "first_epoch": T_EP + 900, "last_epoch": T_EP + 2400,
        "primary_model": "muse-spark-1.3", "model_tier": "standard", "task_shape": "debugging",
        "tool_calls": 6, "tools": {"bash": 6}, "errors": {},
        "skill_loads": ["resolve-review-threads"],
    },
    "pi__sess-legacy": {
        "id": "sess-legacy", "harness": "pi", "project": "/work/demo", "workspaces": ["/work/demo"],
        "branch": "feat/pr-53-legacy", "branches": ["feat/pr-53-legacy"], "commits": [], "pr_refs": [],
        "first_epoch": T_EP + 1200, "last_epoch": T_EP + 1800,
        "primary_model": "claude-haiku-4-5", "model_tier": "fast", "task_shape": "small_edit_or_format",
        "tool_calls": 4, "tools": {"edit": 4}, "errors": {},
        "skill_loads": ["legacy-skill"],
    },
    # first_epoch == 0 with first_ts-only fallback: post-review session excluded via ISO timestamp
    "opencode__sess-ts-post": {
        "id": "sess-ts-post", "harness": "opencode", "project": "/work/demo", "workspaces": ["/work/demo"],
        "branch": "feat/pr-50", "branches": ["feat/pr-50"], "commits": [], "pr_refs": [],
        "first_epoch": 0, "first_ts": "2026-11-28T12:20:00Z",
        "primary_model": "claude-sonnet-4-6", "model_tier": "standard", "task_shape": "debugging",
        "tool_calls": 5, "tools": {"bash": 5}, "errors": {},
        "skill_loads": ["post-ts-skill"],
    },
    # first_epoch == 0 with first_ts-only fallback: pre-review session blamed via ISO timestamp
    "agy__sess-ts-pre": {
        "id": "sess-ts-pre", "harness": "agy", "project": "/work/demo", "workspaces": ["/work/demo"],
        "branch": "feat/pr-50", "branches": ["feat/pr-50"], "commits": [], "pr_refs": [],
        "first_epoch": 0, "first_ts": "2026-11-28T11:30:00Z",
        "primary_model": "gemini-2.5-pro", "model_tier": "frontier", "task_shape": "multi_file_impl",
        "tool_calls": 5, "tools": {"edit_file": 5}, "errors": {},
        "skill_loads": ["pre-ts-skill"],
    },
}

rev = review_escape_stats([rev_path], metas=metas)
assert rev["real_p1"] == 4, rev  # PR #50 (2) + PR #52 (1) + PR #53 (1)
assert rev["unblamed_escape_prs"] == 1, rev  # PR #52
assert rev["post_review_sessions_excluded"] == 3, rev  # sess-b + sess-post-only + sess-ts-post

# Session A gets blamed for PR #50's 2 real_p1s
ps_a = rev["per_session"]["claude__sess-a"]
assert ps_a["real_p1"] == 2 and ps_a["escaped_p1"] == 2 and ps_a["real_escape_prs"] == 1, ps_a
assert rev["per_skill"]["golang-engineering"]["real_p1"] == 2, rev["per_skill"]

# first_epoch == 0 + first_ts-only fallback: post-review excluded, pre-review blamed
ps_ts_post = rev["per_session"]["opencode__sess-ts-post"]
assert ps_ts_post["real_p1"] == 0 and ps_ts_post["escaped_p1"] == 0 and ps_ts_post["post_review_prs"] == 1, ps_ts_post
assert "post-ts-skill" not in rev["per_skill"], rev["per_skill"]
assert "opencode" not in rev["by_harness"], rev["by_harness"]
ps_ts_pre = rev["per_session"]["agy__sess-ts-pre"]
assert ps_ts_pre["real_p1"] == 2 and ps_ts_pre["escaped_p1"] == 2 and ps_ts_pre["real_escape_prs"] == 1, ps_ts_pre
assert rev["per_skill"]["pre-ts-skill"]["real_p1"] == 2, rev["per_skill"]

# Session B (post-review fixer) and resolve-review-threads get ZERO blame!
ps_b = rev["per_session"]["codex__sess-b"]
assert ps_b["real_p1"] == 0 and ps_b["escaped_p1"] == 0 and ps_b["real_escape_prs"] == 0 and ps_b["pr_escapes"] == [], ps_b
assert ps_b["post_review_prs"] == 1, ps_b
assert "resolve-review-threads" not in rev["per_skill"], rev["per_skill"]
assert "codex" not in rev["by_harness"], rev["by_harness"]

# PR #52 post-only session gets ZERO blame (PR #52 stays in PR totals, marked unblamed)
ps_po = rev["per_session"]["muse__sess-post-only"]
assert ps_po["real_p1"] == 0 and ps_po["escaped_p1"] == 0 and ps_po["real_escape_prs"] == 0, ps_po
assert "muse" not in rev["by_harness"], rev["by_harness"]

# PR #53 without first_review_at falls back cleanly and blames sess-legacy
assert rev["per_session"]["pi__sess-legacy"]["real_p1"] == 1, rev["per_session"]
assert rev["per_skill"]["legacy-skill"]["real_p1"] == 1, rev["per_skill"]

# Scorecard reflects causal blame too: codex & muse cells have 0 escapes, claude has 2
sc = compute_routing_scorecard(metas, review_escapes=rev)
by_h = {r["harness"]: r for r in sc["by_shape_model"]}
assert by_h["claude"]["escaped_p1"] == 2 and by_h["claude"]["review_escapes"] == 1, by_h["claude"]
assert by_h["codex"]["escaped_p1"] == 0 and by_h["codex"]["review_escapes"] == 0, by_h["codex"]
assert by_h["muse"]["escaped_p1"] == 0 and by_h["muse"]["review_escapes"] == 0, by_h["muse"]
assert by_h["pi"]["escaped_p1"] == 1 and by_h["pi"]["review_escapes"] == 1, by_h["pi"]
PYEOF
then
	ok "causal blame excludes post-review fix sessions (mixed, post-only, and legacy fallback)"
else
	no "causal blame excludes post-review fix sessions (mixed, post-only, and legacy fallback)"
fi

# 3. Multi-session PR deduplication across by_harness, per_skill, and routing scorecard cells & totals.
if python3 -B - "${LIB}" "${WORK}" <<'PYEOF'
import json
import os
import sys

sys.path.insert(0, sys.argv[1])
work = sys.argv[2]

from debrief_github import parse_iso_epoch
from debrief_reviews import review_escape_stats
from debrief_routing_scorecard import compute_routing_scorecard

T_ISO = "2026-11-28T15:00:00Z"
T_EP = parse_iso_epoch(T_ISO)

rev_path = os.path.join(work, "reviews-dedup.json")
with open(rev_path, "w", encoding="utf-8") as fh:
    json.dump({
        "repo": "acme/demo",
        "prs": [
            {
                "repo": "acme/demo", "number": 51, "state": "OPEN", "branch": "feat/multi-sess-51",
                "first_review_at": T_ISO,
                "created_at": "2026-11-28T10:00:00Z", "updated_at": "2026-11-28T16:00:00Z",
                "commits": ["deadbeef1111"],
                "reviews": [{"reviewer_source": "reviewd", "state": "CHANGES_REQUESTED", "submitted_at": T_ISO, "counts": {"P0": 1, "P1": 2}}],
                "threads": [
                    {"severity": "P0", "category": "security", "is_timing_noise": False, "is_repeat": False, "is_advisory": False, "reply_count": 0, "is_resolved": False, "created_at": T_ISO},
                    {"severity": "P1", "category": "concurrency", "is_timing_noise": False, "is_repeat": False, "is_advisory": False, "reply_count": 0, "is_resolved": False, "created_at": T_ISO},
                    {"severity": "P1", "category": "missing-coverage", "is_timing_noise": False, "is_repeat": False, "is_advisory": False, "reply_count": 0, "is_resolved": False, "created_at": T_ISO},
                ],
            },
        ],
    }, fh)

metas = {}
for i in range(3):
    metas[f"claude__ms-{i}"] = {
        "id": f"ms-{i}", "harness": "claude", "project": "/work/demo", "workspaces": ["/work/demo"],
        "branch": "feat/multi-sess-51", "branches": ["feat/multi-sess-51"],
        "commits": ["deadbeef1111"], "pr_refs": [{"repo": "acme/demo", "number": 51}],
        "first_epoch": T_EP - 3600 + i * 300, "last_epoch": T_EP - 300,
        "primary_model": "claude-haiku-4-5", "model_tier": "fast", "task_shape": "multi_file_impl",
        "tool_calls": 10, "tools": {"Edit": 6, "Bash": 4}, "errors": {},
        "skill_loads": ["golang-engineering"],
    }

rev = review_escape_stats([rev_path], metas=metas)
# by_harness and per_skill MUST report escaped_p1 == 2 (and p0 == 1), NOT 6 (or 3)!
assert rev["by_harness"]["claude"]["real_p1"] == 2 and rev["by_harness"]["claude"]["escaped_p1"] == 2, rev["by_harness"]
assert rev["by_harness"]["claude"]["real_p0"] == 1 and rev["by_harness"]["claude"]["escaped_p0"] == 1, rev["by_harness"]
assert rev["by_harness"]["claude"]["prs"] == 1 and rev["by_harness"]["claude"]["real_escape_prs"] == 1, rev["by_harness"]
assert rev["per_skill"]["golang-engineering"]["real_p1"] == 2 and rev["per_skill"]["golang-engineering"]["escaped_p1"] == 2, rev["per_skill"]
assert rev["per_skill"]["golang-engineering"]["real_p0"] == 1 and rev["per_skill"]["golang-engineering"]["escaped_p0"] == 1, rev["per_skill"]
assert rev["per_skill"]["golang-engineering"]["prs"] == 1, rev["per_skill"]

# Each blamed session records canonical pr_escapes with acme/demo#51
for i in range(3):
    ps = rev["per_session"][f"claude__ms-{i}"]
    assert ps["escaped_pr_keys"] == ["acme/demo#51"], ps
    assert len(ps["pr_escapes"]) == 1, ps
    pe0 = ps["pr_escapes"][0]
    assert {k: pe0[k] for k in ("pr_key", "p0", "p1", "p2", "has_escape")} == {"pr_key": "acme/demo#51", "p0": 1, "p1": 2, "p2": 0, "has_escape": True}, ps
    assert pe0.get("cats") == {"security": 1, "concurrency": 1, "missing-coverage": 1}, ps

# Routing scorecard deduplicates across all 3 sessions in the same cell AND overall totals!
sc = compute_routing_scorecard(metas, review_escapes=rev)
assert len(sc["by_shape_model"]) == 1, sc["by_shape_model"]
cell = sc["by_shape_model"][0]
assert cell["sessions"] == 3, cell
assert cell["escaped_p1"] == 2, cell
assert cell["escaped_p0"] == 1, cell
assert cell["review_escapes"] == 1, cell
assert sc["escaped_p1"] == 2 and sc["escaped_p0"] == 1 and sc["review_escapes"] == 1, sc
assert sc["by_role_model"][0]["escaped_p1"] == 2 and sc["by_role_model"][0]["escaped_p0"] == 1, sc["by_role_model"]
assert sc["pr_join_coverage_by_harness"]["claude"]["joined_prs"] == 1, sc["pr_join_coverage_by_harness"]
assert sc["pr_join_coverage_by_harness"]["claude"]["escaped_p1"] == 2, sc["pr_join_coverage_by_harness"]

# Cross-cell PR deduplication: 2 cells in claude share PR #51 -> totals & harness coverage stay 1 PR / 2 P1s (not 2 / 4)!
cross_metas = dict(metas)
cross_metas["claude__ms-other-cell"] = {
    "id": "ms-other-cell", "harness": "claude", "project": "/work/demo", "workspaces": ["/work/demo"],
    "branch": "feat/multi-sess-51", "branches": ["feat/multi-sess-51"],
    "commits": ["deadbeef1111"], "pr_refs": [{"repo": "acme/demo", "number": 51}],
    "first_epoch": T_EP - 1200, "last_epoch": T_EP - 600,
    "primary_model": "claude-sonnet-4-6", "model_tier": "standard", "task_shape": "debugging",
    "tool_calls": 8, "tools": {"Bash": 8}, "errors": {},
    "skill_loads": ["golang-engineering"],
}
rev_cross = review_escape_stats([rev_path], metas=cross_metas)
sc_cross = compute_routing_scorecard(cross_metas, review_escapes=rev_cross)
assert len(sc_cross["by_shape_model"]) == 2, sc_cross["by_shape_model"]
for crow in sc_cross["by_shape_model"]:
    assert crow["escaped_p1"] == 2 and crow["escaped_p0"] == 1 and crow["review_escapes"] == 1, crow
assert sc_cross["escaped_p1"] == 2 and sc_cross["escaped_p0"] == 1 and sc_cross["review_escapes"] == 1, sc_cross
assert sc_cross["pr_join_coverage_by_harness"]["claude"]["joined_prs"] == 1, sc_cross["pr_join_coverage_by_harness"]
assert sc_cross["pr_join_coverage_by_harness"]["claude"]["escaped_p1"] == 2, sc_cross["pr_join_coverage_by_harness"]

# Boolean value in legacy per_session dict must NOT be treated as int escape count
sc_bool = compute_routing_scorecard(metas, review_escapes={"per_session": {"claude__ms-0": True}})
assert sc_bool["escaped_p1"] == 0 and sc_bool["review_escapes"] == 0, sc_bool

# Legacy synthetic review_escapes dict (without pr_escapes) still falls back gracefully
legacy_rev = {
    "per_session": {
        "claude__ms-0": {"prs": 1, "real_escape_prs": 1, "real_p1": 1, "real_p2": 0},
        "claude__ms-1": {"prs": 1, "real_escape_prs": 1, "real_p1": 2, "real_p2": 0},
    }
}
sc_leg = compute_routing_scorecard(metas, review_escapes=legacy_rev)
assert sc_leg["by_shape_model"][0]["escaped_p1"] == 3 and sc_leg["escaped_p1"] == 3, sc_leg
PYEOF
then
	ok "multi-session PR deduplication in by_harness, per_skill, and routing scorecard cells & totals"
else
	no "multi-session PR deduplication in by_harness, per_skill, and routing scorecard cells & totals"
fi

# 4. Honest n/a vs 0 for unjoinable vs joinable harnesses in reviews, scorecard, and HTML rendering.
if python3 -B - "${LIB}" "${WORK}" <<'PYEOF'
import json
import os
import re
import sys

sys.path.insert(0, sys.argv[1])
work = sys.argv[2]

from debrief_render_routing import render_model_routing_card
from debrief_reviews import review_escape_stats
from debrief_routing_scorecard import compute_routing_scorecard

rev_path = os.path.join(work, "reviews-cov.json")
with open(rev_path, "w", encoding="utf-8") as fh:
    json.dump({
        "repo": "acme/demo",
        "prs": [
            {
                "repo": "acme/demo", "number": 60, "state": "OPEN", "branch": "feat/unrelated-pr",
                "created_at": "2026-11-28T10:00:00Z", "updated_at": "2026-11-28T11:00:00Z",
                "commits": [],
                "reviews": [{"reviewer_source": "human", "state": "CHANGES_REQUESTED", "counts": {"P1": 1}}],
                "threads": [
                    {"severity": "P1", "category": "bug", "is_timing_noise": False, "is_repeat": False, "is_advisory": False, "reply_count": 0, "is_resolved": False},
                ],
            },
        ],
    }, fh)

metas = {
    # Harness 1 (cursor): ZERO branch/branches/commits/pr_refs -> unavailable (must show n/a, NOT 0!)
    "cursor__cur-1": {
        "id": "cur-1", "harness": "cursor", "project": "/work/demo", "workspaces": ["/work/demo"],
        "branch": "", "branches": [], "commits": [], "pr_refs": [],
        "primary_model": "claude-sonnet-4-6", "model_tier": "standard", "task_shape": "multi_file_impl",
        "tool_calls": 6, "tools": {"edit": 6}, "errors": {},
    },
    # Harness 2 (claude): HAS joinable branch signal, 0 escapes -> available (must show 0, NOT n/a!)
    "claude__cl-1": {
        "id": "cl-1", "harness": "claude", "project": "/work/demo", "workspaces": ["/work/demo"],
        "branch": "feat/clean-branch", "branches": ["feat/clean-branch"], "commits": [], "pr_refs": [],
        "primary_model": "claude-sonnet-4-6", "model_tier": "standard", "task_shape": "multi_file_impl",
        "tool_calls": 6, "tools": {"Edit": 6}, "errors": {},
    },
}

rev = review_escape_stats([rev_path], metas=metas)
cov = rev["harness_join_coverage"]
assert cov["cursor"]["pr_join_coverage"] == "unavailable" and cov["cursor"]["escaped_p1"] is None, cov
assert cov["claude"]["pr_join_coverage"] == "available" and cov["claude"]["escaped_p1"] == 0, cov

sc = compute_routing_scorecard(metas, review_escapes=rev)
rows_by_h = {r["harness"]: r for r in sc["by_shape_model"]}
assert rows_by_h["cursor"]["pr_join_coverage"] == "unavailable", rows_by_h["cursor"]
assert rows_by_h["cursor"]["escaped_p1"] is None and rows_by_h["cursor"]["review_escapes"] is None, rows_by_h["cursor"]
assert rows_by_h["claude"]["pr_join_coverage"] == "available", rows_by_h["claude"]
assert rows_by_h["claude"]["escaped_p1"] == 0 and rows_by_h["claude"]["review_escapes"] == 0, rows_by_h["claude"]

html = render_model_routing_card({"model_routing": sc})
m_cur = re.search(r"<tr><td>Multi-File Impl</td><td><code>cursor</code></td>.*?</tr>", html)
m_cl = re.search(r"<tr><td>Multi-File Impl</td><td><code>claude</code></td>.*?</tr>", html)
assert m_cur and m_cl, html
# Cursor row must render n/a in Review Escapes column (not 0); Claude row must render 0 (not n/a)
assert ">n/a<" in m_cur.group(0), m_cur.group(0)
assert ">n/a<" not in m_cl.group(0) and '<td class="num">0</td><td class="num">—</td>' in m_cl.group(0), m_cl.group(0)

# Recommendations for an unavailable harness (n >= 5 facets):
# - ESCALATE on fast/standard does not crash or fire from None review_escapes
# - DOWNGRADE on small_edit_or_format is BLOCKED without PR join coverage
# - DOWNGRADE on lookup_read_only IS emitted with "PR escapes n/a" (NEVER "0 escapes")
unavail_metas = {}
unavail_facets = {}
for i in range(5):
    k_fast = f"cursor__fast-{i}"
    unavail_metas[k_fast] = {
        "id": f"fast-{i}", "harness": "cursor", "project": "/work/demo", "workspaces": ["/work/demo"],
        "branch": "", "branches": [], "commits": [], "pr_refs": [],
        "primary_model": "claude-haiku-4-5", "model_tier": "fast", "task_shape": "multi_file_impl",
        "tool_calls": 10, "tools": {"edit": 10}, "errors": {},
    }
    unavail_facets[k_fast] = {"outcome": "fully_achieved"}

    k_edit = f"cursor__edit-{i}"
    unavail_metas[k_edit] = {
        "id": f"edit-{i}", "harness": "cursor", "project": "/work/demo", "workspaces": ["/work/demo"],
        "branch": "", "branches": [], "commits": [], "pr_refs": [],
        "primary_model": "claude-opus-4-6", "model_tier": "frontier", "task_shape": "small_edit_or_format",
        "tool_calls": 6, "tools": {"edit": 6}, "errors": {},
    }
    unavail_facets[k_edit] = {"outcome": "fully_achieved"}

    k_ro = f"cursor__ro-{i}"
    unavail_metas[k_ro] = {
        "id": f"ro-{i}", "harness": "cursor", "project": "/work/demo", "workspaces": ["/work/demo"],
        "branch": "", "branches": [], "commits": [], "pr_refs": [],
        "primary_model": "claude-opus-4-6", "model_tier": "frontier", "task_shape": "lookup_read_only",
        "tool_calls": 6, "tools": {"read": 6}, "errors": {},
    }
    unavail_facets[k_ro] = {"outcome": "fully_achieved"}

rev_unavail = review_escape_stats([rev_path], metas=unavail_metas)
sc_unavail = compute_routing_scorecard(unavail_metas, facets=unavail_facets, review_escapes=rev_unavail)
assert sc_unavail["pr_join_coverage_by_harness"]["cursor"]["pr_join_coverage"] == "unavailable", sc_unavail["pr_join_coverage_by_harness"]
recs = sc_unavail["recommendations"]
assert not any(r["action"] == "ESCALATE" for r in recs), recs
assert not any(r["action"] == "DOWNGRADE" and r["task_shape"] == "small_edit_or_format" for r in recs), recs
ro_recs = [r for r in recs if r["action"] == "DOWNGRADE" and r["task_shape"] == "lookup_read_only"]
assert len(ro_recs) == 1, recs
assert "PR escapes n/a" in ro_recs[0]["reason"], ro_recs[0]
assert "0 escapes" not in ro_recs[0]["reason"], ro_recs[0]
PYEOF
then
	ok "unjoinable harness renders n/a while joinable harness with 0 escapes renders 0"
else
	no "unjoinable harness renders n/a while joinable harness with 0 escapes renders 0"
fi

echo "PASS test-debrief-pr-blame: ${PASS} checks green, ${FAIL} failed"
[ "${FAIL}" -eq 0 ]
