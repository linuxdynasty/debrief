#!/usr/bin/env bash
# Test .githooks/pre-push tree-SHA stamp, invalidation, failure block, and logged bypass.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
HOOK="${ROOT}/.githooks/pre-push"
tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"' EXIT

repo="${tmp}/repo"
mkdir -p "${repo}"
git -C "${repo}" init -q -b main
git -C "${repo}" config user.name "Test"
git -C "${repo}" config user.email "test@example.com"
printf 'hello\n' > "${repo}/a.txt"
git -C "${repo}" add a.txt
git -C "${repo}" commit -q -m "base"

# 1. Passing run writes stamp; second run hits stamp
out1="$(cd "${repo}" && DEBRIEF_VERIFY_CMD='echo VERIFY_RAN' bash "${HOOK}")"
[[ "${out1}" == *"VERIFY_RAN"* ]] || { echo "FAIL run1: ${out1}" >&2; exit 1; }

out2="$(cd "${repo}" && DEBRIEF_VERIFY_CMD='echo VERIFY_RAN' bash "${HOOK}")"
[[ "${out2}" == *"skipping duplicate run"* && "${out2}" != *"VERIFY_RAN"* ]] || { echo "FAIL run2 stamp hit: ${out2}" >&2; exit 1; }

# 2. Post-pass edit invalidates stamp (even uncommitted)
printf 'edited\n' > "${repo}/a.txt"
out3="$(cd "${repo}" && DEBRIEF_VERIFY_CMD='echo VERIFY_RAN' bash "${HOOK}")"
[[ "${out3}" == *"VERIFY_RAN"* ]] || { echo "FAIL dirty invalidation: ${out3}" >&2; exit 1; }

# 3. Failing verification blocks push
if (cd "${repo}" && DEBRIEF_VERIFY_CMD='exit 1' bash "${HOOK}" >/dev/null 2>&1); then
	echo "FAIL expected failing verify command to block push" >&2
	exit 1
fi

# 4. Logged bypass exits 0 with stderr notice
err="$(cd "${repo}" && DEBRIEF_SKIP_PREPUSH=1 DEBRIEF_VERIFY_CMD='exit 1' bash "${HOOK}" 2>&1)"
[[ "${err}" == *"bypassed via DEBRIEF_SKIP_PREPUSH=1"* ]] || { echo "FAIL bypass msg: ${err}" >&2; exit 1; }

echo "test-debrief-prepush-hook: PASS"
