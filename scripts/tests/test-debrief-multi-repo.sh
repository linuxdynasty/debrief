#!/usr/bin/env bash
# scripts/tests/test-debrief-multi-repo.sh — Behavioral suite for Lane A (Issue #60):
# Unified multi-repo auto-discovery, Claude path decoding, bare-repo-safe worktree collapse,
# scoped GitHub sync with 15m window-aware TTL & per-repo isolation, repo-scoped changepoints,
# cross-repo skill collision provenance, snapshot/scope_key invariants, multi-repo PR reviews,
# dashboard surfaces, and zero-finding debrief audit on single- and multi-repo reports.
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
	printf 'ok - %s\n' "$1"
}
no() {
	FAIL=$((FAIL + 1))
	printf 'not ok - %s\n' "$1" >&2
}

init_repo() {
	local dir="$1"
	local remote="${2:-}"
	mkdir -p "${dir}"
	git -C "${dir}" init -q -b main
	git -C "${dir}" config user.name "Test User"
	git -C "${dir}" config user.email "test@example.com"
	printf '# %s\n' "$(basename "${dir}")" >"${dir}/README.md"
	git -C "${dir}" add README.md
	git -C "${dir}" commit -q -m "init"
	if [ -n "${remote}" ]; then
		git -C "${dir}" remote add origin "${remote}"
	fi
}

REPOS_ROOT="${HOME}/personal-repos"
ALPHA="${REPOS_ROOT}/alpha-app"
BETA="${REPOS_ROOT}/beta-app"
GAMMA="${REPOS_ROOT}/gamma-unsynced"
LOCAL_ONLY="${REPOS_ROOT}/local-tool"
SCRATCH_REPO="${TMP}/scratch-outside-home"
NON_REPO="${REPOS_ROOT}/just-notes"

init_repo "${ALPHA}" "https://github.com/acme/alpha-app.git"
init_repo "${BETA}" "git@github.com:acme/beta-app.git"
init_repo "${GAMMA}" "https://github.com/acme/gamma-unsynced.git"
init_repo "${LOCAL_ONLY}"
init_repo "${SCRATCH_REPO}" "https://github.com/acme/scratch.git"
mkdir -p "${NON_REPO}"

# Make $HOME itself a git repo (dotfiles trap) to prove $HOME is still excluded!
git -C "${HOME}" init -q -b main
git -C "${HOME}" config user.name "Test User"
git -C "${HOME}" config user.email "test@example.com"

# Create a linked worktree of ALPHA (with a .git file, not a directory)
ALPHA_WT="${ALPHA}/.claude/worktrees/feat-wt"
mkdir -p "${ALPHA}/.claude/worktrees"
git -C "${ALPHA}" worktree add -q -b feat/wt-test "${ALPHA_WT}"

# Create a bare repo + linked worktree backed by the bare repo
BARE_REPO="${REPOS_ROOT}/bare-svc.git"
BARE_WT="${REPOS_ROOT}/bare-svc-wt"
git init --bare -q -b main "${BARE_REPO}"
TMP_SEED="${TMP}/bare-seed"
init_repo "${TMP_SEED}"
git -C "${TMP_SEED}" remote add origin "${BARE_REPO}"
git -C "${TMP_SEED}" push -q origin main
git -C "${BARE_REPO}" worktree add -q "${BARE_WT}" main

# 1. Claude path decoding, bare-repo-safe worktree collapse, and synthetic/home exclusion.
if python3 -B - "${LIB}" "${HOME}" "${ALPHA}" "${ALPHA_WT}" "${BARE_REPO}" "${BARE_WT}" "${SCRATCH_REPO}" "${NON_REPO}" <<'PY'
import os, sys
sys.path.insert(0, sys.argv[1])
import debrief_repos as dr

home, alpha, alpha_wt, bare_repo, bare_wt, scratch_repo, non_repo = sys.argv[2:9]
dr.clear_caches()

# Hyphenated path encoding (personal-repos + alpha-app) decodes accurately against disk
enc_alpha = "-" + os.path.realpath(alpha).lstrip("/").replace("/", "-")
dec_alpha = dr.decode_claude_project_path(enc_alpha)
assert os.path.realpath(dec_alpha) == os.path.realpath(alpha), (enc_alpha, dec_alpha, alpha)

# Hidden .claude/worktrees path encoded with '--claude-worktrees-' decodes accurately
enc_wt = "-" + os.path.realpath(alpha_wt).lstrip("/").replace("/.", "--").replace("/", "-")
dec_wt = dr.decode_claude_project_path(enc_wt)
assert os.path.realpath(dec_wt) == os.path.realpath(alpha_wt), (enc_wt, dec_wt, alpha_wt)

# Worktree collapse resolves linked worktree (.git file) to canonical main root
g_main = dr.resolve_git_repo(alpha)
g_wt = dr.resolve_git_repo(alpha_wt)
assert g_main and g_wt, (g_main, g_wt)
assert g_wt["common_dir"] == g_main["common_dir"], (g_wt, g_main)
assert g_wt["path"] == g_main["path"], (g_wt, g_main)
assert g_wt["github_slug"] == "acme/alpha-app", g_wt

# Bare repo and worktree of bare repo collapse safely without climbing to parent dir
g_bare = dr.resolve_git_repo(bare_repo)
g_bwt = dr.resolve_git_repo(bare_wt)
assert g_bare and g_bwt, (g_bare, g_bwt)
assert g_bare["common_dir"] == g_bwt["common_dir"], (g_bare, g_bwt)
assert g_bare["name"] == "bare-svc" and g_bwt["name"] == "bare-svc", (g_bare, g_bwt)
assert os.path.realpath(g_bwt["path"]) == os.path.realpath(bare_wt), g_bwt

# Synthetic/scratch/home exclusion: $HOME itself (even with .git!), /tmp, /var/tmp, /private/tmp, scratch outside $HOME
assert dr.is_excluded_auto_repo(home) is True
assert dr.is_excluded_auto_repo("/tmp") is True
assert dr.is_excluded_auto_repo("/var/tmp") is True
assert dr.is_excluded_auto_repo("/private/tmp") is True
assert dr.is_excluded_auto_repo(scratch_repo) is True
assert dr.is_excluded_auto_repo(alpha) is False
assert dr.resolve_git_repo(non_repo) is None or dr.is_excluded_auto_repo(dr.resolve_git_repo(non_repo)["path"]) is True
PY
then
	ok "Claude path decoding, bare-repo-safe worktree collapse, and synthetic/home exclusion"
else
	no "Claude path decoding, bare-repo-safe worktree collapse, and synthetic/home exclusion"
fi

# 2. Explicit vs auto-discovery semantics, deterministic ranking, threshold fallback, $PWD scoping, deleted-checkout fallback.
if python3 -B - "${LIB}" "${TMP}" "${ALPHA}" "${BETA}" "${GAMMA}" "${LOCAL_ONLY}" "${SCRATCH_REPO}" "${NON_REPO}" "${HOME}" <<'PY'
import json, os, sys
sys.path.insert(0, sys.argv[1])
import debrief_repos as dr
import debrief_github as gh

tmp, alpha, beta, gamma, local_only, scratch_repo, non_repo, home = sys.argv[2:10]
dr.clear_caches()

def mk_metas(specs):
    out = {}
    for idx, (proj, h) in enumerate(specs):
        out[f"{h}__s{idx}"] = {"id": f"s{idx}", "harness": h, "project": proj}
    return out

# (a) Default min-repo-sessions=2 filters out 1-session repo; ranking is (session_count DESC, is_pwd DESC, canonical_id ASC)
metas = mk_metas([
    (alpha, "claude"), (alpha, "claude"),
    (beta, "claude"), (beta, "claude"),
    (gamma, "claude"),  # only 1 session -> excluded at default min=2
    (scratch_repo, "claude"), (scratch_repo, "claude"), (scratch_repo, "claude"),  # excluded scratch
    (home, "claude"), (home, "claude"),  # excluded $HOME
    (non_repo, "claude"), (non_repo, "claude"),  # excluded non-repo
])
# With PWD=beta, beta ties alpha at 2 sessions and wins via is_pwd=True!
res = dr.resolve_repos(metas=metas, cwd=beta)
assert res["mode"] == "auto"
ids = [r["canonical_id"] for r in res["repos"]]
assert ids == ["acme/beta-app", "acme/alpha-app"], ids
assert res["repos"][0]["is_pwd"] is True and res["repos"][1]["is_pwd"] is False

# (b) Automatic fallback to >= 1 when zero repos meet >= 2
metas_low = mk_metas([(alpha, "claude"), (gamma, "claude")])
res_low = dr.resolve_repos(metas=metas_low, cwd=non_repo, min_repo_sessions=2)
assert [r["canonical_id"] for r in res_low["repos"]] == ["acme/alpha-app", "acme/gamma-unsynced"], res_low

# (c) --max-repos cap honored deterministically
res_cap = dr.resolve_repos(metas=metas, cwd=beta, max_repos=1)
assert [r["canonical_id"] for r in res_cap["repos"]] == ["acme/beta-app"], res_cap

# (d) Narrowing scope (--project / --session) prevents injecting unrelated $PWD
res_proj = dr.resolve_repos(metas=mk_metas([(alpha, "claude"), (alpha, "claude")]), cwd=beta, project_filter="alpha")
assert [r["canonical_id"] for r in res_proj["repos"]] == ["acme/alpha-app"], res_proj
res_sess = dr.resolve_repos(metas=mk_metas([(alpha, "claude")]), cwd=beta, has_narrowing_scope=True)
assert [r["canonical_id"] for r in res_sess["repos"]] == ["acme/alpha-app"], res_sess

# (e) --no-auto-repos disables discovery
res_off = dr.resolve_repos(metas=metas, cwd=beta, no_auto_repos=True)
assert res_off["mode"] == "disabled" and res_off["repos"] == [], res_off

# (f) Explicit --repo strictly overrides auto-discovery and preserves nonexistent path
missing_p = os.path.join(tmp, "does-not-exist-repo")
res_exp = dr.resolve_repos(metas=metas, explicit_repos=[alpha, missing_p], cwd=beta)
assert res_exp["mode"] == "explicit"
assert res_exp["repo_paths"] == [alpha, missing_p], res_exp

# (g) Deleted-checkout cache fallback: 1 match succeeds, 2 ambiguous matches fail closed, unrelated never loaded
cdir = os.path.join(tmp, "del-cache")
gdir = os.path.join(cdir, "github")
os.makedirs(gdir, exist_ok=True)
for fn, slug in [
    ("acme__gone-unique.reviews.json", "acme/gone-unique"),
    ("org1__dup-gone.reviews.json", "org1/dup-gone"),
    ("org2__dup-gone.reviews.json", "org2/dup-gone"),
    ("other__unrelated.reviews.json", "other/unrelated"),
]:
    with open(os.path.join(gdir, fn), "w", encoding="utf-8") as fh:
        json.dump({"schema_version": 1, "repo": slug, "prs": []}, fh)

metas_del = mk_metas([
    ("/Users/nobody/old/gone-unique", "claude"),
    ("/Users/nobody/old/gone-unique", "claude"),
    ("/Users/nobody/old/dup-gone", "claude"),
    ("/Users/nobody/old/dup-gone", "claude"),
])
res_del = dr.resolve_repos(metas=metas_del, cwd=non_repo)
rev_files, _ = gh.discover_cached_github_files_for_resolved(res_del, cache_dir=cdir)
bases = [os.path.basename(p) for p in rev_files]
assert bases == ["acme__gone-unique.reviews.json"], bases
PY
then
	ok "explicit vs auto-discovery, ranking, fallback, PWD scoping, and unambiguous deleted-checkout cache"
else
	no "explicit vs auto-discovery, ranking, fallback, PWD scoping, and unambiguous deleted-checkout cache"
fi

# 3. sync-github scope parity, 15m window-aware TTL, --force, and --best-effort per-repo isolation.
FAKE_BIN="${TMP}/fake-bin"
GH_CALLS="${TMP}/gh-calls.log"
mkdir -p "${FAKE_BIN}"
: >"${GH_CALLS}"
cat >"${FAKE_BIN}/gh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"${GH_CALLS_LOG}"
if [ "${1:-}" = "auth" ] && [ "${2:-}" = "status" ]; then
	exit 0
fi
if [ "${1:-}" = "api" ] && [ "${2:-}" = "graphql" ]; then
	owner=""
	name=""
	for arg in "$@"; do
		case "${arg}" in
		owner=*) owner="${arg#owner=}" ;;
		name=*) name="${arg#name=}" ;;
		esac
	done
	if [ "${name}" = "gamma-unsynced" ]; then
		echo "SAML SSO authorization required for org" >&2
		exit 1
	fi
	printf '{"data":{"repository":{"pullRequests":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}}\n'
	exit 0
fi
if [ "${1:-}" = "issue" ] && [ "${2:-}" = "list" ]; then
	printf '[]\n'
	exit 0
fi
exit 0
SH
chmod +x "${FAKE_BIN}/gh"

SYNC_CACHE="${TMP}/sync-cache"
mkdir -p "${SYNC_CACHE}/meta"
NOW_EP="$(python3 -B -c 'import time; print(int(time.time()))')"
python3 -B - "${SYNC_CACHE}/meta" "${ALPHA}" "${BETA}" "${GAMMA}" "${NOW_EP}" <<'PY'
import json, os, sys
md, alpha, beta, gamma, now = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4], int(sys.argv[5])
for rname, rpath, h, cnt in [
    ("a", alpha, "claude", 3),
    ("g", gamma, "claude", 2),
    ("b", beta, "codex", 2),
]:
    for i in range(cnt):
        sid = f"sync-{rname}-{i}"
        with open(os.path.join(md, f"{h}__{sid}.json"), "w", encoding="utf-8") as fh:
            json.dump({
                "meta_version": 13, "id": sid, "harness": h,
                "project": rpath, "first_epoch": now - 1000, "last_epoch": now - 500, "source_mtime": now - 500,
                "prompts": 2, "tool_calls": 5, "errors": {},
            }, fh)
PY

if (
	export PATH="${FAKE_BIN}:${PATH}"
	export GH_CALLS_LOG="${GH_CALLS}"

	# 3a. Auto-discovery + per-repo isolation under --best-effort: gamma fails SSO without aborting alpha or beta!
	out1="$(cd "${NON_REPO}" && bash "${DEBRIEF}" sync-github --days 30 --cache-dir "${SYNC_CACHE}" --best-effort)"
	# 3b. Immediate repeat within 15m TTL returns cached_fresh for alpha & beta (zero new graphql calls for them!)
	: >"${GH_CALLS}"
	out2="$(cd "${NON_REPO}" && bash "${DEBRIEF}" sync-github --days 7 --cache-dir "${SYNC_CACHE}" --repo "${ALPHA}" --repo "${BETA}" --best-effort)"
	calls_fresh="$(wc -l <"${GH_CALLS}" | tr -d ' ')"
	# 3c. Wider window (--days 90) bypasses 30d cache and fetches remotely
	: >"${GH_CALLS}"
	out3="$(cd "${NON_REPO}" && bash "${DEBRIEF}" sync-github --days 90 --cache-dir "${SYNC_CACHE}" --repo "${ALPHA}" --best-effort)"
	calls_wide="$(wc -l <"${GH_CALLS}" | tr -d ' ')"
	# 3d. --all-time bypasses 90d cache; second --all-time hits cached_fresh; --force bypasses TTL
	out4="$(cd "${NON_REPO}" && bash "${DEBRIEF}" sync-github --all-time --cache-dir "${SYNC_CACHE}" --repo "${ALPHA}" --best-effort)"
	: >"${GH_CALLS}"
	out5="$(cd "${NON_REPO}" && bash "${DEBRIEF}" sync-github --all-time --cache-dir "${SYNC_CACHE}" --repo "${ALPHA}" --best-effort)"
	calls_at_fresh="$(wc -l <"${GH_CALLS}" | tr -d ' ')"
	: >"${GH_CALLS}"
	out6="$(cd "${NON_REPO}" && bash "${DEBRIEF}" sync-github --all-time --force --cache-dir "${SYNC_CACHE}" --repo "${ALPHA}" --best-effort)"
	calls_force="$(wc -l <"${GH_CALLS}" | tr -d ' ')"
	# 3e. Scope flag parity: --harness codex discovers ONLY beta
	out7="$(cd "${NON_REPO}" && bash "${DEBRIEF}" sync-github --days 30 --harness codex --cache-dir "${SYNC_CACHE}" --best-effort)"

	# 3f. --all-time --days 7 exits 2
	set +e
	bash "${DEBRIEF}" sync-github --all-time --days 7 --cache-dir "${SYNC_CACHE}" >/dev/null 2>&1
	rc_conflict=$?
	set -e
	[ "${rc_conflict}" -eq 2 ]

	python3 -B - "${out1}" "${out2}" "${calls_fresh}" "${out3}" "${calls_wide}" "${out4}" "${out5}" "${calls_at_fresh}" "${out6}" "${calls_force}" "${out7}" <<'PY'
import json, sys
o1 = json.loads(sys.argv[1])
o2 = json.loads(sys.argv[2])
calls_fresh = int(sys.argv[3])
o3 = json.loads(sys.argv[4])
calls_wide = int(sys.argv[5])
o4 = json.loads(sys.argv[6])
o5 = json.loads(sys.argv[7])
calls_at_fresh = int(sys.argv[8])
o6 = json.loads(sys.argv[9])
calls_force = int(sys.argv[10])
o7 = json.loads(sys.argv[11])

by_r1 = {r["repo"]: r for r in o1["repos"]}
assert by_r1["acme/alpha-app"]["status"] == "synced", o1
assert by_r1["acme/beta-app"]["status"] == "synced", o1
assert by_r1["acme/gamma-unsynced"]["status"] == "failed" and by_r1["acme/gamma-unsynced"].get("error"), o1

by_r2 = {r["repo"]: r for r in o2["repos"]}
assert by_r2["acme/alpha-app"]["status"] == "cached_fresh", o2
assert by_r2["acme/beta-app"]["status"] == "cached_fresh", o2
assert calls_fresh == 0, f"expected 0 gh calls on fresh cache, got {calls_fresh}"

assert o3["repos"][0]["status"] == "synced" and calls_wide > 0, (o3, calls_wide)
assert o4["repos"][0]["status"] == "synced", o4
assert o5["repos"][0]["status"] == "cached_fresh" and calls_at_fresh == 0, (o5, calls_at_fresh)
assert o6["repos"][0]["status"] == "synced" and calls_force > 0, (o6, calls_force)

assert [r["repo"] for r in o7["repos"]] == ["acme/beta-app"], o7
PY
)
then
	ok "sync-github scope parity, window-aware 15m TTL, --force, and --best-effort per-repo isolation"
else
	no "sync-github scope parity, window-aware 15m TTL, --force, and --best-effort per-repo isolation"
fi

# 4. Worktree-aware concurrent git stats + repo-scoped changepoints (zero cross-repo leakage) + cross-repo skill collisions.
T_OLD="$((NOW_EP - 10 * 86400))"
T_EDIT="$((NOW_EP - 2 * 86400))"

mkdir -p "${ALPHA}/skills/shared-deploy" "${ALPHA}/hooks" "${BETA}/skills/shared-deploy" "${HOME}/.claude/skills/global-helper"
printf -- '---\nname: shared-deploy\ndescription: Use when deploying alpha service.\n---\n# alpha v1\n' >"${ALPHA}/skills/shared-deploy/SKILL.md"
printf '#!/usr/bin/env bash\nexit 1\n' >"${ALPHA}/hooks/guard.sh"
GIT_AUTHOR_DATE="${T_OLD} +0000" GIT_COMMITTER_DATE="${T_OLD} +0000" git -C "${ALPHA}" add skills hooks
GIT_AUTHOR_DATE="${T_OLD} +0000" GIT_COMMITTER_DATE="${T_OLD} +0000" git -C "${ALPHA}" commit -q -m "alpha v1"

printf -- '---\nname: shared-deploy\ndescription: Use when deploying alpha service v2.\n---\n# alpha v2 fixed\n' >"${ALPHA}/skills/shared-deploy/SKILL.md"
printf '#!/usr/bin/env bash\nexit 0\n' >"${ALPHA}/hooks/guard.sh"
GIT_AUTHOR_DATE="${T_EDIT} +0000" GIT_COMMITTER_DATE="${T_EDIT} +0000" git -C "${ALPHA}" add skills hooks
GIT_AUTHOR_DATE="${T_EDIT} +0000" GIT_COMMITTER_DATE="${T_EDIT} +0000" git -C "${ALPHA}" commit -q -m "alpha v2 fix"

# Beta has same-named repo-local skill (collision!) edited OLD (not in window), NO hooks edit
printf -- '---\nname: shared-deploy\ndescription: Use when deploying beta service.\n---\n# beta v1\n' >"${BETA}/skills/shared-deploy/SKILL.md"
GIT_AUTHOR_DATE="${T_OLD} +0000" GIT_COMMITTER_DATE="${T_OLD} +0000" git -C "${BETA}" add -A
GIT_AUTHOR_DATE="${T_OLD} +0000" GIT_COMMITTER_DATE="${T_OLD} +0000" git -C "${BETA}" commit -q -m "beta v1"

# User-global skill under ~/.claude/skills/global-helper (mtime set to T_EDIT)
printf -- '---\nname: global-helper\ndescription: Use when running global workflow checks.\n---\n# global\n' >"${HOME}/.claude/skills/global-helper/SKILL.md"
python3 -B -c 'import os, sys; os.utime(sys.argv[1], (int(sys.argv[2]), int(sys.argv[2])))' "${HOME}/.claude/skills/global-helper/SKILL.md" "${T_EDIT}"

if python3 -B - "${LIB}" "${ALPHA}" "${ALPHA_WT}" "${BETA}" "${TMP}/nonexistent-repo" "${T_EDIT}" <<'PY'
import os, sys
sys.path.insert(0, sys.argv[1])
from debrief_hooks import _collect_git_stats, collect_git_stats_batch
from debrief_changepoints import compute_changepoint_impact, discover_changepoints
from debrief_skill_costs import load_skill_sizes, summarize_skill_collisions
from debrief_evidence import load_skill_inventory

alpha, alpha_wt, beta, missing_rp, t_edit = sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5], int(sys.argv[6])

# (a) Worktree .git file succeeds & batch deduplicates main + worktree while preserving explicit unreadable path
st_wt = _collect_git_stats(alpha_wt, "")
assert not st_wt.get("unreadable") and st_wt["commits"] >= 1 and st_wt["name"] == "alpha-app", st_wt
batch = collect_git_stats_batch([alpha, alpha_wt, beta, missing_rp], "")
assert len(batch) == 3, batch
assert [b["name"] for b in batch] == ["alpha-app", "beta-app", "nonexistent-repo"], batch
assert batch[2].get("unreadable") is True, batch[2]

# (b) Repo-scoped changepoints: alpha edit affects ONLY alpha sessions (ZERO leakage from beta sessions!)
t_pre = t_edit - 3 * 86400
t_post = t_edit + 1 * 86400
metas = []
# Alpha: 6 pre-edit (5 errors, 2 hook fails) -> 6 post-edit (0 errors, 0 hook fails) => IMPROVED!
for i in range(6):
    metas.append({
        "id": f"a-pre-{i}", "harness": "claude", "project": alpha,
        "first_epoch": t_pre, "last_epoch": t_pre + 60, "errors": {"Bash": 5},
        "hook_health": {"failed": {"guard.sh": 2}}, "skill_loads": ["shared-deploy", "global-helper"],
    })
    metas.append({
        "id": f"a-post-{i}", "harness": "claude", "project": alpha,
        "first_epoch": t_post, "last_epoch": t_post + 60, "errors": {},
        "hook_health": {}, "skill_loads": ["shared-deploy", "global-helper"],
    })
# Beta: 6 post-edit sessions with MASSIVE errors (20 errs, 5 hook fails) — must NOT leak into alpha's changepoints!
for i in range(6):
    metas.append({
        "id": f"b-post-{i}", "harness": "claude", "project": beta,
        "first_epoch": t_post, "last_epoch": t_post + 60, "errors": {"Bash": 20},
        "hook_health": {"failed": {"guard.sh": 5}}, "skill_loads": ["shared-deploy", "global-helper"],
    })

cp_raw = discover_changepoints(repo_paths=[alpha, beta])
colls = {}
sizes = load_skill_sizes(repo_paths=[alpha, beta], collisions_out=colls)
cp = compute_changepoint_impact(metas, [], sizes, cp_raw)

# Alpha repo-local skill & hooks saw ONLY alpha's 6 pre + 6 post sessions (0 post errors!), NOT beta's 6 sessions!
sd_cp = cp["skills"]["shared-deploy"]
assert sd_cp["pre"]["loads"] == 6 and sd_cp["post"]["loads"] == 6, sd_cp
assert sd_cp["post"]["errors_per_session"] == 0.0 and sd_cp["verdict"] == "improved", sd_cp
assert cp["hooks"]["pre"]["sessions"] == 6 and cp["hooks"]["post"]["sessions"] == 6, cp["hooks"]
assert cp["hooks"]["post"]["hook_problems_per_session"] == 0.0 and cp["hooks"]["verdict"] == "improved", cp["hooks"]

# Global ~/.claude/skills/global-helper saw ALL sessions across BOTH alpha and beta (6 pre + 12 post)!
gh_cp = cp["skills"]["global-helper"]
assert gh_cp["pre"]["loads"] == 6 and gh_cp["post"]["loads"] == 12, gh_cp

# (c) Cross-repo skill collisions exposed explicitly in both skill_costs & skill_inventory
csum = summarize_skill_collisions(colls, repo_paths=[alpha, beta])
assert "shared-deploy" in csum and csum["shared-deploy"]["cross_repo"] is True, csum
assert csum["shared-deploy"]["repos"] == ["alpha-app", "beta-app"], csum
inv = load_skill_inventory(repo_paths=[alpha, beta])
assert inv["shared-deploy"].get("cross_repo_collision") is True, inv["shared-deploy"]
assert inv["shared-deploy"].get("collision_repos") == ["alpha-app", "beta-app"], inv["shared-deploy"]
PY
then
	ok "worktree git stats, repo-scoped changepoints (zero cross-repo leakage), global skill CPs, and cross-repo skill collisions"
else
	no "worktree git stats, repo-scoped changepoints, global skill CPs, and cross-repo skill collisions"
fi

# 5. Full E2E multi-repo pipeline: Claude encoded paths + worktrees + multi-repo reviews + Agent Brief +
#    Dashboard surfaces (Masthead, 03 Work, 05 Skills) + Snapshot/scope_key invariants + debrief audit (0 findings)!
E2E_CACHE="${TMP}/e2e-cache"
E2E_REPORTS="${TMP}/e2e-reports"
E2E_LOG="${TMP}/e2e-hooks.jsonl"
mkdir -p "${E2E_CACHE}/meta" "${E2E_CACHE}/facets" "${E2E_CACHE}/github" "${E2E_REPORTS}"
: >"${E2E_LOG}"

ENC_ALPHA="-$(python3 -B -c 'import os, sys; print(os.path.realpath(sys.argv[1]).lstrip("/").replace("/", "-"))' "${ALPHA}")"
ENC_ALPHA_WT="-$(python3 -B -c 'import os, sys; print(os.path.realpath(sys.argv[1]).lstrip("/").replace("/.", "--").replace("/", "-"))' "${ALPHA_WT}")"

python3 -B - "${E2E_CACHE}" "${ENC_ALPHA}" "${ENC_ALPHA_WT}" "${BETA}" "${GAMMA}" "${LOCAL_ONLY}" "${NOW_EP}" <<'PY'
import datetime, json, os, sys
cdir, enc_alpha, enc_wt, beta, gamma, local_only, now = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5], sys.argv[6], int(sys.argv[7])
now_iso = datetime.datetime.fromtimestamp(now - 100, tz=datetime.timezone.utc).isoformat()
t_pre_iso = datetime.datetime.fromtimestamp(now - 3600, tz=datetime.timezone.utc).isoformat()

def wm(k, d):
    with open(os.path.join(cdir, "meta", f"{k}.json"), "w", encoding="utf-8") as fh:
        json.dump(d, fh)

# Alpha sessions: Claude hyphen-encoded main path + Claude .claude/worktrees path (both join to acme/alpha-app!)
wm("claude__a1", {
    "meta_version": 13, "id": "a1", "harness": "claude",
    "project": enc_alpha, "branch": "feat/alpha-fix", "commit": "1111aaaa2222",
    "first_ts": t_pre_iso, "last_ts": now_iso, "first_epoch": now - 3600, "last_epoch": now - 1800, "source_mtime": now - 1800,
    "prompts": 4, "tool_calls": 18, "errors": {"Bash": 2}, "error_categories": {"Command Failed": 2},
    "skill_loads": ["shared-deploy"], "tokens_in": 10000, "tokens_out": 2000, "tokens_in_total": 10000,
})
wm("claude__a2", {
    "meta_version": 13, "id": "a2", "harness": "claude",
    "project": enc_wt, "branch": "feat/alpha-wt", "commit": "3333bbbb4444",
    "first_ts": t_pre_iso, "last_ts": now_iso, "first_epoch": now - 3500, "last_epoch": now - 1700, "source_mtime": now - 1700,
    "prompts": 3, "tool_calls": 12, "errors": {},
    "skill_loads": ["shared-deploy"], "tokens_in": 8000, "tokens_out": 1500, "tokens_in_total": 8000,
})
# Beta sessions (2)
for i in range(2):
    wm(f"codex__b{i}", {
        "meta_version": 13, "id": f"b{i}", "harness": "codex",
        "project": beta, "branch": "fix/beta-race" if i == 0 else "main", "commit": "5555cccc6666" if i == 0 else "7777dddd8888",
        "first_ts": t_pre_iso, "last_ts": now_iso, "first_epoch": now - 3400, "last_epoch": now - 1600, "source_mtime": now - 1600,
        "prompts": 3, "tool_calls": 14, "errors": {"Edit": 1}, "error_categories": {"Edit Failed": 1},
        "skill_loads": ["global-helper"], "tokens_in": 9000, "tokens_out": 1800, "tokens_in_total": 9000,
    })
# Gamma sessions (2) — active GitHub repo with NO synced reviews cache (must show "not synced yet" + missing coverage!)
for i in range(2):
    wm(f"claude__g{i}", {
        "meta_version": 13, "id": f"g{i}", "harness": "claude",
        "project": gamma, "first_ts": t_pre_iso, "last_ts": now_iso,
        "first_epoch": now - 3200, "last_epoch": now - 1500, "source_mtime": now - 1500,
        "prompts": 2, "tool_calls": 6, "errors": {}, "skill_loads": [],
    })
# Local-only non-GitHub repo sessions (2) — must show "—" for PR columns
for i in range(2):
    wm(f"claude__l{i}", {
        "meta_version": 13, "id": f"l{i}", "harness": "claude",
        "project": local_only, "first_ts": t_pre_iso, "last_ts": now_iso,
        "first_epoch": now - 3100, "last_epoch": now - 1400, "source_mtime": now - 1400,
        "prompts": 2, "tool_calls": 5, "errors": {}, "skill_loads": [],
    })

# Cached PR reviews for acme/alpha-app (PR #101 & #102) and acme/beta-app (PR #201) — gamma intentionally unsynced
with open(os.path.join(cdir, "github", "acme__alpha-app.reviews.json"), "w", encoding="utf-8") as fh:
    json.dump({
        "schema_version": 1, "repo": "acme/alpha-app", "synced_at": now_iso, "days": 30,
        "prs": [
            {
                "repo": "acme/alpha-app", "number": 101, "state": "MERGED", "branch": "feat/alpha-fix",
                "created_at": now_iso, "updated_at": now_iso, "first_review_at": now_iso,
                "commits": ["1111aaaa2222"],
                "reviews": [{"reviewer_source": "reviewd", "state": "COMMENTED", "submitted_at": now_iso, "counts": {"P0": 0, "P1": 1, "P2": 0, "P3": 0}}],
                "threads": [
                    {"reviewer_source": "reviewd", "severity": "P1", "category": "evidence-overclaim", "is_advisory": False, "is_timing_noise": False, "is_repeat": False, "path": "alpha.py", "reply_count": 0, "is_resolved": False},
                ],
            },
            {
                "repo": "acme/alpha-app", "number": 102, "state": "OPEN", "branch": "feat/alpha-wt",
                "created_at": now_iso, "updated_at": now_iso, "first_review_at": now_iso,
                "commits": ["3333bbbb4444"],
                "reviews": [{"reviewer_source": "reviewd", "state": "COMMENTED", "submitted_at": now_iso, "counts": {"P0": 0, "P1": 1, "P2": 0, "P3": 0}}],
                "threads": [
                    {"reviewer_source": "reviewd", "severity": "P1", "category": "evidence-overclaim", "is_advisory": False, "is_timing_noise": False, "is_repeat": False, "path": "wt.py", "reply_count": 1, "is_resolved": True},
                ],
            },
        ],
    }, fh)

with open(os.path.join(cdir, "github", "acme__beta-app.reviews.json"), "w", encoding="utf-8") as fh:
    json.dump({
        "schema_version": 1, "repo": "acme/beta-app", "synced_at": now_iso, "days": 30,
        "prs": [
            {
                "repo": "acme/beta-app", "number": 201, "state": "OPEN", "branch": "fix/beta-race",
                "created_at": now_iso, "updated_at": now_iso, "first_review_at": now_iso,
                "commits": ["5555cccc6666"],
                "reviews": [{"reviewer_source": "chatgpt-codex", "state": "CHANGES_REQUESTED", "submitted_at": now_iso, "counts": {"P0": 0, "P1": 1, "P2": 0, "P3": 0}}],
                "threads": [
                    {"reviewer_source": "chatgpt-codex", "severity": "P1", "category": "concurrency", "is_advisory": False, "is_timing_noise": False, "is_repeat": False, "path": "lock.go", "reply_count": 0, "is_resolved": False},
                ],
            },
        ],
    }, fh)
PY

if (
	AGG_M="${TMP}/agg-multi.json"
	HTML_M="${TMP}/report-multi.html"
	SNAP_M="${TMP}/snap-multi.json"
	AGG_S="${TMP}/agg-single.json"
	HTML_S="${TMP}/report-single.html"

	# Multi-repo auto-discovery (no --repo passed!)
	(cd "${NON_REPO}" && bash "${DEBRIEF}" aggregate --days 30 --cache-dir "${E2E_CACHE}" --log "${E2E_LOG}" --out "${AGG_M}" >/dev/null)
	# Render WITHOUT --repo: must match aggregate on snapshots via meta.resolved_repos!
	(cd "${NON_REPO}" && bash "${DEBRIEF}" render --aggregate "${AGG_M}" --reports-dir "${E2E_REPORTS}" --snapshot-out "${SNAP_M}" --out "${HTML_M}" >/dev/null)
	# Audit multi-repo report -> must pass with 0 findings!
	AUDIT_M="$(bash "${DEBRIEF}" audit --aggregate "${AGG_M}" --html "${HTML_M}" --json)"

	# Single-repo explicit --repo -> audit must ALSO pass with 0 findings!
	(cd "${NON_REPO}" && bash "${DEBRIEF}" aggregate --days 30 --cache-dir "${E2E_CACHE}" --log "${E2E_LOG}" --repo "${ALPHA}" --out "${AGG_S}" >/dev/null)
	(cd "${NON_REPO}" && bash "${DEBRIEF}" render --aggregate "${AGG_S}" --no-snapshot --out "${HTML_S}" >/dev/null)
	AUDIT_S="$(bash "${DEBRIEF}" audit --aggregate "${AGG_S}" --html "${HTML_S}" --json)"

	# Snapshot & scope_key invariants + legacy basename fallback + resolved-repo shift warning
	python3 -B - "${LIB}" "${AGG_M}" "${HTML_M}" "${SNAP_M}" "${AUDIT_M}" "${AGG_S}" "${AUDIT_S}" "${ALPHA}" "${BETA}" <<'PY'
import json, re, sys
sys.path.insert(0, sys.argv[1])
from debrief_agent_brief import build_agent_brief
from debrief_diff import build_snapshot, diff_snapshots
from debrief_scope import build_scope_meta

agg_m = json.load(open(sys.argv[2], encoding="utf-8"))
html_m = open(sys.argv[3], encoding="utf-8").read()
snap_m = json.load(open(sys.argv[4], encoding="utf-8"))
audit_m = json.loads(sys.argv[5])
agg_s = json.load(open(sys.argv[6], encoding="utf-8"))
audit_s = json.loads(sys.argv[7])
alpha, beta = sys.argv[8], sys.argv[9]

# 0 audit findings on BOTH multi-repo and single-repo reports!
assert audit_m["ok"] is True and audit_m["checks_failed"] == 0, audit_m
assert audit_s["ok"] is True and audit_s["checks_failed"] == 0, audit_s

# meta.resolved_repos persisted and render snapshot matches aggregate
res_ids = [r["canonical_id"] for r in agg_m["meta"]["resolved_repos"]]
assert "acme/alpha-app" in res_ids and "acme/beta-app" in res_ids and "acme/gamma-unsynced" in res_ids, res_ids
assert "acme/alpha-app" in snap_m["repo_heads"] and "acme/beta-app" in snap_m["repo_heads"], snap_m["repo_heads"]
assert snap_m["resolved_repo_ids"] == sorted(res_ids), (snap_m["resolved_repo_ids"], res_ids)

# Dynamic auto-discovered repos are NOT hashed into scope_key; explicit --repo / --no-auto-repos ARE!
sk_auto_1 = agg_m["meta"]["scope"]["scope_key"]
sk_auto_default = build_scope_meta(agg_m["meta"]["harnesses"], None, agg_m["meta"]["since"], 30, False)["scope_key"]
assert sk_auto_1 == sk_auto_default, (sk_auto_1, sk_auto_default)
sk_explicit = agg_s["meta"]["scope"]["scope_key"]
sk_disabled = build_scope_meta(agg_m["meta"]["harnesses"], None, agg_m["meta"]["since"], 30, False, no_auto_repos=True)["scope_key"]
assert sk_explicit != sk_auto_1 and sk_disabled != sk_auto_1 and sk_explicit != sk_disabled

# Shifting resolved repo set between snapshots emits scope_warnings
snap_s = build_snapshot(agg_s)
diff_shift = diff_snapshots(snap_s, snap_m)
assert any("Resolved repos shifted" in w for w in diff_shift["scope_warnings"]), diff_shift["scope_warnings"]

# Legacy basename repo_heads fallback works during recommendation verification
legacy_prev = dict(snap_s)
legacy_prev["repo_heads"] = {"alpha-app": snap_s["repo_heads"]["acme/alpha-app"]}
legacy_diff = diff_snapshots(legacy_prev, snap_s, repo_paths=[alpha])
assert isinstance(legacy_diff, dict)

# Multi-repo PR review stats: Claude encoded path + worktree joined BOTH alpha PRs (#101 & #102) + beta PR (#201)!
rev = agg_m["review_escapes"]
assert rev["prs_reviewed"] == 3 and rev["joined_prs"] == 3, rev
assert set(rev["by_repo"].keys()) == {"acme/alpha-app", "acme/beta-app"}, rev["by_repo"]
assert rev["by_repo"]["acme/alpha-app"]["kpis"]["prs_reviewed"] == 2
assert rev["by_repo"]["acme/beta-app"]["kpis"]["prs_reviewed"] == 1
by_cat = {c["category"]: c for c in rev["by_category"]}
assert by_cat["evidence-overclaim"]["pr_refs"] == ["alpha-app#101", "alpha-app#102"], by_cat["evidence-overclaim"]
assert by_cat["evidence-overclaim"]["prs"] == [101, 102], by_cat["evidence-overclaim"]
assert by_cat["concurrency"]["pr_refs"] == ["beta-app#201"], by_cat["concurrency"]
assert rev["coverage"]["synced_count"] == 2 and rev["coverage"]["active_count"] == 3, rev["coverage"]
assert rev["coverage"]["missing_github_repos"] == ["acme/gamma-unsynced"], rev["coverage"]

# Agent Brief labels each review escape category with its OWN repo (not all repos!)
brief = build_agent_brief(agg_m)
esc_acts = {a["target"]: a for a in brief["priority_actions"] if a["kind"] == "review_escape_guard"}
assert esc_acts["pre-push check (evidence-overclaim)"]["repo"] == "acme/alpha-app", esc_acts
assert esc_acts["pre-push check (concurrency)"]["repo"] == "acme/beta-app", esc_acts

# Masthead preserves Lines changed (...) and Merges (...) audit prefixes and shows (N repos) + title tooltip
assert "Lines changed (4 repos)" in html_m and "Merges (4 repos)" in html_m
assert 'title="' in html_m and "alpha-app" in html_m and "beta-app" in html_m

# 03 Work: unified Activity by Repository columns + unsynced ("not synced yet") + non-GitHub ("—")
assert "Commits &amp; Churn" in html_m and "PRs Reviewed" in html_m and "PRs With Bugs Caught" in html_m
assert "not synced yet" in html_m

# 05 Skills: Breakdown by Repository + Repo Filter Pills + backend-precomputed JSON slices + PR badges + coverage footer
assert "Breakdown by Repository" in html_m
assert 'class="repo-filter-bar"' in html_m and 'data-repo-filter="__all__"' in html_m
assert 'data-repo-filter="acme/alpha-app"' in html_m and 'data-repo-filter="acme/beta-app"' in html_m
m_sl = re.search(r'<script type="application/json" id="debrief-review-slices">(.*?)</script>', html_m, re.S)
assert m_sl, "missing debrief-review-slices JSON"
slices = json.loads(m_sl.group(1))
assert set(slices.keys()) == {"__all__", "acme/alpha-app", "acme/beta-app"}, slices.keys()
assert '<span class="pr-badge">alpha-app#101</span>' in html_m
assert '<span class="pr-badge">beta-app#201</span>' in html_m
assert "data-review-foot-main" in html_m and "data-review-foot-cov" in html_m
assert "Coverage: 2 of 3 active GitHub repos synced; missing: acme/gamma-unsynced." in html_m
PY
)
then
	ok "multi-repo E2E reviews, Agent Brief per-category repo tags, dashboard surfaces, snapshot invariants, and 0-finding audit"
else
	no "multi-repo E2E reviews, Agent Brief per-category repo tags, dashboard surfaces, snapshot invariants, and 0-finding audit"
fi

# 6. Adversarial regression guards:
#    - session_matches_repo_slug cross-repo prefix & cross-org rejection
#    - is_cache_fresh --since vs --days window coverage & --out-papercuts bypass
#    - _decode_encoded_tail symlink-loop & pathological backtracking time bounds
#    - --harness narrowing scope excludes unrelated $PWD repo (aggregate + sync-github)
#    - bare local repo + 2 linked worktrees share identical canonical_id
#    - compute_changepoint_impact preserves global_hooks alongside repo-local hooks
APP_BASE="${REPOS_ROOT}/app"
APP_WEB="${REPOS_ROOT}/app-web"
OTHERORG_APP="${REPOS_ROOT}/otherorg/app"
init_repo "${APP_BASE}" "https://github.com/acme/app.git"
init_repo "${APP_WEB}" "https://github.com/acme/app-web.git"
init_repo "${OTHERORG_APP}" "https://github.com/otherorg/app.git"

BARE_WT_2="${REPOS_ROOT}/bare-svc-wt-2"
git -C "${BARE_REPO}" worktree add -q -b feat/wt2 "${BARE_WT_2}" main

SYMLOOP_DIR="${TMP}/symloop"
mkdir -p "${SYMLOOP_DIR}"
ln -s . "${SYMLOOP_DIR}/a"
ln -s . "${SYMLOOP_DIR}/a-a"

GLOBAL_HOOKS_DIR="${HOME}/.claude/hooks"
mkdir -p "${GLOBAL_HOOKS_DIR}"
printf '#!/usr/bin/env bash\nexit 0\n' >"${GLOBAL_HOOKS_DIR}/global-guard.sh"
T_GLOBAL_HOOK="$((T_EDIT + 3600))"
python3 -B -c 'import os, sys; os.utime(sys.argv[1], (int(sys.argv[2]), int(sys.argv[2])))' "${GLOBAL_HOOKS_DIR}/global-guard.sh" "${T_GLOBAL_HOOK}"

if (
	export PATH="${FAKE_BIN}:${PATH}"
	export GH_CALLS_LOG="${GH_CALLS}"

	# 6a. sync-github --since (1d ago) stores days=None and is NOT fresh for --days 30;
	#     --out-papercuts writes file even when default review cache is fresh!
	YESTERDAY="$(python3 -B -c 'import datetime; print((datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(days=1)).date().isoformat())')"
	SYNC_REG_CACHE="${TMP}/sync-reg-cache"
	mkdir -p "${SYNC_REG_CACHE}/meta"
	: >"${GH_CALLS}"
	out_since="$(cd "${NON_REPO}" && bash "${DEBRIEF}" sync-github --since "${YESTERDAY}" --cache-dir "${SYNC_REG_CACHE}" --repo "${ALPHA}" --best-effort)"
	: >"${GH_CALLS}"
	out_30d="$(cd "${NON_REPO}" && bash "${DEBRIEF}" sync-github --days 30 --cache-dir "${SYNC_REG_CACHE}" --repo "${ALPHA}" --best-effort)"
	calls_30d="$(wc -l <"${GH_CALLS}" | tr -d ' ')"

	# Now 30d default cache is fresh; passing --out-papercuts alone MUST still write the file!
	OUT_PC_ONLY="${TMP}/custom-papercuts.json"
	: >"${GH_CALLS}"
	out_pc="$(cd "${NON_REPO}" && bash "${DEBRIEF}" sync-github --days 30 --cache-dir "${SYNC_REG_CACHE}" --repo "${ALPHA}" --out-papercuts "${OUT_PC_ONLY}" --best-effort)"

	# 6b. Running aggregate / sync-github with --harness codex from $PWD=ALPHA (claude-only) MUST exclude alpha!
	AGG_CODEX="${TMP}/agg-codex-pwd.json"
	(cd "${ALPHA}" && bash "${DEBRIEF}" aggregate --days 30 --harness codex --cache-dir "${SYNC_CACHE}" --log "${E2E_LOG}" --out "${AGG_CODEX}" >/dev/null)
	out_sync_codex="$(cd "${ALPHA}" && bash "${DEBRIEF}" sync-github --days 30 --harness codex --cache-dir "${SYNC_CACHE}" --best-effort)"

	python3 -B - "${LIB}" "${APP_BASE}" "${APP_WEB}" "${OTHERORG_APP}" "${BARE_REPO}" "${BARE_WT}" "${BARE_WT_2}" "${SYMLOOP_DIR}" "${SYNC_REG_CACHE}" "${OUT_PC_ONLY}" "${out_since}" "${out_30d}" "${calls_30d}" "${out_pc}" "${AGG_CODEX}" "${out_sync_codex}" "${ALPHA}" "${T_EDIT}" "${T_GLOBAL_HOOK}" <<'PY'
import datetime, json, os, sys, time
sys.path.insert(0, sys.argv[1])
import debrief_repos as dr
import debrief_github as gh
from debrief_changepoints import compute_changepoint_impact, discover_changepoints

(
    app_base, app_web, otherorg_app, bare_repo, bare_wt1, bare_wt2,
    symloop_dir, sync_reg_cache, out_pc_only, out_since_s, out_30d_s,
    calls_30d_s, out_pc_s, agg_codex_p, out_sync_codex_s, alpha, t_edit_s, t_gh_s,
) = sys.argv[2:20]
t_edit, t_gh = int(t_edit_s), int(t_gh_s)
dr.clear_caches()

# (1) session_matches_repo_slug rejects acme/app-web and otherorg/app when matching acme/app
assert dr.session_matches_repo_slug({"project": app_base}, "acme/app") is True
assert dr.session_matches_repo_slug({"project": app_web}, "acme/app") is False
assert dr.session_matches_repo_slug({"project": otherorg_app}, "acme/app") is False
# Deleted-checkout fallback also rejects prefix collisions (app-web, app_docs) while allowing worktree suffixes
assert dr.session_matches_repo_slug({"project": "/Users/nobody/deleted/app-web"}, "acme/app") is False
assert dr.session_matches_repo_slug({"project": "/Users/nobody/deleted/app_docs"}, "acme/app") is False
assert dr.session_matches_repo_slug({"project": "/Users/nobody/deleted/app-wt-fix"}, "acme/app") is True
assert dr.session_matches_repo_slug({"project": "/Users/nobody/deleted/app/.claude/worktrees/feat"}, "acme/app") is True

# (2) is_cache_fresh window coverage: --since (1d ago) is NOT fresh for --days 30
rev_p, _ = gh.cache_paths_for_slug("acme/alpha-app", sync_reg_cache)
o_since = json.loads(out_since_s)
o_30d = json.loads(out_30d_s)
o_pc = json.loads(out_pc_s)
assert o_since["repos"][0]["status"] == "synced", o_since
assert o_30d["repos"][0]["status"] == "synced" and int(calls_30d_s) > 0, (o_30d, calls_30d_s)
assert o_pc["repos"][0]["status"] == "synced" and os.path.isfile(out_pc_only), (o_pc, out_pc_only)

# Direct unit check of is_cache_fresh with --since 1d ago -> days=None vs --days 30
tmp_rev = os.path.join(sync_reg_cache, "since-unit.reviews.json")
now_utc = datetime.datetime.now(datetime.timezone.utc)
yday = (now_utc - datetime.timedelta(days=1)).date().isoformat()
with open(tmp_rev, "w", encoding="utf-8") as fh:
    json.dump({
        "schema_version": 1, "repo": "acme/alpha-app",
        "synced_at": now_utc.isoformat(), "since": yday, "days": None, "all_time": False, "prs": [],
    }, fh)
fresh_30, _ = gh.is_cache_fresh(tmp_rev, requested_days=30, all_time=False, since_str="")
fresh_1, _ = gh.is_cache_fresh(tmp_rev, requested_days=1, all_time=False, since_str="")
assert fresh_30 is False, "1-day --since cache must NOT satisfy --days 30"
assert fresh_1 is True, "1-day --since cache should satisfy --days 1"

# (3) _decode_encoded_tail terminates fast on symlink loops AND pathological custom isdir_fn
loop_prefix = os.path.realpath(symloop_dir).lstrip("/").replace("/", "-")
loop_body = loop_prefix + "-" + "-".join(["a"] * 40) + "-missing"
t0 = time.monotonic()
res_loop = dr._decode_encoded_tail(loop_body, os.path.isdir, allow_listdir=True)
dt_loop = time.monotonic() - t0
assert res_loop == "" and dt_loop < 2.0, (res_loop, dt_loop)

patho_body = "-".join(["a"] * 40) + "-missing"
t1 = time.monotonic()
res_patho = dr._decode_encoded_tail(patho_body, lambda p: not p.endswith("missing"), allow_listdir=False)
dt_patho = time.monotonic() - t1
assert res_patho == "" and dt_patho < 2.0, (res_patho, dt_patho)

# (4) --harness codex from $PWD=alpha (claude-only) excludes alpha in BOTH aggregate & sync-github
agg_codex = json.load(open(agg_codex_p, encoding="utf-8"))
codex_repo_ids = [r["canonical_id"] for r in agg_codex["meta"]["resolved_repos"]]
assert codex_repo_ids == ["acme/beta-app"], codex_repo_ids
sync_codex = json.loads(out_sync_codex_s)
assert [r["repo"] for r in sync_codex["repos"]] == ["acme/beta-app"], sync_codex

# (5) Bare repo and two linked worktrees share the exact same canonical_id
g_bare = dr.resolve_git_repo(bare_repo)
g_wt1 = dr.resolve_git_repo(bare_wt1)
g_wt2 = dr.resolve_git_repo(bare_wt2)
assert g_bare and g_wt1 and g_wt2, (g_bare, g_wt1, g_wt2)
assert g_bare["canonical_id"] == g_wt1["canonical_id"] == g_wt2["canonical_id"], (g_bare, g_wt1, g_wt2)
assert os.path.realpath(g_wt1["path"]) == os.path.realpath(bare_wt1)
assert os.path.realpath(g_wt2["path"]) == os.path.realpath(bare_wt2)

# (6) compute_changepoint_impact preserves global_hooks alongside repo-local hooks
cp_raw = discover_changepoints(repo_paths=[alpha])
t_pre = t_edit - 3 * 86400
t_post = t_gh + 3600
metas_gh = []
for i in range(6):
    metas_gh.append({
        "id": f"gh-pre-{i}", "harness": "claude", "project": alpha,
        "first_epoch": t_pre, "last_epoch": t_pre + 60, "hook_health": {"failed": {"guard.sh": 2}},
    })
    metas_gh.append({
        "id": f"gh-post-{i}", "harness": "claude", "project": alpha,
        "first_epoch": t_post, "last_epoch": t_post + 60, "hook_health": {},
    })
cp_res = compute_changepoint_impact(metas_gh, [], {}, cp_raw)
assert cp_res["hooks_by_repo"], cp_res
assert cp_res["global_hooks"] is not None and cp_res["global_hooks"]["scope"] == "global", cp_res
assert cp_res["hooks"]["scope"] == "global", cp_res["hooks"]
PY
)
then
	ok "adversarial regressions: slug isolation, since/days TTL & out-papercuts, decode bounds, harness PWD scope, bare canonical_id, global_hooks"
else
	no "adversarial regressions: slug isolation, since/days TTL & out-papercuts, decode bounds, harness PWD scope, bare canonical_id, global_hooks"
fi

# 7. PR #63 review regressions:
#    - 15m TTL age bound (>900s expired) & future clock skew (>60s) unit + E2E sync-github proof
#    - Ambiguous short-name repos (org-a/api & org-b/api) in repo_stats & render_repo_activity_section
#    - Unresolved/deleted-path fail-closed guard when same-name repos exist across orgs (session_matches_repo_slug & debrief_reviews)
#    - Canonical repo identity for same-basename cross-repo skill collisions (a/foo vs b/foo)
#    - ThreadPoolExecutor per-repo exception isolation in collect_git_stats_batch
ORG_A_API="${REPOS_ROOT}/org-a/api"
ORG_B_API="${REPOS_ROOT}/org-b/api"
init_repo "${ORG_A_API}" "https://github.com/org-a/api.git"
init_repo "${ORG_B_API}" "https://github.com/org-b/api.git"

FOO_A="${TMP}/same-base/a/foo"
FOO_B="${TMP}/same-base/b/foo"
mkdir -p "${FOO_A}/skills/dup-skill" "${FOO_B}/skills/dup-skill"
printf -- '---\nname: dup-skill\ndescription: Use when working on a/foo.\n---\n# a/foo\n' >"${FOO_A}/skills/dup-skill/SKILL.md"
printf -- '---\nname: dup-skill\ndescription: Use when working on b/foo.\n---\n# b/foo\n' >"${FOO_B}/skills/dup-skill/SKILL.md"
mkdir -p "${ORG_A_API}/skills/dup-git-skill" "${ORG_B_API}/skills/dup-git-skill"
printf -- '---\nname: dup-git-skill\ndescription: Use when working on org-a/api.\n---\n# org-a/api\n' >"${ORG_A_API}/skills/dup-git-skill/SKILL.md"
printf -- '---\nname: dup-git-skill\ndescription: Use when working on org-b/api.\n---\n# org-b/api\n' >"${ORG_B_API}/skills/dup-git-skill/SKILL.md"

if (
	export PATH="${FAKE_BIN}:${PATH}"
	export GH_CALLS_LOG="${GH_CALLS}"

	TTL_CACHE="${TMP}/ttl-age-cache"
	mkdir -p "${TTL_CACHE}/meta" "${TTL_CACHE}/github"
	# Seed initial 30d sync for ALPHA
	: >"${GH_CALLS}"
	bash "${DEBRIEF}" sync-github --days 30 --cache-dir "${TTL_CACHE}" --repo "${ALPHA}" --best-effort >/dev/null
	REV_ALPHA="${TTL_CACHE}/github/acme__alpha-app.reviews.json"

	# Backdate to 60s ago (still fresh within 900s TTL, unchanged 30d window) -> cached_fresh & 0 gh calls
	python3 -B - "${REV_ALPHA}" "-60" <<'PY'
import datetime, json, sys
p, delta_s = sys.argv[1], int(sys.argv[2])
d = json.load(open(p, encoding="utf-8"))
d["synced_at"] = (datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(seconds=delta_s)).isoformat()
with open(p, "w", encoding="utf-8") as fh:
    json.dump(d, fh)
PY
	: >"${GH_CALLS}"
	out_ttl_fresh="$(cd "${NON_REPO}" && bash "${DEBRIEF}" sync-github --days 30 --cache-dir "${TTL_CACHE}" --repo "${ALPHA}" --best-effort)"
	calls_ttl_fresh="$(wc -l <"${GH_CALLS}" | tr -d ' ')"

	# Backdate to 1000s ago (>900s TTL, unchanged 30d window) -> MUST refetch (synced & >0 gh calls)
	python3 -B - "${REV_ALPHA}" "-1000" <<'PY'
import datetime, json, sys
p, delta_s = sys.argv[1], int(sys.argv[2])
d = json.load(open(p, encoding="utf-8"))
d["synced_at"] = (datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(seconds=delta_s)).isoformat()
with open(p, "w", encoding="utf-8") as fh:
    json.dump(d, fh)
PY
	: >"${GH_CALLS}"
	out_ttl_stale="$(cd "${NON_REPO}" && bash "${DEBRIEF}" sync-github --days 30 --cache-dir "${TTL_CACHE}" --repo "${ALPHA}" --best-effort)"
	calls_ttl_stale="$(wc -l <"${GH_CALLS}" | tr -d ' ')"

	python3 -B - "${LIB}" "${TMP}" "${ALPHA}" "${BETA}" "${ORG_A_API}" "${ORG_B_API}" "${FOO_A}" "${FOO_B}" "${TTL_CACHE}" "${out_ttl_fresh}" "${calls_ttl_fresh}" "${out_ttl_stale}" "${calls_ttl_stale}" <<'PY'
import datetime, json, os, re, sys
sys.path.insert(0, sys.argv[1])
import debrief_github as gh
import debrief_hooks as dh
import debrief_insights as di
import debrief_repos as dr
import debrief_reviews as rv
from debrief_evidence import load_skill_inventory
from debrief_skill_costs import load_skill_sizes, summarize_skill_collisions

(
    tmp, alpha, beta, org_a_api, org_b_api, foo_a, foo_b, ttl_cache,
    out_ttl_fresh_s, calls_ttl_fresh_s, out_ttl_stale_s, calls_ttl_stale_s,
) = sys.argv[2:14]
dr.clear_caches()

# 7a. 15m TTL age bound (>900s expired) + future clock skew (>60s) unit + E2E sync-github
now_dt = datetime.datetime.now(datetime.timezone.utc)
now_ep = now_dt.timestamp()
since_30 = (now_dt - datetime.timedelta(days=30)).date().isoformat()
unit_cache = os.path.join(ttl_cache, "ttl-unit.reviews.json")

def _write_ttl(offset_s):
    with open(unit_cache, "w", encoding="utf-8") as fh:
        json.dump({
            "schema_version": 1,
            "repo": "acme/alpha-app",
            "synced_at": (now_dt + datetime.timedelta(seconds=offset_s)).isoformat(),
            "since": since_30,
            "days": 30,
            "all_time": False,
            "prs": [],
        }, fh)

_write_ttl(-60)
is_ok, cached_obj = gh.is_cache_fresh(unit_cache, requested_days=30, now_epoch=now_ep)
assert is_ok is True and isinstance(cached_obj, dict), (is_ok, cached_obj)

_write_ttl(-1000)
assert gh.is_cache_fresh(unit_cache, requested_days=30, now_epoch=now_ep) == (False, None)

_write_ttl(120)
assert gh.is_cache_fresh(unit_cache, requested_days=30, now_epoch=now_ep) == (False, None)

o_fresh = json.loads(out_ttl_fresh_s)
o_stale = json.loads(out_ttl_stale_s)
assert o_fresh["repos"][0]["status"] == "cached_fresh" and int(calls_ttl_fresh_s) == 0, (o_fresh, calls_ttl_fresh_s)
assert o_stale["repos"][0]["status"] == "synced" and int(calls_ttl_stale_s) > 0, (o_stale, calls_ttl_stale_s)

# 7b. Ambiguous short-name repos (org-a/api & org-b/api) in debrief_insights
rev_by_repo_ambig = {
    "org-a/api": {"repo": "org-a/api", "short_name": "api", "kpis": {"prs_reviewed": 3, "prs_with_real_escapes": 1, "escape_rate_pct": 33.3}},
    "org-b/api": {"repo": "org-b/api", "short_name": "api", "kpis": {"prs_reviewed": 4, "prs_with_real_escapes": 2, "escape_rate_pct": 50.0}},
    "acme/alpha-app": {"repo": "acme/alpha-app", "short_name": "alpha-app", "kpis": {"prs_reviewed": 2, "prs_with_real_escapes": 1, "escape_rate_pct": 50.0}},
}
meta_ambig = {
    "repos": [
        {"path": org_a_api, "name": "api", "canonical_id": "org-a/api", "github_slug": "org-a/api", "commits": 11, "added": 110, "deleted": 11},
        {"path": org_b_api, "name": "api", "canonical_id": "org-b/api", "github_slug": "org-b/api", "commits": 22, "added": 220, "deleted": 22},
        {"path": alpha, "name": "alpha-app", "canonical_id": "acme/alpha-app", "github_slug": "acme/alpha-app", "commits": 5, "added": 50, "deleted": 5},
    ],
    "resolved_repos": [
        {"path": org_a_api, "name": "api", "canonical_id": "org-a/api", "github_slug": "org-a/api"},
        {"path": org_b_api, "name": "api", "canonical_id": "org-b/api", "github_slug": "org-b/api"},
        {"path": alpha, "name": "alpha-app", "canonical_id": "acme/alpha-app", "github_slug": "acme/alpha-app"},
    ],
}

# Combined bare "api" row must NOT falsely attach org-a/api's git churn or PR metrics, while unambiguous alpha-app still resolves.
agg_combined = {
    "meta": meta_ambig,
    "repositories": [
        {"repo": "api", "main_sessions": 4, "total_sessions": 4, "errors": 0, "top_skills": []},
        {"repo": "alpha-app", "main_sessions": 2, "total_sessions": 2, "errors": 0, "top_skills": []},
    ],
    "review_escapes": {"repos": sorted(rev_by_repo_ambig), "by_repo": rev_by_repo_ambig},
}
html_combined = di.render_repo_activity_section(agg_combined)
m_api_row = re.search(r"<tr><td><code[^>]*>api</code></td>.*?</tr>", html_combined)
m_alpha_row = re.search(r"<tr><td><code[^>]*>alpha-app</code></td>.*?</tr>", html_combined)
assert m_api_row and m_alpha_row, html_combined
assert "11 (+110/-11)" not in m_api_row.group(0) and "22 (+220/-22)" not in m_api_row.group(0), m_api_row.group(0)
assert ">3<" not in m_api_row.group(0) and ">4<" not in m_api_row.group(0), m_api_row.group(0)
assert m_api_row.group(0).count(">—<") == 3, m_api_row.group(0)
assert "5 (+50/-5)" in m_alpha_row.group(0) and ">2<" in m_alpha_row.group(0), m_alpha_row.group(0)

# Disambiguated repo_stats + render_repo_activity_section splits org-a/api and org-b/api with exact per-repo metrics.
metas_ambig = {
    "claude__oa1": {"id": "oa1", "harness": "claude", "project": org_a_api, "prompts": 2, "tool_calls": 4, "errors": {}},
    "claude__oa2": {"id": "oa2", "harness": "claude", "project": org_a_api, "prompts": 2, "tool_calls": 4, "errors": {}},
    "claude__ob1": {"id": "ob1", "harness": "claude", "project": org_b_api, "prompts": 3, "tool_calls": 6, "errors": {}},
    "claude__al1": {"id": "al1", "harness": "claude", "project": alpha, "prompts": 1, "tool_calls": 2, "errors": {}},
}
repos_disambig = di.repo_stats(metas_ambig, set(), resolved_repos=meta_ambig["resolved_repos"])
repo_names_disambig = {r["repo"] for r in repos_disambig}
assert repo_names_disambig == {"org-a/api", "org-b/api", "alpha-app"}, repos_disambig
html_disambig = di.render_repo_activity_section({
    "meta": meta_ambig,
    "repositories": repos_disambig,
    "review_escapes": {"repos": sorted(rev_by_repo_ambig), "by_repo": rev_by_repo_ambig},
})
m_oa = re.search(r"<tr><td><code[^>]*>org-a/api</code></td>.*?</tr>", html_disambig)
m_ob = re.search(r"<tr><td><code[^>]*>org-b/api</code></td>.*?</tr>", html_disambig)
assert m_oa and m_ob, html_disambig
assert "11 (+110/-11)" in m_oa.group(0) and ">3<" in m_oa.group(0), m_oa.group(0)
assert "22 (+220/-22)" in m_ob.group(0) and ">4<" in m_ob.group(0), m_ob.group(0)

# 7c. Unresolved/deleted path fails closed when same-name repos exist across orgs
deleted_api_meta = {"id": "del1", "harness": "claude", "project": "/Users/nobody/deleted/api", "branch": "feat/shared"}
assert dr.session_matches_repo_slug(deleted_api_meta, "org-a/api", ambiguous_repo_names={"api"}) is False
assert dr.session_matches_repo_slug(deleted_api_meta, "org-b/api", ambiguous_repo_names={"api"}) is False
assert dr.session_matches_repo_slug(deleted_api_meta, "org-a/api") is True
assert dr.session_matches_repo_slug({"project": org_a_api}, "org-a/api", ambiguous_repo_names={"api"}) is True
assert dr.session_matches_repo_slug({"project": org_a_api}, "org-b/api", ambiguous_repo_names={"api"}) is False

rev_a_path = os.path.join(tmp, "org-a__api.reviews.json")
rev_b_path = os.path.join(tmp, "org-b__api.reviews.json")
now_iso = now_dt.isoformat()
for path, slug, num in [(rev_a_path, "org-a/api", 10), (rev_b_path, "org-b/api", 20)]:
    with open(path, "w", encoding="utf-8") as fh:
        json.dump({
            "schema_version": 1, "repo": slug, "synced_at": now_iso, "days": 30,
            "prs": [{
                "repo": slug, "number": num, "state": "OPEN", "branch": "feat/shared",
                "created_at": now_iso, "updated_at": now_iso, "first_review_at": now_iso,
                "commits": [],
                "reviews": [{"reviewer_source": "reviewd", "state": "COMMENTED", "submitted_at": now_iso, "counts": {"P0": 0, "P1": 1, "P2": 0, "P3": 0}}],
                "threads": [{"reviewer_source": "reviewd", "severity": "P1", "category": "missing-coverage", "is_advisory": False, "is_timing_noise": False, "is_repeat": False, "path": "x.py", "reply_count": 0, "is_resolved": False}],
            }],
        }, fh)

del_metas = {"claude__del1": deleted_api_meta}
# Both org-a/api and org-b/api synced -> deleted/api MUST NOT join either!
res_both = rv.review_escape_stats([rev_a_path, rev_b_path], metas=del_metas)
assert res_both["joined_prs"] == 0, res_both
# Only org-a/api synced, but both active_github_repos -> deleted/api MUST NOT join!
res_active_both = rv.review_escape_stats([rev_a_path], metas=del_metas, active_github_repos=["org-a/api", "org-b/api"])
assert res_active_both["joined_prs"] == 0, res_active_both
# Only org-a/api active -> deleted/api fallback still matches!
res_only_a = rv.review_escape_stats([rev_a_path], metas=del_metas, active_github_repos=["org-a/api"])
assert res_only_a["joined_prs"] == 1, res_only_a

# 7d. Same-basename cross-repo skill collisions (a/foo vs b/foo and org-a/api vs org-b/api)
colls_plain = {}
load_skill_sizes(repo_paths=[foo_a, foo_b], collisions_out=colls_plain)
csum_plain = summarize_skill_collisions(colls_plain, repo_paths=[foo_a, foo_b])
assert csum_plain["dup-skill"]["cross_repo"] is True, csum_plain
assert csum_plain["dup-skill"]["repos"] == ["a/foo", "b/foo"], csum_plain
inv_plain = load_skill_inventory(repo_paths=[foo_a, foo_b])
assert inv_plain["dup-skill"].get("cross_repo_collision") is True, inv_plain["dup-skill"]
assert inv_plain["dup-skill"].get("collision_repos") == ["a/foo", "b/foo"], inv_plain["dup-skill"]

colls_git = {}
load_skill_sizes(repo_paths=[org_a_api, org_b_api], collisions_out=colls_git)
csum_git = summarize_skill_collisions(colls_git, repo_paths=[org_a_api, org_b_api])
assert csum_git["dup-git-skill"]["cross_repo"] is True, csum_git
assert csum_git["dup-git-skill"]["repos"] == ["org-a/api", "org-b/api"], csum_git

# 7e. collect_git_stats_batch degrades an unexpected worker exception to unreadable without aborting sibling repos
orig_collect = dh._collect_git_stats
def _flaky_collect(path, since_str, timeout=20):
    if os.path.realpath(path) == os.path.realpath(beta):
        raise RuntimeError("simulated unexpected worker failure")
    return orig_collect(path, since_str, timeout=timeout)

dh._collect_git_stats = _flaky_collect
try:
    batch_res = dh.collect_git_stats_batch([alpha, beta], "")
finally:
    dh._collect_git_stats = orig_collect
assert len(batch_res) == 2, batch_res
assert not batch_res[0].get("unreadable") and batch_res[0]["commits"] >= 1, batch_res[0]
assert batch_res[1].get("unreadable") is True and batch_res[1]["name"] == "beta-app", batch_res[1]
PY
)
then
	ok "PR #63 regressions: 15m TTL age/skew, ambiguous short-name disambiguation, cross-org deleted-path guard, same-basename skill collisions, batch worker isolation"
else
	no "PR #63 regressions: 15m TTL age/skew, ambiguous short-name disambiguation, cross-org deleted-path guard, same-basename skill collisions, batch worker isolation"
fi

# 8. Issue #66 regression: count-sorted repo attribution on 05 Skills PR recommendations & Agent Brief
#    a-org/quiet (1 catch, 0 unanswered) vs b-org/small (2 catches, 2 unanswered)
#    vs m-org/mid (10 catches, 8 unanswered) vs z-org/hot (20 catches, 15 unanswered)
#    -> recommendations MUST name "z-org/hot, m-org/mid (+N more)", NEVER alphabetical "a-org/quiet, b-org/small"!
if python3 -B - "${LIB}" "${TMP}/reg66-repos" <<'PY'
import json
import os
import sys

lib_dir, work = sys.argv[1], sys.argv[2]
sys.path.insert(0, lib_dir)
os.makedirs(work, exist_ok=True)

from debrief_agent_brief import build_agent_brief
from debrief_insights import build_skill_recommendations
from debrief_reviews import review_escape_stats


def _write_repo_reviews(slug, catches, unanswered, idx):
    threads = []
    for i in range(catches):
        is_unans = i < unanswered
        threads.append({
            "reviewer_source": "reviewd",
            "severity": "P1",
            "category": "false-green-proof",
            "is_advisory": False,
            "is_timing_noise": False,
            "is_repeat": False,
            "path": f"src/{slug.split('/')[-1]}.py",
            "reply_count": 0 if is_unans else 1,
            "is_resolved": not is_unans,
        })
    p = os.path.join(work, f"rev-{idx}.json")
    with open(p, "w", encoding="utf-8") as fh:
        json.dump({
            "schema_version": 1,
            "repo": slug,
            "prs": [{
                "repo": slug,
                "number": 100 + idx,
                "state": "MERGED",
                "created_at": "2026-11-20T10:00:00Z",
                "updated_at": "2026-11-20T11:00:00Z",
                "reviews": [{"reviewer_source": "reviewd", "state": "COMMENTED", "submitted_at": "2026-11-20T10:30:00Z"}],
                "threads": threads,
            }],
        }, fh)
    return p


paths = [
    _write_repo_reviews("a-org/quiet", catches=1, unanswered=0, idx=1),
    _write_repo_reviews("b-org/small", catches=2, unanswered=2, idx=2),
    _write_repo_reviews("m-org/mid", catches=10, unanswered=8, idx=3),
    _write_repo_reviews("z-org/hot", catches=20, unanswered=15, idx=4),
]

rev = review_escape_stats(paths)
# Top-level repos stays alphabetical for backward compatibility
assert rev["repos"] == ["a-org/quiet", "b-org/small", "m-org/mid", "z-org/hot"], rev["repos"]
# Per-category repos sorted by catch count DESC, repo ASC
fgp = [c for c in rev["by_category"] if c["category"] == "false-green-proof"][0]
assert fgp["repos"] == ["z-org/hot", "m-org/mid", "b-org/small", "a-org/quiet"], fgp["repos"]
# unanswered_repos excludes 0-unanswered repos and sorts by unanswered count DESC
assert rev["unanswered_repos"] == ["z-org/hot", "m-org/mid", "b-org/small"], rev["unanswered_repos"]

recs = build_skill_recommendations([], [], {}, {}, days_active=30, review_escapes=rev)
by_tgt = {r["target"]: r for r in recs}

cat_rec = by_tgt["pre-push guard (false-green-proof)"]
assert cat_rec["repo"] == "z-org/hot, m-org/mid (+2 more)", cat_rec
assert cat_rec["location"] == "Repo: z-org/hot, m-org/mid (+2 more)", cat_rec
assert "in z-org/hot, m-org/mid (+2 more)" in cat_rec["reason"], cat_rec
assert "a-org/quiet" not in cat_rec["reason"] and "b-org/small" not in cat_rec["reason"], cat_rec

unans_rec = by_tgt["pre-push unanswered-thread guard"]
assert unans_rec["repo"] == "z-org/hot, m-org/mid (+1 more)", unans_rec
assert unans_rec["location"] == "Repo: z-org/hot, m-org/mid (+1 more)", unans_rec
assert "in z-org/hot, m-org/mid (+1 more)" in unans_rec["reason"], unans_rec
assert "a-org/quiet" not in unans_rec["reason"] and "b-org/small" not in unans_rec["reason"], unans_rec

# Agent Brief uses the same count-sorted top-2 (+N more) attribution
brief = build_agent_brief({
    "meta": {"from": "2026-11-03", "to": "2026-12-03", "days_active": 30, "total_sessions": 10, "top_level_sessions": 10},
    "by_harness": {"claude": {"sessions": 10, "errors": 0, "tool_calls": 10, "prompts": 10}},
    "review_escapes": rev,
    "skill_recommendations": recs,
})
brief_by_tgt = {a["target"]: a for a in brief["priority_actions"]}
assert brief_by_tgt["pre-push check (false-green-proof)"]["repo"] == "z-org/hot, m-org/mid (+2 more)", brief_by_tgt
assert brief_by_tgt["pre-push unanswered-thread guard"]["repo"] == "z-org/hot, m-org/mid (+1 more)", brief_by_tgt

# Exactly 2 repos omits "(+0 more)" suffix while keeping count order
rev_two = review_escape_stats(paths[2:])
recs_two = build_skill_recommendations([], [], {}, {}, days_active=30, review_escapes=rev_two)
by_tgt_two = {r["target"]: r for r in recs_two}
assert by_tgt_two["pre-push guard (false-green-proof)"]["repo"] == "z-org/hot, m-org/mid", by_tgt_two
assert by_tgt_two["pre-push unanswered-thread guard"]["repo"] == "z-org/hot, m-org/mid", by_tgt_two
PY
then
	ok "Issue #66 regression: count-sorted repo attribution (+N more) on 05 Skills & Agent Brief PR recommendations"
else
	no "Issue #66 regression: count-sorted repo attribution"
fi

printf '\ndebrief-multi-repo: %s passed, %s failed\n' "${PASS}" "${FAIL}"
[ "${FAIL}" -eq 0 ]
