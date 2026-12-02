#!/usr/bin/env bash
# scripts/tests/test-debrief-routing-audit.sh — Behavioral suite for Model Routing Audit:
# 1) Multi-signal git/PR ref extraction & repo-scoped PR-to-session joins
# 2) Concrete verification check failures, same-tier retry loops, and File Not Found noise filtering
# 3) `debrief sample-routing` stratified sampler + `--routing-evals` shadow-rerun silent-miss audit
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
LIB="${ROOT}/scripts/lib"
DEBRIEF="${ROOT}/scripts/debrief.sh"
BIN="${ROOT}/bin/debrief.mjs"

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

# 0. Fresh-interpreter import check (zero circular imports).
if python3 -B -c "import sys; sys.path.insert(0, sys.argv[1]); import debrief_routing_audit, debrief_routing, debrief_routing_scorecard, debrief_reviews; assert callable(debrief_routing_audit.extract_git_pr_refs) and callable(debrief_routing_audit.classify_check_commands) and callable(debrief_routing_audit.sample_clean_cheap_sessions) and callable(debrief_routing_audit.load_routing_evals)" "${LIB}"; then
	ok "fresh-interpreter imports of debrief_routing_audit and dependents succeed"
else
	no "fresh-interpreter imports of debrief_routing_audit and dependents succeed"
fi

# 1. Multi-signal git/PR ref extraction + PR-to-session joins + scorecard propagation.
if python3 -B - "${LIB}" "${WORK}" <<'PYEOF'
import json
import os
import sys

sys.path.insert(0, sys.argv[1])
work = sys.argv[2]

import debrief_extract_agy as ex_agy
import debrief_extract_claude as ex_claude
import debrief_extract_muse as ex_muse
from debrief_reviews import review_escape_stats
from debrief_routing import compute_routing_scorecard
from debrief_routing_audit import extract_git_pr_refs, sample_clean_cheap_sessions

# 1a. Unit tests for extract_git_pr_refs (positive + negative)
refs = extract_git_pr_refs(
    commands=[
        "git checkout -b feat/one",
        "git switch -c feat/two",
        "git worktree add ../wt-3 -b feat/wt-three",
        "git push -u origin HEAD:feat/pushed-head",
        "git push origin feat/pushed-direct",
        "gh pr create --title 'x' --head feat/gh-head --body 'see details'",
        "gh pr merge 42 --squash",
        "gh pr checks -R acme/demo 55",
        "gh pr edit --repo=acme/demo 66 --title 'fix'",
        "gh pr view 77",
        "gh pr review --approve 88",
        "gh pr comment --body 'ignore 999' 99",
        "gh pr ready 101",
        "open https://github.com/acme/demo/pull/123",
        # Negatives that must be excluded:
        "git checkout -b main",
        "git switch -c master",
        "git checkout -b -badflag",
        "git push origin HEAD",
        "git push origin main",
        "git push --delete origin feat/deleted-branch",
        "git push -fd origin feat/short-deleted",
        "git push origin :feat/colon-deleted",
        "gh pr list --limit 20",
        "gh issue view 404",
        "gh pr view feat/not-an-integer",
    ],
    base_branch="feat/base-br",
    base_commit="ABCDEF1234567890",
)
assert refs["branches"] == [
    "feat/base-br",
    "feat/gh-head",
    "feat/one",
    "feat/pushed-direct",
    "feat/pushed-head",
    "feat/two",
    "feat/wt-three",
], refs["branches"]
assert refs["commits"] == ["abcdef123456"], refs["commits"]
pr_pairs = {(r["repo"], r["number"]) for r in refs["pr_refs"]}
assert pr_pairs == {
    ("", 42), ("", 77), ("", 88), ("", 99), ("", 101),
    ("acme/demo", 55), ("acme/demo", 66), ("acme/demo", 123),
}, refs["pr_refs"]
assert not any(r["number"] in (20, 404, 999) for r in refs["pr_refs"]), refs["pr_refs"]

# 1a-ii. Regression tests: subcommand-aware gh short flags + -R host-prefix/unparseable handling + foreign --head
for cmd, expected_prs in [
    ("gh pr merge -m 42", [{"repo": "", "number": 42}]),
    ("gh pr merge -r 42", [{"repo": "", "number": 42}]),
    ("gh pr review -a 88", [{"repo": "", "number": 88}]),
    ("gh pr review -r 88", [{"repo": "", "number": 88}]),
    ("gh pr checks -R github.com/acme/other 55", [{"repo": "acme/other", "number": 55}]),
    ('gh pr view -R "$OTHER_REPO" 77', []),
    ("gh pr view -R ghe.internal/acme/other 77", []),
    ("gh pr merge 42 -R ghe.internal/acme/other", []),
]:
    got = extract_git_pr_refs(commands=[cmd])
    assert got["pr_refs"] == expected_prs, (cmd, got)

for cmd in [
    'gh pr create -R "$OTHER_REPO" --head feat/bad-repo-head --title x --body y',
    "gh pr create --head feat/foreign-repo-head -R acme/other --title x --body y",
    "gh pr create --head feat/ghe-head -R ghe.internal/acme/other --title x --body y",
    "git push -df origin feat/also-deleted",
]:
    got = extract_git_pr_refs(commands=[cmd])
    assert got["branches"] == [], (cmd, got)

# 1b. End-to-end extractors (agy, claude, muse with empty top-level branch) -> review_escape_stats join
# Agy session (empty branch) creates worktree + pushes branch + merges PR #201 (multi-signal: must NOT double count!)
agy_p = os.path.join(work, "agy-pr", ".system_generated", "logs", "transcript.jsonl")
os.makedirs(os.path.dirname(agy_p), exist_ok=True)
with open(agy_p, "w", encoding="utf-8") as fh:
    for rec in [
        {"type": "USER_INPUT", "created_at": "2026-11-28T10:00:00Z", "text": "Implement feature and merge PR"},
        {"type": "PLANNER_RESPONSE", "created_at": "2026-11-28T10:00:05Z", "model": "gemini-2.5-flash", "input_tokens": 500, "output_tokens": 100,
         "tool_calls": [
             {"name": "run_command", "args": {"CommandLine": '"git worktree add ../wt-a -b feat/agy-join && git push -u origin feat/agy-join"'}},
             {"name": "run_command", "args": {"CommandLine": '"gh pr merge 201 --squash"'}},
             {"name": "run_command", "args": {"CommandLine": '"echo https://github.com/acme/demo/pull/201"'}},
         ]},
        {"type": "GENERIC", "created_at": "2026-11-28T10:00:06Z", "status": "OK"},
        {"type": "GENERIC", "created_at": "2026-11-28T10:00:07Z", "status": "OK"},
        {"type": "GENERIC", "created_at": "2026-11-28T10:00:08Z", "status": "OK"},
    ]:
        fh.write(json.dumps(rec) + "\n")
agy_m, _ = ex_agy.extract_session(agy_p, mtime=1764320000.0)
agy_m["project"] = "/work/demo"
agy_m["workspaces"] = ["/work/demo"]
assert agy_m["branch"] == "", agy_m["branch"]
assert "feat/agy-join" in agy_m["branches"], agy_m["branches"]
assert any(r["number"] == 201 for r in agy_m["pr_refs"]), agy_m["pr_refs"]

# Claude session (empty gitBranch) creates PR with --head and checks URL for PR #202
cl_p = os.path.join(work, "claude-pr.jsonl")
with open(cl_p, "w", encoding="utf-8") as fh:
    for rec in [
        {"type": "user", "timestamp": "2026-11-28T10:00:00Z", "message": {"content": "Open PR for fix"}},
        {"type": "assistant", "timestamp": "2026-11-28T10:00:05Z", "message": {
            "id": "m1", "model": "claude-haiku-4-5", "usage": {"input_tokens": 300, "output_tokens": 60},
            "content": [
                {"type": "tool_use", "id": "b1", "name": "Bash", "input": {"command": "gh pr create --head feat/claude-pr-head --title x --body y"}},
                {"type": "tool_use", "id": "b2", "name": "Bash", "input": {"command": "gh pr checks https://github.com/acme/demo/pull/202"}},
            ],
        }},
    ]:
        fh.write(json.dumps(rec) + "\n")
cl_m, _ = ex_claude.extract_session(cl_p, mtime=1764320000.0)
cl_m["project"] = "/work/demo"
assert "feat/claude-pr-head" in cl_m["branches"], cl_m["branches"]
assert {"repo": "acme/demo", "number": 202} in cl_m["pr_refs"], cl_m["pr_refs"]

# Muse session (empty branch) pushes branch for PR #203 + another Muse session in WRONG repo runs gh pr merge 201
muse_ok_p = os.path.join(work, "muse-ok", "session.jsonl")
os.makedirs(os.path.dirname(muse_ok_p), exist_ok=True)
with open(muse_ok_p, "w", encoding="utf-8") as fh:
    for rec in [
        {"recorded_at": "2026-11-28T10:00:00Z", "stream": {"id": "m-ok"}, "payload_type": "runtime.session.metadata", "payload": {"record": {"workspace_root": "/work/demo"}}},
        {"recorded_at": "2026-11-28T10:00:01Z", "stream": {"id": "m-ok"}, "payload_type": "run.model.configured", "payload": {"record": {"model_id": "muse-ember-1.0"}}},
        {"recorded_at": "2026-11-28T10:00:02Z", "stream": {"id": "m-ok"}, "payload_type": "runtime.session", "payload": {"event": {"kind": "assistant_tool_calls_committed", "tool_calls": [{"call_id": "c1", "name": "bash", "args": {"command": "git push origin feat/muse-push && gh pr view 203"}}]}}},
        {"recorded_at": "2026-11-28T10:00:03Z", "stream": {"id": "m-ok"}, "payload_type": "tool_batch.effect.started", "payload": {"record": {"call_id": "c1", "tool_name": "bash"}}},
        {"recorded_at": "2026-11-28T10:00:04Z", "stream": {"id": "m-ok"}, "payload_type": "tool_batch.effect.terminal", "payload": {"record": {"call_id": "c1", "outcome": {"kind": "completed"}}}},
    ]:
        fh.write(json.dumps(rec) + "\n")
muse_ok_m, _ = ex_muse.extract_session(muse_ok_p, mtime=1764320000.0)
assert "feat/muse-push" in muse_ok_m["branches"] and {"repo": "", "number": 203} in muse_ok_m["pr_refs"], muse_ok_m

# Negative session in OTHER repo with bare `gh pr merge 201` and `main` branch -> MUST NOT join acme/demo #201!
other_m = {
    "id": "wrong-repo-sess", "harness": "codex", "project": "/work/other-app",
    "workspaces": ["/work/other-app"], "branch": "main", "branches": [],
    "pr_refs": [{"repo": "", "number": 201}], "commits": [],
    "primary_model": "gpt-5-mini", "model_tier": "fast", "task_shape": "small_edit_or_format",
    "tool_calls": 4, "tools": {"exec_command": 4}, "errors": {},
}

rev_file = os.path.join(work, "reviews.json")
with open(rev_file, "w", encoding="utf-8") as fh:
    json.dump({
        "repo": "acme/demo",
        "prs": [
            {
                "repo": "acme/demo", "number": 201, "state": "MERGED", "branch": "feat/agy-join",
                "commits": ["1111222233334444"], "created_at": "2026-11-28T10:00:00Z", "updated_at": "2026-11-28T10:05:00Z",
                "reviews": [{"reviewer_source": "human", "state": "CHANGES_REQUESTED", "counts": {"P1": 1}}],
                "threads": [{"severity": "P1", "category": "missing-proof", "is_timing_noise": False, "is_repeat": False, "is_advisory": False, "reply_count": 0, "is_resolved": True}],
            },
            {
                "repo": "acme/demo", "number": 202, "state": "OPEN", "branch": "feat/claude-pr-head",
                "commits": ["2222333344445555"], "created_at": "2026-11-28T10:00:00Z", "updated_at": "2026-11-28T10:05:00Z",
                "reviews": [{"reviewer_source": "human", "state": "CHANGES_REQUESTED", "counts": {"P1": 1}}],
                "threads": [{"severity": "P1", "category": "contract-mismatch", "is_timing_noise": False, "is_repeat": False, "is_advisory": False, "reply_count": 0, "is_resolved": False}],
            },
            {
                "repo": "acme/demo", "number": 203, "state": "OPEN", "branch": "feat/unrelated-br",
                "commits": ["3333444455556666"], "created_at": "2026-11-28T10:00:00Z", "updated_at": "2026-11-28T10:05:00Z",
                "reviews": [{"reviewer_source": "human", "state": "CHANGES_REQUESTED", "counts": {"P1": 1}}],
                "threads": [{"severity": "P1", "category": "missing-coverage", "is_timing_noise": False, "is_repeat": False, "is_advisory": False, "reply_count": 0, "is_resolved": False}],
            },
        ],
    }, fh)

metas = {
    f"agy__{agy_m['id']}": agy_m,
    f"claude__{cl_m['id']}": cl_m,
    f"muse__{muse_ok_m['id']}": muse_ok_m,
    "codex__wrong-repo-sess": other_m,
}
rev = review_escape_stats([rev_file], metas=metas)
assert rev["joined_prs"] == 3 and rev["unjoined_prs"] == 0, rev
# Zero double-counting on agy session (matched by BOTH branch AND repo-qualified PR URL AND bare PR 201!)
agy_ps = rev["per_session"][f"agy__{agy_m['id']}"]
assert agy_ps["prs"] == 1 and agy_ps["real_escape_prs"] == 1 and agy_ps["real_p1"] == 1, agy_ps
assert rev["by_harness"]["agy"]["prs"] == 1, rev["by_harness"]
assert "codex" not in rev["by_harness"] and "codex__wrong-repo-sess" not in rev["per_session"], rev

# 1b-ii. Regression tests: bare PR join requires project/workspace, and root repo_hint propagates to pre-normalized PRs
rev_hint_file = os.path.join(work, "reviews-root-hint.json")
with open(rev_hint_file, "w", encoding="utf-8") as fh:
    json.dump({
        "repo": "acme/demo",
        "prs": [{
            "number": 12, "state": "OPEN", "branch": "feat/no-pr-repo-key", "commits": [],
            "created_at": "2026-11-28T10:00:00Z", "updated_at": "2026-11-28T10:05:00Z",
            "reviews": [{"reviewer_source": "human", "state": "CHANGES_REQUESTED", "counts": {"P1": 1}}],
            "threads": [{"severity": "P1", "category": "bug", "is_timing_noise": False, "is_repeat": False, "is_advisory": False, "reply_count": 0, "is_resolved": False}],
        }],
    }, fh)
hint_metas = {
    # (a) Project-less session with bare #12 MUST NOT join acme/demo#12
    "claude__no-project": {
        "id": "no-project", "harness": "claude", "project": "", "workspaces": [],
        "branch": "", "branches": [], "pr_refs": [{"repo": "", "number": 12}], "commits": [],
    },
    # (b) Foreign repo explicit ref other/repo#12 MUST NOT join acme/demo#12
    "codex__other-explicit": {
        "id": "other-explicit", "harness": "codex", "project": "/work/other", "workspaces": ["/work/other"],
        "branch": "", "branches": [], "pr_refs": [{"repo": "other/repo", "number": 12}], "commits": [],
    },
    # (b) Foreign repo bare #12 MUST NOT join acme/demo#12
    "muse__other-bare": {
        "id": "other-bare", "harness": "muse", "project": "/work/other", "workspaces": ["/work/other"],
        "branch": "", "branches": [], "pr_refs": [{"repo": "", "number": 12}], "commits": [],
    },
    # (b) Repo-qualified acme/demo#12 MUST join via propagated root repo_hint
    "agy__demo-explicit": {
        "id": "demo-explicit", "harness": "agy", "project": "", "workspaces": [],
        "branch": "", "branches": [], "pr_refs": [{"repo": "acme/demo", "number": 12}], "commits": [],
    },
    # (b) Matching-project bare #12 MUST join via propagated root repo_hint
    "pi__demo-bare": {
        "id": "demo-bare", "harness": "pi", "project": "/work/demo", "workspaces": ["/work/demo"],
        "branch": "", "branches": [], "pr_refs": [{"repo": "", "number": 12}], "commits": [],
    },
}
rev_hint = review_escape_stats([rev_hint_file], metas=hint_metas)
assert rev_hint["joined_prs"] == 1 and rev_hint["unjoined_prs"] == 0, rev_hint
assert set(rev_hint["per_session"].keys()) == {"agy__demo-explicit", "pi__demo-bare"}, rev_hint["per_session"]

# 1b-iii. Regression test: native `branch` and command-derived `branches` fail closed on project-less sessions (no cross-repo false joins)
rev_cmdbr_file = os.path.join(work, "reviews-cmd-branch.json")
with open(rev_cmdbr_file, "w", encoding="utf-8") as fh:
    json.dump({
        "repo": "acme/demo",
        "prs": [{
            "repo": "acme/demo", "number": 13, "state": "OPEN", "branch": "feat/shared-name", "commits": [],
            "created_at": "2026-11-28T10:00:00Z", "updated_at": "2026-11-28T10:05:00Z",
            "reviews": [{"reviewer_source": "human", "state": "CHANGES_REQUESTED", "counts": {"P1": 1}}],
            "threads": [{"severity": "P1", "category": "bug", "is_timing_noise": False, "is_repeat": False, "is_advisory": False, "reply_count": 0, "is_resolved": False}],
        }],
    }, fh)
cmdbr_metas = {
    "claude__cmd-br-no-proj": {
        "id": "cmd-br-no-proj", "harness": "claude", "project": "", "workspaces": [],
        "branch": "", "branches": ["feat/shared-name"], "pr_refs": [], "commits": [],
        "primary_model": "claude-haiku-4-5", "model_tier": "fast", "task_shape": "multi_file_impl",
        "tool_calls": 6, "tools": {"Read": 6}, "errors": {}, "error_categories": {},
        "non_path_errors": 0, "check_failures_total": 0,
    },
    "claude__native-br-no-proj": {
        "id": "native-br-no-proj", "harness": "claude", "project": "", "workspaces": [],
        "branch": "feat/shared-name", "branches": [], "pr_refs": [], "commits": [],
        "primary_model": "claude-haiku-4-5", "model_tier": "fast", "task_shape": "multi_file_impl",
        "tool_calls": 6, "tools": {"Read": 6}, "errors": {}, "error_categories": {},
        "non_path_errors": 0, "check_failures_total": 0,
    },
    "claude__cmd-br-demo-proj": {
        "id": "cmd-br-demo-proj", "harness": "claude", "project": "/work/demo", "workspaces": [],
        "branch": "", "branches": ["feat/shared-name"], "pr_refs": [], "commits": [],
        "primary_model": "claude-haiku-4-5", "model_tier": "fast", "task_shape": "multi_file_impl",
        "tool_calls": 6, "tools": {"Read": 6}, "errors": {}, "error_categories": {},
        "non_path_errors": 0, "check_failures_total": 0,
    },
    "codex__cmd-br-other-proj": {
        "id": "cmd-br-other-proj", "harness": "codex", "project": "/work/other", "workspaces": [],
        "branch": "", "branches": ["feat/shared-name"], "pr_refs": [], "commits": [],
        "primary_model": "gpt-5-mini", "model_tier": "fast", "task_shape": "multi_file_impl",
        "tool_calls": 6, "tools": {"Read": 6}, "errors": {}, "error_categories": {},
        "non_path_errors": 0, "check_failures_total": 0,
    },
}
rev_cmdbr = review_escape_stats([rev_cmdbr_file], metas=cmdbr_metas)
assert rev_cmdbr["joined_prs"] == 1 and rev_cmdbr["unjoined_prs"] == 0, rev_cmdbr
assert set(rev_cmdbr["per_session"].keys()) == {"claude__cmd-br-demo-proj"}, rev_cmdbr["per_session"]
cmdbr_samples = sample_clean_cheap_sessions(cmdbr_metas, review_escapes=rev_cmdbr, limit=10)
cmdbr_sample_ids = {s["session_id"] for s in cmdbr_samples}
assert cmdbr_sample_ids == {"cmd-br-no-proj", "native-br-no-proj", "cmd-br-other-proj"}, cmdbr_sample_ids

# 1c. Joined PR escapes propagate into scorecard -> trigger ESCALATE and block DOWNGRADE
sc_metas = {}
for i in range(3):
    sc_metas[f"claude__esc-{i}"] = {
        "id": f"esc-{i}", "harness": "claude", "project": "/work/demo",
        "primary_model": "claude-haiku-4-5", "model_tier": "fast", "task_shape": "multi_file_impl",
        "tool_calls": 6, "tools": {"Edit": 4, "Bash": 2}, "errors": {}, "error_categories": {},
        "branches": [f"feat/esc-{i}"], "pr_refs": [{"repo": "acme/demo", "number": 300 + i}], "commits": [],
    }
    sc_metas[f"claude__blk-{i}"] = {
        "id": f"blk-{i}", "harness": "claude", "project": "/work/demo",
        "primary_model": "claude-opus-4-6", "model_tier": "frontier", "task_shape": "small_edit_or_format",
        "tool_calls": 4, "tools": {"Edit": 1, "Read": 3}, "errors": {}, "error_categories": {},
        "branches": [], "pr_refs": [{"repo": "acme/demo", "number": 400 + i}] if i == 0 else [], "commits": [],
    }
rev_prop_file = os.path.join(work, "reviews-prop.json")
with open(rev_prop_file, "w", encoding="utf-8") as fh:
    json.dump({
        "repo": "acme/demo",
        "prs": [
            {"repo": "acme/demo", "number": 300, "state": "OPEN", "branch": "feat/esc-0", "commits": [],
             "created_at": "2026-11-28T10:00:00Z", "updated_at": "2026-11-28T10:05:00Z",
             "reviews": [{"reviewer_source": "human", "state": "CHANGES_REQUESTED", "counts": {"P1": 1}}],
             "threads": [{"severity": "P1", "category": "bug", "is_timing_noise": False, "is_repeat": False, "is_advisory": False, "reply_count": 0, "is_resolved": False}]},
            {"repo": "acme/demo", "number": 400, "state": "OPEN", "branch": "feat/blk-0", "commits": [],
             "created_at": "2026-11-28T10:00:00Z", "updated_at": "2026-11-28T10:05:00Z",
             "reviews": [{"reviewer_source": "human", "state": "CHANGES_REQUESTED", "counts": {"P1": 1}}],
             "threads": [{"severity": "P1", "category": "bug", "is_timing_noise": False, "is_repeat": False, "is_advisory": False, "reply_count": 0, "is_resolved": False}]},
        ],
    }, fh)
rev_prop = review_escape_stats([rev_prop_file], metas=sc_metas)
sc = compute_routing_scorecard(sc_metas, review_escapes=rev_prop)
acts = {(r["action"], r["harness"], r["task_shape"]) for r in sc["recommendations"]}
assert ("INVESTIGATE", "claude", "multi_file_impl") in acts, sc["recommendations"]
assert ("ESCALATE", "claude", "multi_file_impl") not in acts, sc["recommendations"]
assert ("DOWNGRADE", "claude", "small_edit_or_format") not in acts, sc["recommendations"]
PYEOF
then
	ok "multi-signal git/PR ref extraction, repo-scoped joins (zero double-count), and scorecard propagation"
else
	no "multi-signal git/PR ref extraction, repo-scoped joins (zero double-count), and scorecard propagation"
fi

# 2. Concrete check classification, retry loops, escalations across extractors, and File Not Found noise separation.
if python3 -B - "${LIB}" "${WORK}" <<'PYEOF'
import json
import os
import sqlite3
import sys

sys.path.insert(0, sys.argv[1])
work = sys.argv[2]

import debrief_extract_agy as ex_agy
import debrief_extract_claude as ex_claude
import debrief_extract_codex as ex_codex
import debrief_extract_cursor as ex_cursor
import debrief_extract_muse as ex_muse
import debrief_extract_opencode as ex_oc
import debrief_extract_pi as ex_pi
from debrief_routing import ModelTurnTracker, compute_routing_scorecard
from debrief_routing_audit import classify_check_command, classify_check_commands

# 2a. Check classifier positive & negative coverage across all 5 families
assert classify_check_command("go test ./...") == "test"
assert classify_check_command("pytest -q tests/") == "test"
assert classify_check_command("python3 -m unittest discover") == "test"
assert classify_check_command("node --test test/*.mjs") == "test"
assert classify_check_command("bash scripts/run-tests.sh") == "test"
assert classify_check_command("bash scripts/tests/test-debrief-routing.sh") == "test"
assert classify_check_command("./scripts/run-tests.sh") == "test"
assert classify_check_command("shellcheck -S warning scripts/debrief.sh") == "lint"
assert classify_check_command("cargo clippy -- -D warnings") == "lint"
assert classify_check_command("tsc --noEmit") == "typecheck"
assert classify_check_command("go vet ./...") == "typecheck"
assert classify_check_command("cargo check") == "typecheck"
assert classify_check_command("cargo build --release") == "build"
assert classify_check_command("npm run build") == "build"
assert classify_check_command("prisma validate") == "schema"
assert classify_check_command("terraform validate") == "schema"
assert classify_check_command("helm lint ./chart") == "schema"
assert classify_check_command("buf lint") == "schema"
assert classify_check_commands("cd repo && shellcheck a.sh && go test ./...") == ["lint", "test"]
# Negatives
assert classify_check_command("echo pytest") == ""
assert classify_check_command("grep 'go test' README.md") == ""
assert classify_check_command("git status") == ""
assert classify_check_command("cat scripts/run-tests.sh") == ""

# 2b. ModelTurnTracker retry-loop, streak-reset, and check-escalation semantics
tr = ModelTurnTracker()
tr.record_turn("claude-haiku-4-5", inp=100, out=20)
tr.record_command("pytest tests/", tool_use_id="u1")
tr.note_command_error("u1")  # fail 1 (streak=1, loops=0)
tr.record_command("pytest tests/", tool_use_id="u2")
tr.note_command_error("u2")  # fail 2 same tier (streak=2 -> loops=1)
tr.record_command("pytest tests/", tool_use_id="u3")
tr.note_command_ok("u3")     # pass -> resets streak!
tr.record_command("pytest tests/", tool_use_id="u4")
tr.note_command_error("u4")  # fail 1 after pass (streak=1, loops stays 1!)
tr.record_turn("claude-opus-4-6", inp=400, out=80)  # upward switch after unrecovered check failure -> check_escalations=1
mt = tr.to_meta()
assert mt["check_runs"] == {"test": 4}, mt
assert mt["check_failures"] == {"test": 3} and mt["check_failures_total"] == 3, mt
assert mt["check_retry_loops"] == 1, mt
assert mt["check_escalations"] == 1, mt

# 2b-ii. Cross-tier check failure streak reset: downward switch then passing check clears unrecovered failure
tr_dn = ModelTurnTracker()
tr_dn.record_turn("claude-opus-4-6", inp=200, out=40)
tr_dn.record_command("pytest tests/", tool_use_id="d1")
tr_dn.note_command_error("d1")
tr_dn.record_turn("claude-haiku-4-5", inp=100, out=20)   # downward tier switch
tr_dn.record_command("pytest tests/", tool_use_id="d2")
tr_dn.note_command_ok("d2")                              # pass on fast clears frontier's test streak!
tr_dn.record_turn("claude-opus-4-6", inp=200, out=40)    # subsequent upward switch must NOT count as check escalation
mt_dn = tr_dn.to_meta()
assert mt_dn["check_escalations"] == 0, mt_dn

# 2c. All 7 extractors populate check_runs/check_failures/check_retry_loops/non_path_errors
# Claude: 2 consecutive failing pytest runs + 1 File Not Found read error
cl_p = os.path.join(work, "cl-chk.jsonl")
with open(cl_p, "w", encoding="utf-8") as fh:
    for rec in [
        {"type": "user", "timestamp": "2026-11-28T10:00:00Z", "message": {"content": "Fix tests"}},
        {"type": "assistant", "timestamp": "2026-11-28T10:00:02Z", "message": {
            "id": "m1", "model": "claude-haiku-4-5", "usage": {"input_tokens": 100, "output_tokens": 20},
            "content": [
                {"type": "tool_use", "id": "r1", "name": "Read", "input": {"file_path": "/missing.py"}},
                {"type": "tool_use", "id": "b1", "name": "Bash", "input": {"command": "pytest"}},
            ],
        }},
        {"type": "user", "timestamp": "2026-11-28T10:00:03Z", "message": {
            "content": [
                {"type": "tool_result", "tool_use_id": "r1", "is_error": True, "content": "No such file or directory"},
                {"type": "tool_result", "tool_use_id": "b1", "is_error": True, "content": "exit status 1"},
            ],
        }},
        {"type": "assistant", "timestamp": "2026-11-28T10:00:05Z", "message": {
            "id": "m2", "model": "claude-haiku-4-5", "usage": {"input_tokens": 100, "output_tokens": 20},
            "content": [{"type": "tool_use", "id": "b2", "name": "Bash", "input": {"command": "pytest"}}],
        }},
        {"type": "user", "timestamp": "2026-11-28T10:00:06Z", "message": {
            "content": [{"type": "tool_result", "tool_use_id": "b2", "is_error": True, "content": "exit status 1"}],
        }},
    ]:
        fh.write(json.dumps(rec) + "\n")
cl_m, _ = ex_claude.extract_session(cl_p, mtime=1000.0)
assert cl_m["check_runs"] == {"test": 2} and cl_m["check_failures"] == {"test": 2} and cl_m["check_retry_loops"] == 1, cl_m
assert cl_m["non_path_errors"] == 2, cl_m  # 3 total errors - 1 File Not Found = 2

# Codex: failing go test -> passing go test
cx_p = os.path.join(work, "rollout-2026-11-28-33333333-2222-3333-4444-555555555555.jsonl")
with open(cx_p, "w", encoding="utf-8") as fh:
    for rec in [
        {"type": "session_meta", "timestamp": "2026-11-28T10:00:00Z", "payload": {"id": "cx-chk", "cwd": "/repo/app", "git": {"branch": "feat/cx", "commit_hash": "deadbeef123456"}}},
        {"type": "turn_context", "timestamp": "2026-11-28T10:00:01Z", "payload": {"model": "gpt-5-mini"}},
        {"type": "response_item", "timestamp": "2026-11-28T10:00:02Z", "payload": {"type": "function_call", "call_id": "c1", "name": "exec_command", "arguments": json.dumps({"cmd": "go test ./..."})}},
        {"type": "response_item", "timestamp": "2026-11-28T10:00:03Z", "payload": {"type": "function_call_output", "call_id": "c1", "output": "exit status 1"}},
        {"type": "response_item", "timestamp": "2026-11-28T10:00:04Z", "payload": {"type": "function_call", "call_id": "c2", "name": "exec_command", "arguments": json.dumps({"cmd": "go test ./..."})}},
        {"type": "response_item", "timestamp": "2026-11-28T10:00:05Z", "payload": {"type": "function_call_output", "call_id": "c2", "output": "ok"}},
    ]:
        fh.write(json.dumps(rec) + "\n")
cx_m, _ = ex_codex.extract_session(cx_p, mtime=1000.0)
assert cx_m["check_runs"] == {"test": 2} and cx_m["check_failures_total"] == 1 and cx_m["check_retry_loops"] == 0, cx_m
assert cx_m["branches"] == ["feat/cx"] and cx_m["commits"] == ["deadbeef1234"], cx_m

# OpenCode: failing tsc twice
oc_db = os.path.join(work, "oc-chk.db")
con = sqlite3.connect(oc_db)
con.execute("CREATE TABLE session_v2 (id TEXT, parent_id TEXT, directory TEXT, model TEXT, time_created INTEGER, time_updated INTEGER, tokens_input INTEGER, tokens_output INTEGER, tokens_cache_read INTEGER, tokens_cache_write INTEGER)")
con.execute("CREATE TABLE session_message (session_id TEXT, seq INTEGER, type TEXT, time_created INTEGER, data TEXT)")
con.execute("INSERT INTO session_v2 VALUES ('oc-chk', NULL, '/repo/app', 'claude-haiku-4-5', 1764320000000, 1764320060000, 0, 0, 0, 0)")
con.execute("INSERT INTO session_message VALUES ('oc-chk', 1, 'assistant', 1764320001000, ?)", (json.dumps({
    "model": "claude-haiku-4-5",
    "content": [
        {"type": "tool", "name": "bash", "state": {"status": "error", "error": "TS2322", "input": {"command": "tsc --noEmit"}}},
        {"type": "tool", "name": "bash", "state": {"status": "error", "error": "TS2322", "input": {"command": "tsc --noEmit"}}},
    ],
}),))
con.commit()
con.close()
oc_m, _ = ex_oc.extract_session(f"{oc_db}#v2:oc-chk", mtime=1000.0)
assert oc_m["check_runs"] == {"typecheck": 2} and oc_m["check_failures"] == {"typecheck": 2} and oc_m["check_retry_loops"] == 1, oc_m

# Agy: failing shellcheck
agy_p = os.path.join(work, "agy-chk", ".system_generated", "logs", "transcript.jsonl")
os.makedirs(os.path.dirname(agy_p), exist_ok=True)
with open(agy_p, "w", encoding="utf-8") as fh:
    for rec in [
        {"type": "PLANNER_RESPONSE", "created_at": "2026-11-28T10:00:01Z", "model": "gemini-2.5-flash", "tool_calls": [{"name": "run_command", "args": {"CommandLine": '"shellcheck scripts/debrief.sh"'}}]},
        {"type": "GENERIC", "created_at": "2026-11-28T10:00:02Z", "error": "SC2086"},
    ]:
        fh.write(json.dumps(rec) + "\n")
agy_m, _ = ex_agy.extract_session(agy_p, mtime=1000.0)
assert agy_m["check_runs"] == {"lint": 1} and agy_m["check_failures"] == {"lint": 1}, agy_m

# Muse: failing cargo build
muse_p = os.path.join(work, "muse-chk", "session.jsonl")
os.makedirs(os.path.dirname(muse_p), exist_ok=True)
with open(muse_p, "w", encoding="utf-8") as fh:
    for rec in [
        {"recorded_at": "2026-11-28T10:00:00Z", "stream": {"id": "m-chk"}, "payload_type": "run.model.configured", "payload": {"record": {"model_id": "muse-ember-1.0"}}},
        {"recorded_at": "2026-11-28T10:00:01Z", "stream": {"id": "m-chk"}, "payload_type": "runtime.session", "payload": {"event": {"kind": "assistant_tool_calls_committed", "tool_calls": [{"call_id": "c1", "name": "bash", "args": {"command": "cargo build"}}]}} },
        {"recorded_at": "2026-11-28T10:00:02Z", "stream": {"id": "m-chk"}, "payload_type": "tool_batch.effect.started", "payload": {"record": {"call_id": "c1", "tool_name": "bash"}}},
        {"recorded_at": "2026-11-28T10:00:03Z", "stream": {"id": "m-chk"}, "payload_type": "tool_batch.effect.terminal", "payload": {"record": {"call_id": "c1", "outcome": {"kind": "failed", "exit_code": 101}}}},
    ]:
        fh.write(json.dumps(rec) + "\n")
muse_m, _ = ex_muse.extract_session(muse_p, mtime=1000.0)
assert muse_m["check_runs"] == {"build": 1} and muse_m["check_failures"] == {"build": 1}, muse_m

# Pi: failing prisma validate
pi_p = os.path.join(work, "2026-11-28T10:00:00Z_pi-chk.jsonl")
with open(pi_p, "w", encoding="utf-8") as fh:
    for rec in [
        {"type": "session", "id": "pi-chk", "cwd": "/repo/pi", "timestamp": "2026-11-28T10:00:00Z"},
        {"type": "model_change", "provider": "anthropic", "modelId": "claude-haiku-4-5", "timestamp": "2026-11-28T10:00:01Z"},
        {"type": "message", "timestamp": "2026-11-28T10:00:02Z", "message": {"role": "assistant", "content": [{"type": "toolCall", "id": "tc1", "name": "bash", "arguments": {"command": "prisma validate"}}]}},
        {"type": "message", "timestamp": "2026-11-28T10:00:03Z", "message": {"role": "toolResult", "toolCallId": "tc1", "toolName": "bash", "isError": True, "content": "schema error"}},
    ]:
        fh.write(json.dumps(rec) + "\n")
pi_m, _ = ex_pi.extract_session(pi_p, mtime=1000.0)
assert pi_m["check_runs"] == {"schema": 1} and pi_m["check_failures"] == {"schema": 1}, pi_m

# Cursor: failing pytest
cur_p = os.path.join(work, "cur-chk.jsonl")
with open(cur_p, "w", encoding="utf-8") as fh:
    for rec in [
        {"role": "assistant", "model": "claude-haiku-4-5", "content": [{"type": "tool_use", "id": "u1", "name": "shell", "input": {"command": "pytest"}}]},
        {"role": "user", "content": [{"type": "tool_result", "tool_use_id": "u1", "is_error": True, "content": "FAILED"}]},
    ]:
        fh.write(json.dumps(rec) + "\n")
cur_m, _ = ex_cursor.extract_session(cur_p, mtime=1000.0)
assert cur_m["check_runs"] == {"test": 1} and cur_m["check_failures"] == {"test": 1}, cur_m

# 2d. Pure File Not Found path probes do NOT trigger ESCALATE, whereas statistically significant check_failures + retry loops DO trigger ESCALATE and block DOWNGRADE!
metas_noise = {}
for i in range(5):
    # Bucket 1: high total errors ONLY from File Not Found path probes -> MUST NOT ESCALATE
    metas_noise[f"claude__fnf-{i}"] = {
        "id": f"fnf-{i}", "harness": "claude",
        "primary_model": "claude-haiku-4-5", "model_tier": "fast", "task_shape": "lookup_read_only",
        "tool_calls": 6, "tools": {"Read": 6}, "errors": {"Read": 3},
        "error_categories": {"File Not Found": 3}, "non_path_errors": 0,
        "check_runs": {}, "check_failures": {}, "check_failures_total": 0, "check_retry_loops": 0,
    }
    # Bucket 2: low total tool error rate (1/10 = 10%), but statistically significant check_failures (5/10, Wilson low >= 0.15) + retry_loops (3/5) -> MUST ESCALATE
    metas_noise[f"claude__cf-{i}"] = {
        "id": f"cf-{i}", "harness": "claude",
        "primary_model": "claude-haiku-4-5", "model_tier": "fast", "task_shape": "multi_file_impl",
        "tool_calls": 10, "tools": {"Read": 7, "Edit": 2, "Bash": 1}, "errors": {"Bash": 1},
        "error_categories": {"Command Failed": 1}, "non_path_errors": 1,
        "check_runs": {"test": 2}, "check_failures": {"test": 1}, "check_failures_total": 1, "check_retry_loops": 1 if i < 3 else 0,
    }
    # Bucket 3: frontier on small_edit_or_format with check failure -> MUST NOT DOWNGRADE
    metas_noise[f"claude__fr-cf-{i}"] = {
        "id": f"fr-cf-{i}", "harness": "claude",
        "primary_model": "claude-opus-4-6", "model_tier": "frontier", "task_shape": "small_edit_or_format",
        "tool_calls": 20, "tools": {"Read": 18, "Edit": 1, "Bash": 1}, "errors": {"Bash": 1} if i == 0 else {},
        "error_categories": {"Command Failed": 1} if i == 0 else {}, "non_path_errors": 1 if i == 0 else 0,
        "check_runs": {"test": 1}, "check_failures": {"test": 1} if i == 0 else {}, "check_failures_total": 1 if i == 0 else 0, "check_retry_loops": 0,
    }

sc_noise = compute_routing_scorecard(metas_noise)
acts_noise = {(r["action"], r["harness"], r["task_shape"]) for r in sc_noise["recommendations"]}
assert ("ESCALATE", "claude", "lookup_read_only") not in acts_noise, sc_noise["recommendations"]
assert ("ESCALATE", "claude", "multi_file_impl") in acts_noise, sc_noise["recommendations"]
assert ("DOWNGRADE", "claude", "small_edit_or_format") not in acts_noise, sc_noise["recommendations"]
PYEOF
then
	ok "check classifier, all 7 extractors, retry loops, escalations, and File Not Found noise filtering"
else
	no "check classifier, all 7 extractors, retry loops, escalations, and File Not Found noise filtering"
fi

# 3. `debrief sample-routing` CLI + `--routing-evals` shadow-rerun audit (JSON/JSONL, scorecard, HTML XSS, summary, brief).
CACHE="${WORK}/audit-cache"
mkdir -p "${CACHE}/meta" "${CACHE}/facets"
EMPTY_LOG="${WORK}/empty.jsonl"
: >"${EMPTY_LOG}"
NOW="$(python3 -B -c 'import time; print(int(time.time()))')"

python3 -B - "${CACHE}/meta" "${CACHE}/facets" "${WORK}" "${NOW}" <<'PYEOF'
import json
import os
import sys

mdir, fdir, work, now = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])

def write_sess(sid, harness, model, tier, shape, tcalls=5, cf=0, npe=0, goal="Task goal", br="", cmd_branches=None, project="/work/demo", workspaces=None):
    ws = [project] if (workspaces is None and project) else (workspaces if workspaces is not None else [])
    brs = list(cmd_branches) if cmd_branches is not None else ([br] if br else [])
    with open(os.path.join(mdir, f"{harness}__{sid}.json"), "w", encoding="utf-8") as fh:
        json.dump({
            "meta_version": 12, "id": sid, "harness": harness, "project": project, "workspaces": ws,
            "branch": br, "branches": brs, "pr_refs": [], "commits": [],
            "first_ts": "2026-11-28T10:00:00Z", "last_ts": "2026-11-28T10:05:00Z",
            "first_epoch": now - 600, "last_epoch": now - 300, "source_mtime": now - 300,
            "prompts": 2, "tool_calls": tcalls, "tools": {"Read": tcalls},
            "errors": {"Bash": npe} if npe else {}, "error_categories": {"Command Failed": npe} if npe else {},
            "non_path_errors": npe, "check_runs": {"test": 1} if cf else {},
            "check_failures": {"test": cf} if cf else {}, "check_failures_total": cf, "check_retry_loops": 0,
            "tokens_in": 1000, "tokens_out": 200, "primary_model": model, "model_tier": tier,
            "task_shape": shape, "model_transitions": [], "side_effects": [], "checked_by_stronger_tier": False,
            "skill_loads": [],
        }, fh)
    with open(os.path.join(fdir, f"{harness}__{sid}.json"), "w", encoding="utf-8") as fh:
        json.dump({
            "session_id": sid, "harness": harness, "source_mtime": now - 300,
            "underlying_goal": goal, "goal_categories": {"feature": 1}, "outcome": "fully_achieved",
            "satisfaction": "satisfied", "friction_counts": {}, "friction_detail": "",
            "primary_success": "none", "session_type": "single_task", "brief_summary": "ok",
        }, fh)

# Clean fast/standard sessions across 3 shapes (eligible for sample-routing)
for i in range(3):
    write_sess(f"clean-mf-{i}", "claude", "claude-haiku-4-5", "fast", "multi_file_impl", tcalls=6, goal=f"Impl {i}")
    write_sess(f"clean-ed-{i}", "codex", "gpt-5-mini", "fast", "small_edit_or_format", tcalls=4, goal=f"Edit {i}")
    write_sess(f"clean-ro-{i}", "claude", "claude-opus-4-6", "frontier", "lookup_read_only", tcalls=5, goal=f"Read {i}")
write_sess("clean-plan-0", "muse", "muse-spark-1.3", "standard", "planning_or_review", tcalls=5, goal="Plan")
# Project-less sessions with same command-derived or native branch as acme/demo PR #902 MUST stay eligible (fail-closed join)
write_sess("clean-projless-cmdbr", "claude", "claude-haiku-4-5", "fast", "multi_file_impl", tcalls=6,
           br="", cmd_branches=["feat/shared-name"], project="", workspaces=[], goal="Unrelated projectless")
write_sess("clean-projless-natbr", "claude", "claude-haiku-4-5", "fast", "multi_file_impl", tcalls=6,
           br="feat/shared-name", cmd_branches=[], project="", workspaces=[], goal="Unrelated native branch projectless")

# Sessions that MUST be excluded from sample-routing:
write_sess("dirty-cf", "claude", "claude-haiku-4-5", "fast", "multi_file_impl", tcalls=6, cf=1, goal="Check failed")
write_sess("dirty-err", "claude", "claude-haiku-4-5", "fast", "multi_file_impl", tcalls=6, npe=1, goal="Non-path error")
write_sess("dirty-esc", "claude", "claude-haiku-4-5", "fast", "multi_file_impl", tcalls=6, br="feat/escaped-pr", goal="PR escaped")
write_sess("dirty-demo-cmdbr", "claude", "claude-haiku-4-5", "fast", "multi_file_impl", tcalls=6,
           br="", cmd_branches=["feat/shared-name"], project="/work/demo", workspaces=[], goal="Demo cmd-branch escaped")
write_sess("tiny-tools", "claude", "claude-haiku-4-5", "fast", "lookup_read_only", tcalls=2, goal="Too few tools")
write_sess("conv-only", "claude", "claude-haiku-4-5", "fast", "conversation_only", tcalls=4, goal="Chat only")

with open(os.path.join(work, "sample-reviews.json"), "w", encoding="utf-8") as fh:
    json.dump({
        "repo": "acme/demo",
        "prs": [
            {
                "repo": "acme/demo", "number": 901, "state": "OPEN", "branch": "feat/escaped-pr", "commits": [],
                "created_at": "2026-11-28T10:00:00Z", "updated_at": "2026-11-28T10:05:00Z",
                "reviews": [{"reviewer_source": "human", "state": "CHANGES_REQUESTED", "counts": {"P1": 1}}],
                "threads": [{"severity": "P1", "category": "bug", "is_timing_noise": False, "is_repeat": False, "is_advisory": False, "reply_count": 0, "is_resolved": False}],
            },
            {
                "repo": "acme/demo", "number": 902, "state": "OPEN", "branch": "feat/shared-name", "commits": [],
                "created_at": "2026-11-28T10:00:00Z", "updated_at": "2026-11-28T10:05:00Z",
                "reviews": [{"reviewer_source": "human", "state": "CHANGES_REQUESTED", "counts": {"P1": 1}}],
                "threads": [{"severity": "P1", "category": "bug", "is_timing_noise": False, "is_repeat": False, "is_advisory": False, "reply_count": 0, "is_resolved": False}],
            },
        ],
    }, fh)

# Shadow evals: JSONL (claude multi_file_impl: 2/3 misses = 66.7% -> ESCALATE!) + JSON (claude lookup_read_only: 1/3 misses = 33.3% -> blocks DOWNGRADE!)
with open(os.path.join(work, "evals-a.jsonl"), "w", encoding="utf-8") as fh:
    for rec in [
        {"session_id": "clean-mf-0", "harness": "claude", "task_shape": "multi_file_impl", "cheap_model": "claude-haiku-4-5", "strong_model": "claude-opus-4-6", "verdict": "miss", "notes": "missed edge case"},
        {"session_id": "clean-mf-1", "harness": "claude", "task_shape": "multi_file_impl", "cheap_model": "claude-haiku-4-5", "strong_model": "claude-opus-4-6", "verdict": "better_strong", "notes": "missed error path"},
        {"session_id": "clean-mf-2", "harness": "claude", "task_shape": "multi_file_impl", "cheap_model": "claude-haiku-4-5", "strong_model": "claude-opus-4-6", "verdict": "match"},
        {"session_id": "bad-verdict", "harness": "claude", "task_shape": "multi_file_impl", "cheap_model": "claude-haiku-4-5", "verdict": "invalid_xyz"},
    ]:
        fh.write(json.dumps(rec) + "\n")
    fh.write("{corrupt jsonl line not closed\n")

with open(os.path.join(work, "evals-b.json"), "w", encoding="utf-8") as fh:
    json.dump({
        "results": [
            {"session_id": "ro-s1", "harness": "claude", "task_shape": "lookup_read_only", "cheap_model": "claude-haiku-4-5", "strong_model": "claude-opus-4-6", "verdict": "miss"},
            {"session_id": "ro-s2", "harness": "claude", "task_shape": "lookup_read_only", "cheap_model": "claude-haiku-4-5", "strong_model": "claude-opus-4-6", "verdict": "match"},
            {"session_id": "ro-s3", "harness": "claude", "task_shape": "lookup_read_only", "cheap_model": "claude-haiku-4-5", "strong_model": "claude-opus-4-6", "verdict": "better_cheap"},
        ]
    }, fh)

with open(os.path.join(work, "evals-corrupt.json"), "w", encoding="utf-8") as fh:
    fh.write("{malformed json [[\n")
with open(os.path.join(work, "evals-empty-obj.json"), "w", encoding="utf-8") as fh:
    fh.write("{}\n")
with open(os.path.join(work, "evals-no-verdict.json"), "w", encoding="utf-8") as fh:
    json.dump({"session_id": "clean-mf-0", "harness": "claude", "notes": "missing verdict"}, fh)
with open(os.path.join(work, "evals-all-corrupt.jsonl"), "w", encoding="utf-8") as fh:
    fh.write("{not valid json\n{also broken\n")
os.makedirs(os.path.join(work, "evals-empty-dir"), exist_ok=True)
PYEOF

SAMPLE_OUT="${WORK}/sample.json"
node "${BIN}" sample-routing --days 30 --cache-dir "${CACHE}" --tier fast,standard --pr-reviews "${WORK}/sample-reviews.json" --limit 3 --out "${SAMPLE_OUT}" >/dev/null
SAMPLE_ALL="${WORK}/sample-all.json"
bash "${DEBRIEF}" sample-routing --days 30 --cache-dir "${CACHE}" --tier fast,standard --pr-reviews "${WORK}/sample-reviews.json" --limit 20 --out "${SAMPLE_ALL}" >/dev/null

# Invalid --tier must exit 2
if bash "${DEBRIEF}" sample-routing --cache-dir "${CACHE}" --tier bogus >/dev/null 2>&1; then
	no "sample-routing rejects invalid --tier"
else
	ok "sample-routing rejects invalid --tier"
fi

AGG_OUT="${WORK}/agg-shadow.json"
HTML_OUT="${WORK}/report-shadow.html"
SYN="${WORK}/syn.json"
printf '{"at_a_glance":{"working":"ok"},"narrative_paragraphs":["ok"]}\n' >"${SYN}"

bash "${DEBRIEF}" aggregate --days 30 --cache-dir "${CACHE}" --log "${EMPTY_LOG}" \
	--routing-evals "${WORK}/evals-a.jsonl" --routing-evals "${WORK}/evals-b.json" \
	--out "${AGG_OUT}" >/dev/null

# Missing --routing-evals path must fail fast (non-zero exit + clear stderr)
MISSING_ERR=""
if MISSING_ERR="$(bash "${DEBRIEF}" aggregate --days 30 --cache-dir "${CACHE}" --log "${EMPTY_LOG}" \
	--routing-evals "/definitely/missing.json" --out "${WORK}/agg-missing.json" 2>&1 >/dev/null)"; then
	no "aggregate fails fast on missing --routing-evals path"
elif printf '%s' "${MISSING_ERR}" | grep -q "cannot read --routing-evals path"; then
	ok "aggregate fails fast on missing --routing-evals path"
else
	no "aggregate fails fast on missing --routing-evals path (stderr: ${MISSING_ERR})"
fi

# Syntactically malformed --routing-evals .json file must fail fast (non-zero exit + clear stderr)
CORRUPT_ERR=""
if CORRUPT_ERR="$(bash "${DEBRIEF}" aggregate --days 30 --cache-dir "${CACHE}" --log "${EMPTY_LOG}" \
	--routing-evals "${WORK}/evals-corrupt.json" --out "${WORK}/agg-corrupt.json" 2>&1 >/dev/null)"; then
	no "aggregate fails fast on malformed --routing-evals .json file"
elif printf '%s' "${CORRUPT_ERR}" | grep -q "invalid JSON in --routing-evals file"; then
	ok "aggregate fails fast on malformed --routing-evals .json file"
else
	no "aggregate fails fast on malformed --routing-evals .json file (stderr: ${CORRUPT_ERR})"
fi

# Zero-record explicit --routing-evals inputs must fail fast (non-zero exit + clear stderr)
for zero_case in \
	"empty-json-object:${WORK}/evals-empty-obj.json" \
	"dict-lacking-verdict:${WORK}/evals-no-verdict.json" \
	"all-corrupt-jsonl:${WORK}/evals-all-corrupt.jsonl" \
	"empty-directory:${WORK}/evals-empty-dir"; do
	zlabel="${zero_case%%:*}"
	zpath="${zero_case#*:}"
	ZERO_ERR=""
	if ZERO_ERR="$(bash "${DEBRIEF}" aggregate --days 30 --cache-dir "${CACHE}" --log "${EMPTY_LOG}" \
		--routing-evals "${zpath}" --out "${WORK}/agg-zero-${zlabel}.json" 2>&1 >/dev/null)"; then
		no "aggregate fails fast on zero-record --routing-evals (${zlabel})"
	elif printf '%s' "${ZERO_ERR}" | grep -q "no valid routing eval records loaded from --routing-evals"; then
		ok "aggregate fails fast on zero-record --routing-evals (${zlabel})"
	else
		no "aggregate fails fast on zero-record --routing-evals (${zlabel}; stderr: ${ZERO_ERR})"
	fi
done

SUM_OUT="$(bash "${DEBRIEF}" render --aggregate "${AGG_OUT}" --synthesis "${SYN}" --out "${HTML_OUT}" --no-snapshot)"

if python3 -B - "${LIB}" "${SAMPLE_OUT}" "${SAMPLE_ALL}" "${AGG_OUT}" "${HTML_OUT}" "${SUM_OUT}" <<'PYEOF'
import json
import sys

sys.path.insert(0, sys.argv[1])
sample3 = json.load(open(sys.argv[2], encoding="utf-8"))
sample_all = json.load(open(sys.argv[3], encoding="utf-8"))
agg = json.load(open(sys.argv[4], encoding="utf-8"))
html_doc = open(sys.argv[5], encoding="utf-8").read()
sum_txt = sys.argv[6]

from debrief_agent_brief import build_agent_brief, format_agent_brief_markdown
from debrief_render_routing import render_model_routing_card

# Stratified sample of limit=3 picks 1 from each of the 3 clean strata!
assert sample3["sampled_count"] == 3, sample3
shapes3 = {s["task_shape"] for s in sample3["samples"]}
assert shapes3 == {"multi_file_impl", "planning_or_review", "small_edit_or_format"}, shapes3
for s in sample3["samples"]:
    assert s["shadow_template"]["cheap_model"] == s["model"] and s["goal"], s

# All-eligible sample excludes dirty-cf, dirty-err, dirty-esc, dirty-demo-cmdbr, tiny-tools, conv-only, and frontier sessions,
# while retaining clean-projless-cmdbr and clean-projless-natbr (project-less branch joins must fail closed and not join acme/demo PR #902)
all_ids = {s["session_id"] for s in sample_all["samples"]}
assert all_ids == {
    "clean-mf-0", "clean-mf-1", "clean-mf-2", "clean-ed-0", "clean-ed-1", "clean-ed-2",
    "clean-plan-0", "clean-projless-cmdbr", "clean-projless-natbr",
}, all_ids

# Shadow audit metrics + ESCALATE trigger + DOWNGRADE block
mr = agg["model_routing"]
sa = mr["shadow_audit"]
assert sa is not None, mr
assert sa["total_sampled"] == 6 and sa["silent_misses"] == 3 and sa["matches"] == 3, sa
assert sa["silent_miss_rate_pct"] == 50.0, sa
acts = {(r["action"], r["harness"], r["task_shape"]) for r in mr["recommendations"]}
assert ("ESCALATE", "claude", "multi_file_impl") in acts, mr["recommendations"]
assert ("DOWNGRADE", "claude", "lookup_read_only") not in acts, mr["recommendations"]

# HTML, terminal summary, and agent brief surface shadow audit & Check Failures column cleanly
assert "Check Failures" in html_doc, "missing Check Failures column"
assert "Shadow Rerun Audit" in html_doc and "50.0%" in html_doc, "missing Shadow Rerun Audit table"
assert "Shadow   : 3/6 silent misses (50.0%)" in sum_txt, sum_txt
brief = build_agent_brief(agg)
assert brief["model_routing"]["shadow_audit"]["silent_miss_rate_pct"] == 50.0, brief["model_routing"]
md = format_agent_brief_markdown(agg)
assert "Shadow rerun audit" in md and "50.0%" in md, md

# XSS escaping on Shadow Rerun Audit table
xss_html = render_model_routing_card({
    "model_routing": {
        "sessions_analyzed": 1,
        "by_shape_model": [{
            "task_shape": "multi_file_impl", "harness": "claude", "model": "claude-haiku-4-5",
            "model_tier": "fast", "sessions": 1, "avg_tokens": 100, "error_rate": 0.0,
            "check_runs": 2, "check_failures": 1, "check_retry_loops": 1,
            "escalations": 0, "review_escapes": 0, "success_rate": 100.0,
        }],
        "shadow_audit": {
            "total_sampled": 3, "silent_misses": 1, "matches": 2, "silent_miss_rate_pct": 33.3,
            "by_shape_model": [{
                "harness": "<script>h()</script>", "task_shape": "multi_file_impl",
                "model": "<img src=x onerror=alert(1)>", "sampled": 3, "misses": 1, "matches": 2, "miss_rate_pct": 33.3,
            }],
        },
        "escalations": {"escalation_rate_pct": 0.0, "sessions_with_escalation": 0, "up_count": 0, "down_count": 0, "pairs": []},
        "unchecked_side_effects": [], "unchecked_side_effects_count": 0, "overrouted_frontier_pct": 0.0, "recommendations": [],
    }
})
assert "<script>h()</script>" not in xss_html and "&lt;script&gt;h()&lt;/script&gt;" in xss_html, xss_html
assert "<img src=x onerror=alert(1)>" not in xss_html, xss_html
assert "1 (1 loop)" in xss_html, xss_html
PYEOF
then
	ok "sample-routing stratification/exclusions, --routing-evals silent-miss ESCALATE/DOWNGRADE, HTML/XSS, summary, and brief"
else
	no "sample-routing stratification/exclusions, --routing-evals silent-miss ESCALATE/DOWNGRADE, HTML/XSS, summary, and brief"
fi

echo "PASS test-debrief-routing-audit: ${PASS} checks green, ${FAIL} failed"
[ "${FAIL}" -eq 0 ]
