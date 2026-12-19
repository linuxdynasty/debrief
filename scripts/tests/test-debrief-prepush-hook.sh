#!/usr/bin/env bash
# Test .githooks/pre-push tree-SHA stamp, poison resistance, invalidation, failure block, and logged bypass.
set -euo pipefail

unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY \
	GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_NAMESPACE

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
HOOK="${ROOT}/.githooks/pre-push"
tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"' EXIT

repo="${tmp}/repo"
mkdir -p "${repo}"
git -C "${repo}" init -q -b main
git -C "${repo}" config user.name "Test"
git -C "${repo}" config user.email "test@example.com"

# 0. Empty repo with no HEAD fails cleanly
err_empty="$(cd "${repo}" && DEBRIEF_VERIFY_CMD='echo VERIFY_RAN' bash "${HOOK}" 2>&1 || true)"
[[ "${err_empty}" == *"HEAD has no commit tree yet"* ]] || { echo "FAIL empty repo msg: ${err_empty}" >&2; exit 1; }

printf 'hello\n' > "${repo}/a.txt"
git -C "${repo}" add a.txt
git -C "${repo}" commit -q -m "base"

# 1. Custom DEBRIEF_VERIFY_CMD without DEBRIEF_ALLOW_TEST_STAMP=1 must NOT poison stamp
out_p1="$(cd "${repo}" && DEBRIEF_VERIFY_CMD='true' bash "${HOOK}")"
[[ "${out_p1}" == *"running true"* ]] || { echo "FAIL poison run1: ${out_p1}" >&2; exit 1; }
[[ ! -f "${repo}/.git/debrief-prepush-state/verify-stamp" ]] || { echo "FAIL custom DEBRIEF_VERIFY_CMD wrote a stamp!" >&2; exit 1; }

# 2. Stamped command hits stamp for identical command, but NEVER satisfies a different command
out1="$(cd "${repo}" && DEBRIEF_ALLOW_TEST_STAMP=1 DEBRIEF_VERIFY_CMD='echo VERIFY_RAN' bash "${HOOK}")"
[[ "${out1}" == *"VERIFY_RAN"* ]] || { echo "FAIL run1: ${out1}" >&2; exit 1; }

out2="$(cd "${repo}" && DEBRIEF_ALLOW_TEST_STAMP=1 DEBRIEF_VERIFY_CMD='echo VERIFY_RAN' bash "${HOOK}")"
[[ "${out2}" == *"skipping duplicate run"* && "${out2}" != *"VERIFY_RAN"* ]] || { echo "FAIL run2 stamp hit: ${out2}" >&2; exit 1; }

out_diff="$(cd "${repo}" && DEBRIEF_ALLOW_TEST_STAMP=1 DEBRIEF_VERIFY_CMD='echo OTHER_CMD' bash "${HOOK}")"
[[ "${out_diff}" == *"OTHER_CMD"* && "${out_diff}" != *"skipping duplicate run"* ]] || { echo "FAIL different command reused stale stamp: ${out_diff}" >&2; exit 1; }

# 3. Post-pass edit invalidates stamp (even uncommitted)
printf 'edited\n' > "${repo}/a.txt"
out3="$(cd "${repo}" && DEBRIEF_ALLOW_TEST_STAMP=1 DEBRIEF_VERIFY_CMD='echo OTHER_CMD' bash "${HOOK}")"
[[ "${out3}" == *"OTHER_CMD"* ]] || { echo "FAIL dirty invalidation: ${out3}" >&2; exit 1; }

# 4. Failing verification blocks push
if (cd "${repo}" && DEBRIEF_VERIFY_CMD='exit 1' bash "${HOOK}" >/dev/null 2>&1); then
	echo "FAIL expected failing verify command to block push" >&2
	exit 1
fi

# 5. Logged bypass exits 0 with stderr notice
err="$(cd "${repo}" && DEBRIEF_SKIP_PREPUSH=1 DEBRIEF_VERIFY_CMD='exit 1' bash "${HOOK}" 2>&1)"
[[ "${err}" == *"bypassed via DEBRIEF_SKIP_PREPUSH=1"* ]] || { echo "FAIL bypass msg: ${err}" >&2; exit 1; }

echo "test-debrief-prepush-hook: PASS"
