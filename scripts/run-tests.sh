#!/usr/bin/env bash
# scripts/run-tests.sh — Run all debrief Python/shell/Node test suites.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT}"

TEST_ISOLATION_DIR="$(mktemp -d)"
trap 'rm -rf "${TEST_ISOLATION_DIR}"' EXIT
export DEBRIEF_DATA_DIR="${TEST_ISOLATION_DIR}/data"
export XDG_DATA_HOME="${TEST_ISOLATION_DIR}/xdg-data"
export XDG_CONFIG_HOME="${TEST_ISOLATION_DIR}/xdg-config"
mkdir -p "${DEBRIEF_DATA_DIR}" "${XDG_DATA_HOME}" "${XDG_CONFIG_HOME}"

for t in scripts/tests/test-debrief*.sh scripts/tests/test-installer.sh scripts/tests/test-release-guard.sh; do
	echo "=== ${t} ==="
	bash "${t}"
done

echo "=== scripts/tests/test-opencode-plugin.mjs ==="
node --test scripts/tests/test-opencode-plugin.mjs

echo "ALL DEBRIEF TESTS PASSED"
