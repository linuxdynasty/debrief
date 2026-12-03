#!/usr/bin/env bash
# scripts/tests/test-debrief-adversarial-e2e.sh — Deterministic full-pipeline adversarial E2E + report-truth auditor tests.
#
# Feeds a synthetic mini-corpus deliberately packed with real-world accuracy traps through the
# REAL CLI pipeline (aggregate -> render -> compare-prev -> render -> audit) and proves:
#   1. All conservation laws, recency guards, scope labels, and HTML hygiene checks pass (0 findings)
#      both WITHOUT --synthesis and WITH --synthesis.
#   2. Negative mutant tests prove `debrief audit` catches every injected violation (zero false-green auditor).
#   3. CLI wiring (`scripts/debrief.sh audit` and `bin/debrief.mjs audit`) fails closed on bad inputs.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
DEBRIEF="${ROOT}/scripts/debrief.sh"
NODE_CLI="${ROOT}/bin/debrief.mjs"
LIB="${ROOT}/scripts/lib"
TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT

export DEBRIEF_DATA_DIR="${TMP}/data"
export XDG_DATA_HOME="${TMP}/xdg-data"
export XDG_CONFIG_HOME="${TMP}/xdg-config"
mkdir -p "${DEBRIEF_DATA_DIR}/debrief-cache/meta" "${DEBRIEF_DATA_DIR}/debrief-cache/facets" \
	"${DEBRIEF_DATA_DIR}/debrief-cache/github" "${DEBRIEF_DATA_DIR}/debrief-reports"

PASS=0
FAIL=0
ok() {
	PASS=$((PASS + 1))
	echo "ok - $1"
}
no() {
	FAIL=$((FAIL + 1))
	echo "FAIL - $1"
}

# Build a real temporary git repo with a hooks/ edit commit to exercise Simpson's paradox guard.
REPO="${TMP}/active-repo"
mkdir -p "${REPO}/hooks"
git -C "${REPO}" init -q -b main
git -C "${REPO}" config user.name "Test Author"
git -C "${REPO}" config user.email "test@example.com"
cat > "${REPO}/hooks/stop-failure.sh" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
GIT_AUTHOR_DATE="2026-11-10T10:00:00Z" GIT_COMMITTER_DATE="2026-11-10T10:00:00Z" \
	git -C "${REPO}" add hooks/stop-failure.sh
GIT_AUTHOR_DATE="2026-11-10T10:00:00Z" GIT_COMMITTER_DATE="2026-11-10T10:00:00Z" \
	git -C "${REPO}" commit -q -m "init hooks"

cat > "${REPO}/hooks/stop-failure.sh" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
GIT_AUTHOR_DATE="2026-11-20T12:00:00Z" GIT_COMMITTER_DATE="2026-11-20T12:00:00Z" \
	git -C "${REPO}" add hooks/stop-failure.sh
GIT_AUTHOR_DATE="2026-11-20T12:00:00Z" GIT_COMMITTER_DATE="2026-11-20T12:00:00Z" \
	git -C "${REPO}" commit -q -m "fix(hooks): stop-failure exit 0"

# Populate deterministic adversarial cached metas, facets, PR reviews, and papercuts.
python3 -B - "${DEBRIEF_DATA_DIR}/debrief-cache" "${REPO}" <<'PY'
import datetime, json, os, sys

cache_dir, repo_path = sys.argv[1], sys.argv[2]
meta_dir = os.path.join(cache_dir, "meta")
facet_dir = os.path.join(cache_dir, "facets")
gh_dir = os.path.join(cache_dir, "github")

def ep(iso):
    return datetime.datetime.fromisoformat(iso.replace("Z", "+00:00")).timestamp()

def write_meta(key, data):
    with open(os.path.join(meta_dir, f"{key}.json"), "w", encoding="utf-8") as fh:
        json.dump(data, fh, indent=2, sort_keys=True)

def write_facet(key, sid, harness, outcome="fully_achieved", friction=None):
    with open(os.path.join(facet_dir, f"{key}.json"), "w", encoding="utf-8") as fh:
        json.dump({
            "session_id": sid,
            "harness": harness,
            "underlying_goal": "Harden debrief report checks",
            "goal_categories": {"code_review": 2, "bug_fix": 1},
            "outcome": outcome,
            "user_satisfaction_counts": {"satisfied": 1},
            "claude_helpfulness": "very_helpful",
            "session_type": "iterative_refinement",
            "friction_counts": friction or {"missing_path_probe": 3},
            "friction_detail": "Probed nonexistent file before searching.",
            "primary_success": "good_debugging",
            "brief_summary": "Verified report invariants.",
        }, fh, indent=2)

# 1. Pre-edit Claude sessions (6): failing stop-failure.sh + high-volume 50 checks / 5 fails (10% -> MUST NOT ESCALATE)
#    + clean skill with 1 single-session outlier (30 errors in 1 of 10 loads -> MUST NOT MODIFY)
#    + main session with 1 redirect_goal & 2 clarification, linked to child subagent with 30 fake redirects & 40 new_scope!
for i in range(6):
    day = f"2026-11-{12 + i:02d}"
    t0 = ep(f"{day}T10:00:00Z")
    sid = f"cl-pre-{i}"
    key = f"claude__{sid}"
    errs = {"Bash": 30} if i == 0 else {"Bash": 0}
    write_meta(key, {
        "meta_version": 13,
        "id": sid,
        "harness": "claude",
        "project": repo_path,
        "first_ts": f"{day}T10:00:00Z",
        "last_ts": f"{day}T10:25:00Z",
        "first_epoch": t0,
        "last_epoch": t0 + 1500,
        "prompts": 4 if i == 0 else 2,
        "tool_calls": 20,
        "tokens_in": 120000,
        "tokens_out": 8000,
        "tokens_input_fresh": 20000,
        "tokens_cache_read": 95000,
        "tokens_cache_write": 5000,
        "tokens_in_total": 120000,
        "primary_model": "claude-sonnet-4-5",
        "model_tier": "standard",
        "model_tier_source": "heuristic",
        "task_shape": "multi_file_impl",
        "skill_loads": ["steady-skill"],
        "errors": errs,
        "error_categories": {"Command Failed": 30} if i == 0 else {},
        "check_runs": {"test": 10},
        "check_failures": {"test": 1} if i < 5 else {},
        "check_failures_total": 1 if i < 5 else 0,
        "interjection_reasons": {"redirect_goal": 1, "clarification": 2} if i == 0 else {"clarification": 1},
        "interjection_reasons_by_skill": {"steady-skill": {"redirect_goal": 1.0, "clarification": 2.0}} if i == 0 else {"steady-skill": {"clarification": 1.0}},
        "hook_health": {
            "failed": {"stop-failure.sh": 2, "compaction-old.sh": 2},
            "compaction_hooks": ["compaction-old.sh"],
            "compactions": 1,
            "blocked": {"guard-x.sh": 2},
            "retry_loops": {"guard-x.sh": 1} if i == 0 else {},
            "ok": {"clean-ok.sh": 5},
        },
        "branches": ["feat/sample-pr"] if i == 0 else [],
        "response_gaps_s": [25.0, 1200.0] if i == 0 else [30.0],
    })
    write_facet(key, sid, "claude", outcome="fully_achieved" if i < 5 else "mostly_achieved")

# Linked child subagent with 30 fake redirect_goal & 40 new_scope (MUST NOT inflate user interjections!)
child_t = ep("2026-11-12T10:05:00Z")
write_meta("claude__cl-child-0", {
    "meta_version": 13,
    "id": "cl-child-0",
    "parent_session": "cl-pre-0",
    "harness": "claude",
    "project": repo_path,
    "first_ts": "2026-11-12T10:05:00Z",
    "last_ts": "2026-11-12T10:15:00Z",
    "first_epoch": child_t,
    "last_epoch": child_t + 600,
    "prompts": 70,
    "tool_calls": 40,
    "tokens_in": 50000,
    "tokens_out": 4000,
    "tokens_input_fresh": 10000,
    "tokens_cache_read": 38000,
    "tokens_cache_write": 2000,
    "tokens_in_total": 50000,
    "primary_model": "claude-sonnet-4-5",
    "model_tier": "standard",
    "model_tier_source": "heuristic",
    "task_shape": "multi_file_impl",
    "skill_loads": [],
    "errors": {},
    "error_categories": {},
    "interjection_reasons": {"redirect_goal": 30, "new_scope": 40, "debugging": 15},
})

# 2. Pre-edit + Post-edit AGY sessions (6 pre clean + 6 post clean -> Simpson's paradox guard -> UNCHANGED (agy only))
for idx, day in enumerate([
    "2026-11-13", "2026-11-14", "2026-11-15", "2026-11-16", "2026-11-17", "2026-11-18",
    "2026-11-22", "2026-11-23", "2026-11-24", "2026-11-25", "2026-11-26", "2026-11-27",
]):
    t0 = ep(f"{day}T14:00:00Z")
    sid = f"agy-{idx}"
    key = f"agy__{sid}"
    write_meta(key, {
        "meta_version": 13,
        "id": sid,
        "harness": "agy",
        "project": repo_path,
        "first_ts": f"{day}T14:00:00Z",
        "last_ts": f"{day}T14:20:00Z",
        "first_epoch": t0,
        "last_epoch": t0 + 1200,
        "prompts": 2,
        "tool_calls": 10,
        "tokens_in": 80000,
        "tokens_out": 5000,
        "tokens_input_fresh": 15000,
        "tokens_cache_read": 65000,
        "tokens_cache_write": 0,
        "tokens_in_total": 80000,
        "primary_model": "gemini-3-flash",
        "model_tier": "fast",
        "model_tier_source": "heuristic",
        "task_shape": "single_file_impl",
        "skill_loads": ["steady-skill"] if idx < 4 else [],
        "errors": {},
        "error_categories": {},
        "hook_health": {"ok": {"stop-failure.sh": 2, "clean-ok.sh": 2}} if idx >= 6 else {"ok": {"clean-ok.sh": 2}},
        "response_gaps_s": [45.0, 1100.0] if idx % 2 == 0 else [30.0],
    })
    if idx < 4:
        write_facet(key, sid, "agy")

# 3. Heuristic-fast OpenCode session with unchecked git push + raw dict error + unhashable {{}} error
op_t = ep("2026-11-28T16:00:00Z")
write_meta("opencode__op-unck-0", {
    "meta_version": 13,
    "id": "op-unck-0",
    "harness": "opencode",
    "project": "/tmp/other-project",
    "first_ts": "2026-11-28T16:00:00Z",
    "last_ts": "2026-11-28T16:10:00Z",
    "first_epoch": op_t,
    "last_epoch": op_t + 600,
    "prompts": 2,
    "tool_calls": 8,
    "tokens_in": 40000,
    "tokens_out": 2000,
    "tokens_input_fresh": 10000,
    "tokens_cache_read": 30000,
    "tokens_cache_write": 0,
    "tokens_in_total": 40000,
    "primary_model": "qwen3-flash",
    "model_tier": "fast",
    "model_tier_source": "heuristic",
    "task_shape": "multi_file_impl",
    "has_side_effects": True,
    "side_effects": [{"kind": "git_push", "command": "git push origin main", "tier": "fast"}],
    "checked_by_stronger_tier": False,
    "check_runs": {},
    "check_failures": {},
    "check_failures_total": 0,
    "skill_loads": [],
    "errors": {"bash": 4},
    "error_categories": {"Command Failed": 4},
    "failure_evidence": [
        {
            "tool": "bash",
            "category": "Command Failed",
            "command": "git status --short",
            "reason": "{'type': 'permission.rejected', 'message': 'Permission denied: /Users/alice/secret'}",
            "count": 3,
            "recovered": 0,
        },
        {
            "tool": "bash",
            "category": "Command Failed",
            "command": "helm template .",
            "reason": "{{}}",
            "count": 1,
            "recovered": 0,
        },
    ],
})

# 4. PR review caches (1 active reviewed repo with P0 + P1 + advisory P2, plus 1 unreviewed repo) + papercuts cache
with open(os.path.join(gh_dir, "org__active-repo.reviews.json"), "w", encoding="utf-8") as fh:
    json.dump({
        "schema_version": 1,
        "repo": "org/active-repo",
        "prs": [
            {
                "number": 10,
                "state": "MERGED",
                "head_branch": "feat/sample-pr",
                "created_at": "2026-11-12T10:30:00Z",
                "reviews": [{"author": "bot", "state": "COMMENTED", "reviewer_source": "reviewd"}],
                "threads": [
                    {"severity": "P0", "category": "redaction-bypass", "reply_count": 1, "is_resolved": True, "reviewer_source": "reviewd"},
                    {"severity": "P1", "category": "false-green-proof", "reply_count": 1, "is_resolved": True, "reviewer_source": "reviewd"},
                    {"severity": "P2", "category": "general", "is_advisory": True, "reply_count": 0, "is_resolved": False, "reviewer_source": "reviewd"},
                ],
            },
            {
                "number": 11,
                "state": "MERGED",
                "head_branch": "feat/other",
                "created_at": "2026-11-24T10:30:00Z",
                "reviews": [{"author": "bot", "state": "COMMENTED", "reviewer_source": "reviewd"}],
                "threads": [
                    {"severity": "P2", "category": "general", "reply_count": 0, "is_resolved": False, "reviewer_source": "reviewd"},
                ],
            },
        ],
    }, fh, indent=2)

with open(os.path.join(gh_dir, "org__quiet-repo.reviews.json"), "w", encoding="utf-8") as fh:
    json.dump({
        "schema_version": 1,
        "repo": "org/quiet-repo",
        "prs": [{"number": 1, "state": "MERGED", "reviews": [], "threads": []}],
    }, fh, indent=2)

with open(os.path.join(gh_dir, "org__active-repo.papercuts.json"), "w", encoding="utf-8") as fh:
    json.dump({"schema_version": 1, "repo": "org/active-repo", "issues": []}, fh, indent=2)
PY

# 1. Run real CLI pipeline: Run 1 (creates snapshot 1) -> Run 2 (--compare-prev, <24h diff!) -> render WITHOUT synthesis & WITH synthesis -> audit both!
if (
	REV1="${DEBRIEF_DATA_DIR}/debrief-cache/github/org__active-repo.reviews.json"
	REV2="${DEBRIEF_DATA_DIR}/debrief-cache/github/org__quiet-repo.reviews.json"
	PC1="${DEBRIEF_DATA_DIR}/debrief-cache/github/org__active-repo.papercuts.json"

	bash "${DEBRIEF}" aggregate --since 2026-11-01 --repo "${REPO}" \
		--pr-reviews "${REV1}" --pr-reviews "${REV2}" --papercuts "${PC1}" \
		--no-github-cache > "${TMP}/agg1.json"
	bash "${DEBRIEF}" render --aggregate "${TMP}/agg1.json" --out "${TMP}/report1.html" >/dev/null

	# Run 2 immediately (<24h after Run 1) with --compare-prev
	bash "${DEBRIEF}" aggregate --since 2026-11-01 --repo "${REPO}" \
		--pr-reviews "${REV1}" --pr-reviews "${REV2}" --papercuts "${PC1}" \
		--no-github-cache --compare-prev > "${TMP}/agg2.json"
	bash "${DEBRIEF}" render --aggregate "${TMP}/agg2.json" --no-snapshot --out "${TMP}/report2.html" >/dev/null

	# Deterministic synthesis render as well
	cat > "${TMP}/syn.json" <<'EOF'
{
  "agents_md_additions": [
    {"target": "AGENTS.md", "why": "Prevent blind reads", "snippet": "Check path before opening."},
    {"target": "AGENTS.md", "why": "Run tests before push", "snippet": "Run npm test before git push."}
  ],
  "usage_patterns": [{"title": "Short focused chats", "detail": "Keep sessions bounded."}],
  "horizon_workflows": [{"title": "Automated report audits", "possible": "Run debrief audit in CI."}]
}
EOF
	bash "${DEBRIEF}" render --aggregate "${TMP}/agg2.json" --synthesis "${TMP}/syn.json" --no-snapshot --out "${TMP}/report2-syn.html" >/dev/null

	# Audit both rendered reports via both bash and node CLI entrypoints!
	bash "${DEBRIEF}" audit --aggregate "${TMP}/agg2.json" --html "${TMP}/report2.html" --json > "${TMP}/audit-nosyn.json"
	node "${NODE_CLI}" audit --aggregate "${TMP}/agg2.json" --html "${TMP}/report2-syn.html" --synthesis "${TMP}/syn.json" --json > "${TMP}/audit-syn.json"

	python3 -B - "${TMP}/agg2.json" "${TMP}/report2.html" "${TMP}/audit-nosyn.json" "${TMP}/audit-syn.json" <<'PY'
import json, sys

agg = json.load(open(sys.argv[1], encoding="utf-8"))
html = open(sys.argv[2], encoding="utf-8").read()
a_no = json.load(open(sys.argv[3], encoding="utf-8"))
a_syn = json.load(open(sys.argv[4], encoding="utf-8"))

assert a_no["ok"] is True and a_no["checks_failed"] == 0, a_no
assert a_syn["ok"] is True and a_syn["checks_failed"] == 0, a_syn

# Trap 1: Child subagent redirects excluded (global redirect_goal == 1, NOT 31)
assert agg["charts"]["interjection_reasons"].get("redirect_goal") == 1, agg["charts"]["interjection_reasons"]

# Trap 2: Simpson's paradox guard -> hooks/ matched strictly to agy -> UNCHANGED (agy only)
assert agg["changepoints"]["hooks"]["verdict"] == "unchanged", agg["changepoints"]["hooks"]
assert agg["changepoints"]["hooks"]["harnesses"] == ["agy"], agg["changepoints"]["hooks"]
assert 'hooks/</strong> <span class="meta-sub">(agy only)</span>' in html

# Trap 3: Ok-only hook is healthy (not guarding); resolved hook excluded from compaction.failing_hooks
hh_by = {r["hook"]: r for r in agg["hook_health"]["hooks"]}
assert hh_by["clean-ok.sh"]["verdict"] == "healthy", hh_by["clean-ok.sh"]
assert "stop-failure.sh" not in agg["hook_health"]["compaction"]["failing_hooks"]

# Trap 4: High-volume 5/50 check fails does NOT escalate; 1/10 error outlier does NOT MODIFY steady-skill;
#         raw dict error humanized + path redacted; unhashable {{}} did not crash!
mr_recs = agg["model_routing"]["recommendations"]
assert not any(r.get("action") == "ESCALATE" for r in mr_recs), mr_recs
add_chk = next(r for r in mr_recs if r.get("action") == "ADD_CHECK")
reasons = [f.get("reason", "") for f in add_chk["evidence_packet"]["top_failures"]]
assert any("Permission denied: ~/secret" in s for s in reasons), reasons
assert not any("{'type':" in s for s in reasons), reasons
assert not any(r.get("action") == "modify" and r.get("target") == "steady-skill" for r in agg["skill_recommendations"])

# Trap 5: Unreviewed repo excluded from review_escapes.repos; P0 surfaced; scope labels rendered
assert agg["review_escapes"]["repos"] == ["org/active-repo"], agg["review_escapes"]["repos"]
assert agg["review_escapes"]["real_p0"] == 1
assert "Lines changed (active-repo)" in html and "Merges (active-repo)" in html
assert "Post-Push PR Review Catches &amp; Escape Rate (org/active-repo)" in html
assert "Papercut Issues (org/active-repo)" in html

# Trap 6: <24h diff marked short_interval=True with 0 not_done
assert agg["diff_from_prev"]["short_interval"] is True
assert agg["diff_from_prev"]["accountability_counts"].get("not_done", 0) == 0
PY
)
then
	ok "adversarial full-pipeline E2E passes every accuracy trap and debrief audit (both without and with --synthesis)"
else
	no "adversarial full-pipeline E2E"
fi

# 2. Negative mutant tests: prove debrief audit catches every injected defect and exits non-zero (zero false-green auditor).
if python3 -B - "${LIB}" "${TMP}/agg2.json" "${TMP}/report2.html" <<'PY'
import copy, json, sys
sys.path.insert(0, sys.argv[1])
from debrief_audit import audit_report

agg_ok = json.load(open(sys.argv[2], encoding="utf-8"))
html_ok = open(sys.argv[3], encoding="utf-8").read()

# Baseline must be clean
base = audit_report(agg_ok, html=html_ok)
assert base["ok"] is True, base

def codes(res):
    return {f["code"] for f in res["findings"]}

# Mutant A: rendered -0.00 in visible HTML
r_neg0 = audit_report(agg_ok, html=html_ok.replace("0.00 &rarr;", "-0.00 &rarr;", 1) if "0.00 &rarr;" in html_ok else html_ok.replace("</body>", "<p>-0.00</p></body>"))
assert not r_neg0["ok"] and "html_signed_zero" in codes(r_neg0), r_neg0

# Mutant B: raw Python dict repr in visible HTML (both standard and non-type/error first keys)
r_dict = audit_report(agg_ok, html=html_ok.replace("</body>", "<p>{'type': 'permission.rejected', 'message': 'denied'}</p></body>"))
assert not r_dict["ok"] and "html_raw_dict_error" in codes(r_dict), r_dict
r_dict2 = audit_report(agg_ok, html=html_ok.replace("</body>", "<p>{'command': 'git push', 'count': 3}</p></body>"))
assert not r_dict2["ok"] and "html_raw_dict_error" in codes(r_dict2), r_dict2

# Mutant C: dangling internal # anchor
r_anc = audit_report(agg_ok, html=html_ok.replace("</body>", '<a href="#nonexistent-section">broken</a></body>'))
assert not r_anc["ok"] and "broken_internal_anchors" in codes(r_anc), r_anc

# Mutant D: empty <h2> section
r_h2 = audit_report(agg_ok, html=html_ok.replace("</details>", '<h2 id="empty-test">Empty Heading</h2></details>', 1))
assert not r_h2["ok"] and "empty_h2_sections" in codes(r_h2), r_h2

# Mutant E: "facets" jargon in visible HTML
r_fac = audit_report(agg_ok, html=html_ok.replace("</body>", "<p>Across 10 facets analyzed.</p></body>"))
assert not r_fac["ok"] and "html_facets_jargon" in codes(r_fac), r_fac

# Mutant F: child-subagent interjection inflation (repo unattributed redirects > global redirect_goal)
agg_inf = copy.deepcopy(agg_ok)
agg_inf["repositories"][0]["unattributed_redirects"] = 99
r_inf = audit_report(agg_inf, html=html_ok)
assert not r_inf["ok"] and "unattributed_redirects_exceed_global" in codes(r_inf), r_inf

# Mutant G: duplicate priority_action (review_escape_guard + skill_modify for same category)
agg_dup = copy.deepcopy(agg_ok)
brief_marker = '<script type="application/json" id="debrief-agent-brief">'
idx = html_ok.index(brief_marker) + len(brief_marker)
end = html_ok.index("</script>", idx)
brief_obj = json.loads(html_ok[idx:end])
brief_obj["priority_actions"].append({"priority": "P2", "kind": "skill_modify", "target": "pre-push guard (redaction-bypass)", "evidence": "dup", "action": "dup"})
html_dup = html_ok[:idx] + json.dumps(brief_obj) + html_ok[end:]
r_dup = audit_report(agg_dup, html=html_dup)
assert not r_dup["ok"] and "duplicate_escape_guard_action" in codes(r_dup), r_dup
PY
then
	ok "negative mutant tests prove debrief audit catches signed zero, raw dicts, broken anchors, empty h2, facets jargon, interjection inflation, and duplicate actions"
else
	no "negative mutant tests for debrief audit"
fi

# 3. CLI fail-closed behavior (missing files / zero-byte --html / non-zero exit on audit failure)
if (
	set +e
	bash "${DEBRIEF}" audit --aggregate "${TMP}/does-not-exist.json" >/dev/null 2>&1
	rc_missing=$?
	echo '{"meta": {"total_sessions": 5}, "by_harness": {"claude": {"sessions": 99}}}' > "${TMP}/bad-agg.json"
	bash "${DEBRIEF}" audit --aggregate "${TMP}/bad-agg.json" >/dev/null 2>&1
	rc_fail=$?
	: > "${TMP}/empty.html"
	bash "${DEBRIEF}" audit --aggregate "${TMP}/agg2.json" --html "${TMP}/empty.html" >/dev/null 2>&1
	rc_empty_html=$?
	set -e
	[ "${rc_missing}" -eq 2 ] && [ "${rc_fail}" -eq 1 ] && [ "${rc_empty_html}" -eq 1 ]
)
then
	ok "debrief audit CLI exits 2 on missing input and exits 1 on invariant failure or zero-byte --html"
else
	no "debrief audit CLI exit codes"
fi

echo ""
echo "debrief-adversarial-e2e: ${PASS} passed, ${FAIL} failed"
[ "${FAIL}" -eq 0 ]
