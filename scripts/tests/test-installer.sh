#!/usr/bin/env bash
# Hermetic tests for bin/debrief.mjs, lib/installer.mjs, Claude plugin manifests,
# and per-harness install/uninstall with hook preservation.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CLI="${ROOT}/bin/debrief.mjs"

work="$(mktemp -d)"
probe="${ROOT}/scripts/lib/__pycache__/packaging-probe.pyc"
trap 'rm -rf "${work}"; rm -f "${probe}"' EXIT

export HOME="${work}/home"
export XDG_DATA_HOME="${work}/xdg-data"
export XDG_CONFIG_HOME="${work}/xdg-config"
mkdir -p "${HOME}/.claude" "${HOME}/.codex" "${HOME}/.gemini/config" \
	"${XDG_CONFIG_HOME}/opencode" "${XDG_CONFIG_HOME}/muse" "${HOME}/.cursor"

# Seed pre-existing user hooks to verify non-destructive merge + uninstall.
cat >"${HOME}/.claude/settings.json" <<'EOF'
{
  "hooks": {
    "PostToolUse": [
      {"matcher": "Bash", "hooks": [{"type": "command", "command": "echo keep-claude"}]}
    ]
  }
}
EOF
cat >"${HOME}/.codex/hooks.json" <<'EOF'
{
  "hooks": {
    "SessionStart": [
      {"hooks": [{"type": "command", "command": "echo keep-codex"}]}
    ]
  }
}
EOF
cat >"${HOME}/.gemini/config/hooks.json" <<'EOF'
{
  "other-suite": {
    "PreToolUse": [{"matcher": "run_command", "hooks": [{"type": "command", "command": "echo keep-agy"}]}]
  }
}
EOF
cat >"${HOME}/.cursor/hooks.json" <<'EOF'
{
  "version": 1,
  "hooks": {
    "postToolUse": [
      {"command": "echo keep-cursor"}
    ],
    "stop": [
      {"command": "echo keep-cursor-stop"}
    ]
  }
}
EOF

# 1. Validate manifests (.claude-plugin/marketplace.json, plugin.json, package.json).
python3 -B - "${ROOT}" <<'PY'
import json, os, sys
root = sys.argv[1]
mp = json.load(open(os.path.join(root, ".claude-plugin", "marketplace.json")))
pl = json.load(open(os.path.join(root, ".claude-plugin", "plugin.json")))
pkg = json.load(open(os.path.join(root, "package.json")))
assert mp["name"] == "debrief" and mp["plugins"][0]["name"] == "debrief"
assert pl["name"] == "debrief" and "./skills" in pl["skills"]
assert os.path.isfile(os.path.join(root, pl["hooks"].lstrip("./")))
assert pkg["name"] == "@linuxdynasty/debrief" and pkg["bin"]["debrief"] == "bin/debrief.mjs"
PY
echo "ok - Claude marketplace, plugin, and npm package manifests validate"

# 2. Install across all 6 harnesses with --with-hooks --copy (simulating npx staging).
node "${CLI}" install --all --with-hooks --copy >/dev/null
# Run a second time to verify idempotency (no duplicate hook entries).
node "${CLI}" install --all --with-hooks --copy >/dev/null

python3 -B - "${HOME}" "${XDG_CONFIG_HOME}" "${XDG_DATA_HOME}" <<'PY'
import json, os, sys
home, cfg, data = sys.argv[1:4]
expected_skills = [
    os.path.join(home, ".claude", "skills", "debrief", "SKILL.md"),
    os.path.join(home, ".codex", "skills", "debrief", "SKILL.md"),
    os.path.join(cfg, "opencode", "skill", "debrief", "SKILL.md"),
    os.path.join(home, ".gemini", "config", "skills", "debrief", "SKILL.md"),
    os.path.join(home, ".agents", "skills", "debrief", "SKILL.md"),
    os.path.join(home, ".cursor", "skills", "debrief", "SKILL.md"),
]
for p in expected_skills:
    assert os.path.isfile(p), f"missing installed skill: {p}"

# Staged runtime & ~/.local/bin/debrief exist.
assert os.path.isfile(os.path.join(data, "debrief", "runtime", "scripts", "debrief.sh"))
assert os.path.isfile(os.path.join(data, "debrief", "runtime", "scripts", "assets", "report.css"))
assert os.path.isfile(os.path.join(data, "debrief", "runtime", "scripts", "assets", "report.js"))
assert os.path.islink(os.path.join(home, ".local", "bin", "debrief"))

# Claude hooks merged non-destructively and idempotently.
cl = json.load(open(os.path.join(home, ".claude", "settings.json")))
assert len(cl["hooks"]["PostToolUse"]) == 2, cl["hooks"]["PostToolUse"]
assert len(cl["hooks"]["StopFailure"]) == 1, cl["hooks"]["StopFailure"]
assert "keep-claude" in json.dumps(cl)

# Codex hooks merged non-destructively.
cx = json.load(open(os.path.join(home, ".codex", "hooks.json")))
assert len(cx["hooks"]["SessionStart"]) == 1 and len(cx["hooks"]["PostToolUse"]) == 1, cx

# OpenCode V2 plugin rendered with concrete HOOKS_DIR.
oc_p = os.path.join(cfg, "opencode", "plugins", "debrief-telemetry.js")
oc_txt = open(oc_p).read()
assert "%%HOOKS_DIR%%" not in oc_txt and "debrief/runtime/hooks" in oc_txt

# Agy hooks added under separate 'debrief' key preserving 'other-suite'.
ag = json.load(open(os.path.join(home, ".gemini", "config", "hooks.json")))
assert "other-suite" in ag and "debrief" in ag

# Muse managed_hooks_path set cleanly with read_skill, read_file, and StopFailure.
mu = json.load(open(os.path.join(cfg, "muse", "settings.json")))
assert mu["managed_hooks_path"] == os.path.join(data, "debrief", "muse-hooks.json")
assert os.path.isfile(mu["managed_hooks_path"])
mu_hooks = json.load(open(mu["managed_hooks_path"]))
mu_matchers = [e.get("matcher") for e in mu_hooks["hooks"]["PostToolUse"]]
assert "read_skill" in mu_matchers and "read_file" in mu_matchers, mu_hooks["hooks"]["PostToolUse"]
assert len(mu_hooks["hooks"]["StopFailure"]) == 1, mu_hooks["hooks"]["StopFailure"]

# Cursor hooks.json v1 merged non-destructively and idempotently.
cu = json.load(open(os.path.join(home, ".cursor", "hooks.json")))
assert cu["version"] == 1, cu
assert len(cu["hooks"]["postToolUse"]) == 2, cu["hooks"]["postToolUse"]
assert any("keep-cursor" in e.get("command", "") for e in cu["hooks"]["postToolUse"]), cu
assert any("cursor/skill-loaded.sh" in e.get("command", "") for e in cu["hooks"]["postToolUse"]), cu
assert len(cu["hooks"]["stop"]) == 1 and "keep-cursor-stop" in cu["hooks"]["stop"][0]["command"], cu
PY
echo "ok - install --all --with-hooks --copy installs skills, hooks, and staged runtime idempotently"

# 3. Doctor and pipeline forwarding work cleanly (including per-harness hooks status & Codex /hooks guidance).
doc_out="$(node "${CLI}" doctor)"
echo "${doc_out}" | grep -q "skill=installed"
for h in claude codex opencode agy muse cursor pi; do
	echo "${doc_out}" | grep -Eq -- "- ${h}[[:space:]].*skill=installed[[:space:]]+hooks=installed"
done
echo "${doc_out}" | grep -q "codex hooks  : run /hooks"
node "${CLI}" sessions --days 7 >/dev/null
echo "ok - doctor reports per-harness hooks=installed, Codex /hooks guidance, and pipeline forwarding"

# 4. Muse managed_hooks_path is never clobbered when owned by another tool (default),
#    and opt-in --merge-muse-hooks safely merges/strips debrief entries without touching foreign hooks.
cat >"${XDG_CONFIG_HOME}/muse/settings.json" <<'EOF'
{"schema_version": 1, "managed_hooks_path": "/custom/other/hooks.json"}
EOF
muse_out="$(node "${CLI}" install --harness muse --with-hooks)"
echo "${muse_out}" | grep -q "leaving it untouched"
echo "${muse_out}" | grep -q -- "--merge-muse-hooks"
python3 -B - "${XDG_CONFIG_HOME}/muse/settings.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["managed_hooks_path"] == "/custom/other/hooks.json", d
PY
echo "ok - Muse foreign managed_hooks_path is preserved untouched by default"

# 4b. Opt-in --merge-muse-hooks: missing/invalid foreign files are left untouched,
#     valid foreign managed-hooks.json is merged idempotently and cleanly stripped on uninstall.
missing_muse_hooks="${work}/missing-muse-hooks.json"
printf '{"schema_version": 1, "managed_hooks_path": "%s"}\n' "${missing_muse_hooks}" >"${XDG_CONFIG_HOME}/muse/settings.json"
muse_missing_out="$(node "${CLI}" install --harness muse --with-hooks --merge-muse-hooks)"
echo "${muse_missing_out}" | grep -q "does not exist"
test ! -e "${missing_muse_hooks}"

invalid_muse_hooks="${work}/invalid-muse-hooks.json"
printf '{not-valid-json\n' >"${invalid_muse_hooks}"
printf '{"schema_version": 1, "managed_hooks_path": "%s"}\n' "${invalid_muse_hooks}" >"${XDG_CONFIG_HOME}/muse/settings.json"
muse_invalid_out="$(node "${CLI}" install --harness muse --with-hooks --merge-muse-hooks)"
echo "${muse_invalid_out}" | grep -q "not a valid JSON object"
test "$(cat "${invalid_muse_hooks}")" = "{not-valid-json"

foreign_muse_hooks="${work}/foreign-muse-hooks.json"
cat >"${foreign_muse_hooks}" <<'EOF'
{
  "owner": "custom-suite",
  "hooks": {
    "PreToolUse": [
      {"matcher": "bash", "hooks": [{"type": "command", "command": "echo keep-muse-pre"}]}
    ],
    "PostToolUse": [
      {"matcher": "edit_file", "hooks": [{"type": "command", "command": "echo keep-muse-post"}]},
      {"matcher": "bash", "hooks": [{"type": "command", "command": "/opt/custom/debrief/hooks/user-check.sh"}]}
    ]
  }
}
EOF
printf '{"schema_version": 1, "managed_hooks_path": "%s"}\n' "${foreign_muse_hooks}" >"${XDG_CONFIG_HOME}/muse/settings.json"

# Foreign hook referencing /debrief/hooks/ without debrief marker must still report hooks=external.
doc_muse_pre_merge="$(node "${CLI}" doctor)"
echo "${doc_muse_pre_merge}" | grep -Eq -- "- muse[[:space:]].*hooks=external"

# --dry-run previews without modifying the foreign hooks file.
muse_dry_out="$(node "${CLI}" install --harness muse --with-hooks --merge-muse-hooks --dry-run)"
echo "${muse_dry_out}" | grep -q "\[dry-run\] merge debrief telemetry hooks into existing Muse hooks file"
! grep -q "debrief-telemetry-hook" "${foreign_muse_hooks}"

# Real --merge-muse-hooks merges read_skill, read_file, and StopFailure idempotently
# while preserving unrelated foreign hooks (even ones whose path contains /debrief/hooks/).
node "${CLI}" install --harness muse --with-hooks --merge-muse-hooks >/dev/null
node "${CLI}" install --harness muse --with-hooks --merge-muse-hooks >/dev/null
python3 -B - "${XDG_CONFIG_HOME}/muse/settings.json" "${foreign_muse_hooks}" <<'PY'
import json, sys
settings = json.load(open(sys.argv[1]))
foreign = json.load(open(sys.argv[2]))
assert settings["managed_hooks_path"] == sys.argv[2], settings
assert foreign["owner"] == "custom-suite", foreign
assert len(foreign["hooks"]["PreToolUse"]) == 1 and "keep-muse-pre" in json.dumps(foreign["hooks"]["PreToolUse"]), foreign
post = foreign["hooks"]["PostToolUse"]
assert len(post) == 4, post
assert any("keep-muse-post" in json.dumps(e) for e in post), post
assert any("/opt/custom/debrief/hooks/user-check.sh" in json.dumps(e) for e in post), post
matchers = [e.get("matcher") for e in post]
assert "read_skill" in matchers and "read_file" in matchers, post
assert sum(1 for e in post if "debrief-telemetry-hook" in json.dumps(e)) == 2, post
stop = foreign["hooks"]["StopFailure"]
assert len(stop) == 1 and "muse/stop-failure.sh" in json.dumps(stop) and "debrief-telemetry-hook" in json.dumps(stop), stop
PY
doc_muse_merged="$(node "${CLI}" doctor)"
echo "${doc_muse_merged}" | grep -Eq -- "- muse[[:space:]].*skill=installed[[:space:]]+hooks=installed"

# uninstall --harness muse strips ONLY debrief-marker entries and preserves all foreign hooks + managed_hooks_path.
node "${CLI}" uninstall --harness muse >/dev/null
python3 -B - "${XDG_CONFIG_HOME}/muse/settings.json" "${foreign_muse_hooks}" <<'PY'
import json, sys
settings = json.load(open(sys.argv[1]))
foreign = json.load(open(sys.argv[2]))
assert settings["managed_hooks_path"] == sys.argv[2], settings
assert foreign["owner"] == "custom-suite", foreign
assert len(foreign["hooks"]["PreToolUse"]) == 1 and "keep-muse-pre" in json.dumps(foreign["hooks"]["PreToolUse"]), foreign
assert len(foreign["hooks"]["PostToolUse"]) == 2, foreign
assert any("keep-muse-post" in json.dumps(e) for e in foreign["hooks"]["PostToolUse"]), foreign
assert any("/opt/custom/debrief/hooks/user-check.sh" in json.dumps(e) for e in foreign["hooks"]["PostToolUse"]), foreign
assert "StopFailure" not in foreign["hooks"], foreign
assert "debrief-telemetry-hook" not in json.dumps(foreign), foreign
PY
doc_muse_uninst="$(node "${CLI}" doctor)"
echo "${doc_muse_uninst}" | grep -Eq -- "- muse[[:space:]].*skill=missing[[:space:]]+hooks=external"
echo "ok - opt-in --merge-muse-hooks merges idempotently, respects missing/invalid/dry-run, and uninstall cleanly flips doctor back to external"

# 5. Uninstall removes debrief skills & hooks while preserving user hooks.
node "${CLI}" uninstall --all >/dev/null
python3 -B - "${HOME}" "${XDG_CONFIG_HOME}" "${XDG_DATA_HOME}" <<'PY'
import json, os, sys
home, cfg, data = sys.argv[1:4]
assert not os.path.exists(os.path.join(home, ".claude", "skills", "debrief"))
assert not os.path.exists(os.path.join(cfg, "opencode", "plugins", "debrief-telemetry.js"))
assert not os.path.lexists(os.path.join(home, ".local", "bin", "debrief")), "managed CLI symlink should be removed"
assert not os.path.exists(os.path.join(data, "debrief", "runtime")), "staged runtime should be removed"
cl = json.load(open(os.path.join(home, ".claude", "settings.json")))
assert len(cl["hooks"]["PostToolUse"]) == 1 and "keep-claude" in json.dumps(cl)
assert "StopFailure" not in cl["hooks"]
cx = json.load(open(os.path.join(home, ".codex", "hooks.json")))
assert len(cx["hooks"]["SessionStart"]) == 1 and "PostToolUse" not in cx["hooks"]
ag = json.load(open(os.path.join(home, ".gemini", "config", "hooks.json")))
assert "other-suite" in ag and "debrief" not in ag
cu = json.load(open(os.path.join(home, ".cursor", "hooks.json")))
assert cu["version"] == 1, cu
assert len(cu["hooks"]["postToolUse"]) == 1 and "keep-cursor" in cu["hooks"]["postToolUse"][0]["command"], cu
assert len(cu["hooks"]["stop"]) == 1 and "keep-cursor-stop" in cu["hooks"]["stop"][0]["command"], cu
PY
# After uninstall, doctor reports hooks=external for harnesses retaining user hooks and hooks=missing for others.
doc_after_uninst="$(node "${CLI}" doctor)"
for h in claude codex agy cursor; do
	echo "${doc_after_uninst}" | grep -Eq -- "- ${h}[[:space:]].*skill=missing[[:space:]]+hooks=external"
done
echo "${doc_after_uninst}" | grep -Eq -- "- opencode[[:space:]].*skill=missing[[:space:]]+hooks=missing"
echo "${doc_after_uninst}" | grep -Eq -- "- pi[[:space:]].*skill=missing[[:space:]]+hooks=missing"
echo "ok - uninstall --all cleanly removes debrief skills & hooks while preserving user hooks (doctor shows external/missing)"

# 6. DEBRIEF_DATA_DIR override does NOT relocate staged runtime or muse-hooks.json; DEBRIEF_RUNTIME_DIR does.
other_data="${work}/other-kit-data"
DEBRIEF_DATA_DIR="${other_data}" node "${CLI}" install --all --with-hooks --copy >/dev/null
python3 -B - "${HOME}" "${XDG_DATA_HOME}" "${other_data}" <<'PY'
import os, sys
home, xdg_data, other = sys.argv[1:4]
expected_runtime = os.path.join(xdg_data, "debrief", "runtime")
assert os.path.isfile(os.path.join(expected_runtime, "bin", "debrief.mjs"))
assert os.path.realpath(os.path.join(home, ".local", "bin", "debrief")) == os.path.realpath(
    os.path.join(expected_runtime, "bin", "debrief.mjs")
)
assert not os.path.exists(os.path.join(other, "runtime")), "runtime must not be staged inside DEBRIEF_DATA_DIR"
assert not os.path.exists(os.path.join(other, "muse-hooks.json")), "muse-hooks.json must not be written inside DEBRIEF_DATA_DIR"
PY
DEBRIEF_DATA_DIR="${other_data}" node "${CLI}" doctor | grep -q "data dir     : ${other_data}"
custom_rt="${work}/custom-runtime"
DEBRIEF_DATA_DIR="${other_data}" DEBRIEF_RUNTIME_DIR="${custom_rt}" node "${CLI}" install --harness claude --copy >/dev/null
test -f "${custom_rt}/bin/debrief.mjs"
DEBRIEF_DATA_DIR="${other_data}" DEBRIEF_RUNTIME_DIR="${custom_rt}" node "${CLI}" uninstall --all >/dev/null
DEBRIEF_DATA_DIR="${other_data}" node "${CLI}" uninstall --all >/dev/null
echo "ok - staged runtime stays under XDG_DATA_HOME/debrief/runtime even when DEBRIEF_DATA_DIR is overridden"

# 7. The package excludes local bytecode but includes the offline font runtime.
mkdir -p "$(dirname "${probe}")"
printf 'packaging probe' >"${probe}"
(cd "${ROOT}" && npm pack --dry-run --json) >"${work}/pack.json"
python3 -B - "${work}/pack.json" <<'PY'
import json, sys

def extract_pack(payload):
    if isinstance(payload, list):
        assert payload and isinstance(payload[0], dict) and "files" in payload[0], (
            f"unexpected npm pack --json list payload: {payload!r}"
        )
        return payload[0]
    if isinstance(payload, dict):
        if "files" in payload:
            return payload
        nested = [
            val
            for val in payload.values()
            if isinstance(val, dict) and "files" in val
        ]
        if len(nested) == 1:
            return nested[0]
        raise AssertionError(
            f"unexpected npm pack --json dict payload keys: {sorted(payload.keys())}"
        )
    raise AssertionError(f"unexpected npm pack --json payload: {type(payload).__name__}")

# Verify npm <=11 list-shaped, flat dict-shaped, and npm 12+ name-keyed dict payloads.
assert extract_pack([{"files": [{"path": "a"}]}])["files"] == [{"path": "a"}]
assert extract_pack({"files": [{"path": "b"}]})["files"] == [{"path": "b"}]
assert extract_pack({"@linuxdynasty/debrief": {"files": [{"path": "c"}]}})["files"] == [{"path": "c"}]
for bad in ([], [{}], {}, {"@linuxdynasty/debrief": {}}, {"a": {"files": []}, "b": {"files": []}}):
    try:
        extract_pack(bad)
    except AssertionError:
        pass
    else:
        raise AssertionError(f"expected extract_pack to reject {bad!r}")

pack = extract_pack(json.load(open(sys.argv[1])))
files = {entry["path"] for entry in pack["files"]}
assert not any(path.endswith((".pyc", ".pyo")) or "__pycache__" in path for path in files), sorted(files)
required = {
    "scripts/assets/report.css",
    "scripts/assets/report.js",
    "scripts/lib/debrief_format.py",
    "scripts/lib/debrief_html_assets.py",
    "scripts/lib/debrief_fonts.py",
    "scripts/lib/assets/fonts/archivo.woff2",
    "scripts/lib/assets/fonts/ibm-plex-mono.woff2",
    "scripts/lib/assets/fonts/archivo-OFL.txt",
    "scripts/lib/assets/fonts/ibm-plex-mono-OFL.txt",
}
assert required <= files, sorted(required - files)
PY
rm -f "${probe}"
echo "ok - npm package excludes bytecode and includes the offline font runtime"

# 8. Stale _npx cache detection: warns on version/doctor and blocks silent downgrade on install.
cur_ver="$(node -p "JSON.parse(require('fs').readFileSync('${ROOT}/package.json', 'utf8')).version")"
node "${CLI}" install --harness claude --copy >/dev/null
stale_pkg="${work}/fake-npm/_npx/2b93377f80f3874f/node_modules/@linuxdynasty/debrief"
mkdir -p "${stale_pkg}"
cp -R "${ROOT}/bin" "${ROOT}/lib" "${ROOT}/hooks" "${ROOT}/scripts" "${ROOT}/skills" "${stale_pkg}/"
printf '{"name":"@linuxdynasty/debrief","version":"0.1.0","type":"module","bin":{"debrief":"bin/debrief.mjs"}}\n' >"${stale_pkg}/package.json"

# 8a. version prints exact version on stdout and warns on stderr.
ver_out="$(node "${stale_pkg}/bin/debrief.mjs" version 2>"${work}/ver.err")"
test "${ver_out}" = "0.1.0"
grep -q "stale npx cache" "${work}/ver.err"
grep -q "@linuxdynasty/debrief@latest" "${work}/ver.err"
grep -q "v${cur_ver}" "${work}/ver.err"

# 8b. doctor shows npx cache version, installed runtime version, and warning.
doc_stale="$(node "${stale_pkg}/bin/debrief.mjs" doctor 2>"${work}/doc.err")"
echo "${doc_stale}" | grep -q "version      : 0.1.0 (via npx cache)"
echo "${doc_stale}" | grep -q "runtime dir  : ${XDG_DATA_HOME}/debrief/runtime (v${cur_ver})"
echo "${doc_stale}" | grep -q "warning      : running v0.1.0 from a stale npx cache"
test ! -s "${work}/doc.err"

# 8c. install --dry-run from stale _npx previews without exiting 1 or mutating runtime.
node "${stale_pkg}/bin/debrief.mjs" install --harness claude --dry-run >"${work}/inst-dry.out" 2>"${work}/inst-dry.err"
grep -q "\[dry-run\] stage runtime" "${work}/inst-dry.out"
grep -q "\[dry-run\] warning:" "${work}/inst-dry.err"
staged_ver_dry="$(node -p "JSON.parse(require('fs').readFileSync('${XDG_DATA_HOME}/debrief/runtime/package.json', 'utf8')).version")"
test "${staged_ver_dry}" = "${cur_ver}"

# 8d. install from stale _npx refuses to silently downgrade runtime without --force.
if node "${stale_pkg}/bin/debrief.mjs" install --harness claude >"${work}/inst.out" 2>"${work}/inst.err"; then
	echo "FAIL: stale npx install unexpectedly succeeded without --force" >&2
	exit 1
fi
grep -q "refusing to downgrade" "${work}/inst.err"
grep -q "@linuxdynasty/debrief@latest" "${work}/inst.err"
staged_ver_after="$(node -p "JSON.parse(require('fs').readFileSync('${XDG_DATA_HOME}/debrief/runtime/package.json', 'utf8')).version")"
test "${staged_ver_after}" = "${cur_ver}"

# 8e. Unparseable versions (including trailing garbage) fail closed on version & install.
bad_pkg="${work}/fake-npm/_npx/badver0000000000/node_modules/@linuxdynasty/debrief"
mkdir -p "${bad_pkg}"
cp -R "${ROOT}/bin" "${ROOT}/lib" "${ROOT}/hooks" "${ROOT}/scripts" "${ROOT}/skills" "${bad_pkg}/"
for bad_v in "not-a-version" "0.1.0garbage"; do
	printf '{"name":"@linuxdynasty/debrief","version":"%s","type":"module","bin":{"debrief":"bin/debrief.mjs"}}\n' "${bad_v}" >"${bad_pkg}/package.json"
	bad_out="$(node "${bad_pkg}/bin/debrief.mjs" version 2>"${work}/bad-ver.err")"
	test "${bad_out}" = "${bad_v}"
	grep -q "unparseable version" "${work}/bad-ver.err"
	if node "${bad_pkg}/bin/debrief.mjs" install --harness claude >"${work}/bad-inst.out" 2>"${work}/bad-inst.err"; then
		echo "FAIL: unparseable version (${bad_v}) install unexpectedly succeeded without --force" >&2
		exit 1
	fi
	grep -q "refusing to overwrite" "${work}/bad-inst.err"
done
staged_ver_after_bad="$(node -p "JSON.parse(require('fs').readFileSync('${XDG_DATA_HOME}/debrief/runtime/package.json', 'utf8')).version")"
test "${staged_ver_after_bad}" = "${cur_ver}"

# 8f. install --force allows explicit downgrade.
node "${stale_pkg}/bin/debrief.mjs" install --harness claude --force >"${work}/inst-force.out" 2>"${work}/inst-force.err"
grep -q "debrief v0.1.0 installed" "${work}/inst-force.out"
grep -q "downgrading installed runtime" "${work}/inst-force.err"
staged_ver_forced="$(node -p "JSON.parse(require('fs').readFileSync('${XDG_DATA_HOME}/debrief/runtime/package.json', 'utf8')).version")"
test "${staged_ver_forced}" = "0.1.0"

# 8g. Upgrading back from a newer _npx copy succeeds cleanly without warnings.
fresh_pkg="${work}/fake-npm/_npx/9999999999999999/node_modules/@linuxdynasty/debrief"
mkdir -p "${fresh_pkg}"
cp -R "${ROOT}/bin" "${ROOT}/lib" "${ROOT}/hooks" "${ROOT}/scripts" "${ROOT}/skills" "${ROOT}/package.json" "${fresh_pkg}/"
node "${fresh_pkg}/bin/debrief.mjs" install --harness claude >"${work}/inst-up.out" 2>"${work}/inst-up.err"
grep -q "debrief v${cur_ver} installed" "${work}/inst-up.out"
test ! -s "${work}/inst-up.err"
staged_ver_upgraded="$(node -p "JSON.parse(require('fs').readFileSync('${XDG_DATA_HOME}/debrief/runtime/package.json', 'utf8')).version")"
test "${staged_ver_upgraded}" = "${cur_ver}"

# 8h. No bare npx @linuxdynasty/debrief registry specs remain in docs, CLI help, skill, or install.sh.
python3 -B - "${ROOT}" <<'PY'
import os, re, sys
root = sys.argv[1]
bare_re = re.compile(r"\bnpx\b[^\n]*?\s@linuxdynasty/debrief(?![@a-zA-Z0-9._-])")
targets = [
    "README.md",
    "bin/debrief.mjs",
    "skills/debrief/SKILL.md",
    "install.sh",
    "docs/how-to-debrief-your-pi-sessions.md",
]
offenders = []
for rel in targets:
    txt = open(os.path.join(root, rel), encoding="utf-8").read()
    for idx, line in enumerate(txt.splitlines(), 1):
        # Allow explanatory prose specifically warning against bare npx specs.
        if "caches bare" in line:
            continue
        if bare_re.search(line):
            offenders.append(f"{rel}:{idx}: {line.strip()}")
assert not offenders, "bare npx @linuxdynasty/debrief found:\n" + "\n".join(offenders)
PY
# 8i. install prunes stale single-package @linuxdynasty/debrief _npx cache slots safely.
npx_root="${HOME}/.npm/_npx"
env_npm_cache="${work}/custom-npm-cache"
env_npx_root="${env_npm_cache}/_npx"
mkdir -p "${npx_root}/stale018/node_modules/@linuxdynasty/debrief" \
	"${env_npx_root}/envstale017/node_modules/@linuxdynasty/debrief" \
	"${npx_root}/otherpkg/node_modules/other-pkg" \
	"${npx_root}/multidep/node_modules/@linuxdynasty/debrief" \
	"${npx_root}/fileprobe/node_modules/@linuxdynasty/debrief" \
	"${npx_root}/samever/node_modules/@linuxdynasty/debrief"
printf '{"dependencies":{"@linuxdynasty/debrief":"^0.1.8"}}\n' >"${npx_root}/stale018/package.json"
printf '{"name":"@linuxdynasty/debrief","version":"0.1.8"}\n' >"${npx_root}/stale018/node_modules/@linuxdynasty/debrief/package.json"
printf '{"dependencies":{"@linuxdynasty/debrief":"^0.1.7"}}\n' >"${env_npx_root}/envstale017/package.json"
printf '{"name":"@linuxdynasty/debrief","version":"0.1.7"}\n' >"${env_npx_root}/envstale017/node_modules/@linuxdynasty/debrief/package.json"
printf '{"dependencies":{"other-pkg":"^1.0.0"}}\n' >"${npx_root}/otherpkg/package.json"
printf '{"name":"other-pkg","version":"1.0.0"}\n' >"${npx_root}/otherpkg/node_modules/other-pkg/package.json"
printf '{"dependencies":{"@linuxdynasty/debrief":"^0.1.8","other-pkg":"^1.0.0"}}\n' >"${npx_root}/multidep/package.json"
printf '{"name":"@linuxdynasty/debrief","version":"0.1.8"}\n' >"${npx_root}/multidep/node_modules/@linuxdynasty/debrief/package.json"
printf '{"dependencies":{"@linuxdynasty/debrief":"file:../local.tgz"}}\n' >"${npx_root}/fileprobe/package.json"
printf '{"name":"@linuxdynasty/debrief","version":"0.1.8"}\n' >"${npx_root}/fileprobe/node_modules/@linuxdynasty/debrief/package.json"
printf '{"dependencies":{"@linuxdynasty/debrief":"^%s"}}\n' "${cur_ver}" >"${npx_root}/samever/package.json"
printf '{"name":"@linuxdynasty/debrief","version":"%s"}\n' "${cur_ver}" >"${npx_root}/samever/node_modules/@linuxdynasty/debrief/package.json"

# doctor detects stale slots across both HOME/.npm/_npx and NPM_CONFIG_CACHE/_npx.
doc_before_prune="$(NPM_CONFIG_CACHE="${env_npm_cache}" node "${CLI}" doctor)"
echo "${doc_before_prune}" | grep -q "stale npx    : 2 older cache slot(s)"

# install --dry-run previews pruning without removing either slot.
dry_prune_out="$(NPM_CONFIG_CACHE="${env_npm_cache}" node "${CLI}" install --harness claude --dry-run)"
echo "${dry_prune_out}" | grep -q "\[dry-run\] prune stale npx cache:.*stale018 (v0.1.8)"
echo "${dry_prune_out}" | grep -q "\[dry-run\] prune stale npx cache:.*envstale017 (v0.1.7)"
test -d "${npx_root}/stale018"
test -d "${env_npx_root}/envstale017"

# real install prunes stale018 and envstale017 while leaving unrelated/multi-dep/file:/same-ver slots intact.
prune_out="$(NPM_CONFIG_CACHE="${env_npm_cache}" node "${CLI}" install --harness claude --copy)"
echo "${prune_out}" | grep -q "pruned 2 stale npx cache slot(s) for @linuxdynasty/debrief"
test ! -d "${npx_root}/stale018"
test ! -d "${env_npx_root}/envstale017"
test -d "${npx_root}/otherpkg"
test -d "${npx_root}/multidep"
test -d "${npx_root}/fileprobe"
test -d "${npx_root}/samever"

# running from an _npx slot prunes stale siblings in the same _npx cache without deleting itself.
printf '{"dependencies":{"@linuxdynasty/debrief":"^0.1.0"}}\n' >"${work}/fake-npm/_npx/2b93377f80f3874f/package.json"
printf '{"dependencies":{"@linuxdynasty/debrief":"^%s"}}\n' "${cur_ver}" >"${work}/fake-npm/_npx/9999999999999999/package.json"
npx_prune_out="$(node "${fresh_pkg}/bin/debrief.mjs" install --harness claude)"
echo "${npx_prune_out}" | grep -q "pruned 1 stale npx cache slot(s) for @linuxdynasty/debrief"
test ! -d "${work}/fake-npm/_npx/2b93377f80f3874f"
test -d "${work}/fake-npm/_npx/9999999999999999"

# doctor no longer reports stale npx slots after install.
doc_after_prune="$(NPM_CONFIG_CACHE="${env_npm_cache}" node "${CLI}" doctor)"
if echo "${doc_after_prune}" | grep -q "stale npx"; then
	echo "FAIL: doctor still reported stale npx slots after install" >&2
	exit 1
fi
echo "ok - stale npx cache warning, dry-run preview, fail-closed semver, downgrade guard, auto-pruning, and @latest spec pinning verified"

# 9. Doctor warns when Codex .jsonl.zst archives exist and zstd is missing from PATH (and stays silent when zstd is present).
mkdir -p "${HOME}/.codex/sessions/2026/11" "${work}/bin-no-zstd" "${work}/bin-with-zstd"
printf 'fake-zst' >"${HOME}/.codex/sessions/2026/11/rollout-2026-11-26T10-00-00-00000000-0000-0000-0000-000000000001.jsonl.zst"
node_bin="$(command -v node)"
py_bin="$(command -v python3)"
ln -sf "${node_bin}" "${work}/bin-no-zstd/node"
ln -sf "${py_bin}" "${work}/bin-no-zstd/python3"
ln -sf "${node_bin}" "${work}/bin-with-zstd/node"
ln -sf "${py_bin}" "${work}/bin-with-zstd/python3"
cat >"${work}/bin-with-zstd/zstd" <<'EOF'
#!/bin/sh
exit 0
EOF
chmod +x "${work}/bin-with-zstd/zstd"

doc_no_zstd="$(PATH="${work}/bin-no-zstd" "${node_bin}" "${CLI}" doctor)"
echo "${doc_no_zstd}" | grep -q "Codex .jsonl.zst archive(s) but 'zstd' is not in PATH"
doc_with_zstd="$(PATH="${work}/bin-with-zstd" "${node_bin}" "${CLI}" doctor)"
if echo "${doc_with_zstd}" | grep -q "not in PATH"; then
	echo "FAIL: doctor warned about missing zstd even when zstd was in PATH" >&2
	exit 1
fi
rm -f "${HOME}/.codex/sessions/2026/11/rollout-2026-11-26T10-00-00-00000000-0000-0000-0000-000000000001.jsonl.zst"
echo "ok - doctor warns on Codex .jsonl.zst archives when zstd is missing and stays clean when zstd is present"

# 10. Atomic stageRuntime: clean upgrade, failure preservation, rename rollback, self-staging, no leftover siblings.
atomic_parent="${work}/atomic-rt"
atomic_dest="${atomic_parent}/runtime"
mkdir -p "${atomic_parent}"
for tag in v1 v2 v3; do
	pkg="${work}/pkg-${tag}"
	mkdir -p "${pkg}/bin" "${pkg}/hooks" "${pkg}/lib" "${pkg}/scripts" "${pkg}/skills/debrief"
	printf '#!/usr/bin/env node\nconsole.log("%s");\n' "${tag}" >"${pkg}/bin/debrief.mjs"
	chmod 755 "${pkg}/bin/debrief.mjs"
	printf '#!/usr/bin/env bash\necho "%s"\n' "${tag}" >"${pkg}/scripts/debrief.sh"
	chmod 755 "${pkg}/scripts/debrief.sh"
	printf '#!/usr/bin/env bash\necho "hook-%s"\n' "${tag}" >"${pkg}/hooks/skill-loaded.sh"
	chmod 755 "${pkg}/hooks/skill-loaded.sh"
	printf 'export const tag = "%s";\n' "${tag}" >"${pkg}/lib/marker.mjs"
	printf '# skill %s\n' "${tag}" >"${pkg}/skills/debrief/SKILL.md"
	printf '{"name":"@linuxdynasty/debrief","version":"0.0.%s"}\n' "${tag#v}" >"${pkg}/package.json"
done

DEBRIEF_RUNTIME_DIR="${atomic_dest}" node --input-type=module - "${ROOT}/lib/installer.mjs" "${atomic_parent}" "${atomic_dest}" "${work}/pkg-v1" "${work}/pkg-v2" "${work}/pkg-v3" <<'JS'
import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";

const [installerPath, parentDir, runtimeDir, pkgV1, pkgV2, pkgV3] = process.argv.slice(2);
const { stageRuntime } = await import(installerPath);

const noLeftovers = () => {
  const entries = fs.readdirSync(parentDir);
  const bad = entries.filter((e) => e.includes(".staging.") || e.includes(".old."));
  assert.deepEqual(bad, [], `unexpected leftover staging/backup dirs: ${bad.join(", ")}`);
};

const readVer = () => JSON.parse(fs.readFileSync(path.join(runtimeDir, "package.json"), "utf8")).version;

// 10a. Initial stage (v1) and atomic upgrade (v2) with executable permissions preserved.
assert.equal(stageRuntime(pkgV1, false), path.resolve(runtimeDir));
assert.equal(readVer(), "0.0.1");
noLeftovers();

assert.equal(stageRuntime(pkgV2, false), path.resolve(runtimeDir));
assert.equal(readVer(), "0.0.2");
assert.equal(fs.statSync(path.join(runtimeDir, "bin", "debrief.mjs")).mode & 0o111, 0o111);
assert.equal(fs.statSync(path.join(runtimeDir, "hooks", "skill-loaded.sh")).mode & 0o111, 0o111);
noLeftovers();

// 10b. Copy failure mid-staging leaves live v2 runtime untouched and cleans staging dir.
const origCopy = fs.copyFileSync;
let copies = 0;
fs.copyFileSync = (...args) => {
  copies += 1;
  if (copies === 2) {
    const err = new Error("simulated disk full");
    err.code = "ENOSPC";
    throw err;
  }
  return origCopy(...args);
};
try {
  assert.throws(() => stageRuntime(pkgV3, false), /simulated disk full/);
} finally {
  fs.copyFileSync = origCopy;
}
assert.equal(readVer(), "0.0.2", "live runtime must survive copy failure");
assert.ok(fs.existsSync(path.join(runtimeDir, "bin", "debrief.mjs")));
noLeftovers();

// 10c. Rename failure after moving live -> backup restores backup to live runtime.
const origRename = fs.renameSync;
let renames = 0;
fs.renameSync = (...args) => {
  renames += 1;
  if (renames === 2) {
    const err = new Error("simulated swap failure");
    err.code = "EPERM";
    throw err;
  }
  return origRename(...args);
};
try {
  assert.throws(() => stageRuntime(pkgV3, false), /simulated swap failure/);
} finally {
  fs.renameSync = origRename;
}
assert.equal(readVer(), "0.0.2", "rollback must restore live runtime after swap failure");
assert.ok(fs.existsSync(path.join(runtimeDir, "scripts", "debrief.sh")));
noLeftovers();

// 10d. Self-staging (pkgRoot === runtimeDir) succeeds without destroying live runtime.
assert.equal(stageRuntime(runtimeDir, false), path.resolve(runtimeDir));
assert.equal(readVer(), "0.0.2");
noLeftovers();
JS
echo "ok - atomic stageRuntime preserves live runtime on copy/swap failure and leaves no staging/backup dirs"

# 11. Narrow isDebriefHookEntry ownership: never deletes user hooks under a path containing /debrief/hooks/.
own_work="${work}/ownership"
own_home="${own_work}/home"
own_data="${own_work}/xdg-data"
own_cfg="${own_work}/xdg-config"
mkdir -p "${own_home}/.claude" "${own_home}/.codex" "${own_home}/.cursor"

cat >"${own_home}/.claude/settings.json" <<'EOF'
{
  "hooks": {
    "PostToolUse": [
      {"matcher": "Bash", "hooks": [{"type": "command", "command": "bash \"/Users/someone/debrief/hooks/custom-guard.sh\""}]}
    ]
  }
}
EOF
cat >"${own_home}/.codex/hooks.json" <<'EOF'
{
  "hooks": {
    "PostToolUse": [
      {"hooks": [{"type": "command", "command": "/Users/someone/debrief/hooks/custom-guard.sh"}]}
    ]
  }
}
EOF
cat >"${own_home}/.cursor/hooks.json" <<'EOF'
{
  "version": 1,
  "hooks": {
    "postToolUse": [
      {"command": "/Users/someone/debrief/hooks/custom-guard.sh"}
    ]
  }
}
EOF

# Direct unit checks on isDebriefHookEntry.
HOME="${own_home}" XDG_DATA_HOME="${own_data}" XDG_CONFIG_HOME="${own_cfg}" \
	node --input-type=module - "${ROOT}/lib/installer.mjs" "${own_data}" <<'JS'
import assert from "node:assert/strict";
import path from "node:path";

const [installerPath, xdgData] = process.argv.slice(2);
const { isDebriefHookEntry } = await import(installerPath);

// Unrelated user hooks in a repo named "debrief" must NEVER match.
assert.equal(isDebriefHookEntry({ command: "/Users/someone/debrief/hooks/custom-guard.sh" }), false);
assert.equal(
  isDebriefHookEntry({
    matcher: "Bash",
    hooks: [{ type: "command", command: 'bash "/Users/someone/debrief/hooks/custom-guard.sh"' }],
  }),
  false,
);
assert.equal(
  isDebriefHookEntry({
    matcher: "Bash",
    hooks: [{ type: "command", command: "/work/debrief/hooks/my-custom.sh" }],
  }),
  false,
);
assert.equal(
  isDebriefHookEntry({
    matcher: "Bash",
    hooks: [{ type: "command", command: "/work/debrief/runtime/hooks/custom.sh" }],
  }),
  false,
);

// Debrief's own marked hooks and managed runtime hooks MUST match.
assert.equal(isDebriefHookEntry({ _managed_by: "debrief-telemetry-hook" }), true);
assert.equal(
  isDebriefHookEntry({ command: 'bash "/any/path/cursor/skill-loaded.sh" # debrief-telemetry-hook' }),
  true,
);
assert.equal(
  isDebriefHookEntry({
    matcher: "Skill|Read",
    hooks: [{ type: "command", command: 'bash "/any/path/skill-loaded.sh" # debrief-telemetry-hook' }],
  }),
  true,
);
const managedHook = path.join(xdgData, "debrief", "runtime", "hooks", "skill-loaded.sh");
assert.equal(
  isDebriefHookEntry({
    matcher: "Skill|Read",
    hooks: [{ type: "command", command: `bash "${managedHook}"` }],
  }),
  true,
);
assert.equal(
  isDebriefHookEntry({
    matcher: "Skill|Read",
    hooks: [{ type: "command", command: `bash '${managedHook}'` }],
  }),
  true,
);

// Boundary anchoring: DEBRIEF_RUNTIME_DIR="/runtime" must NOT match mid-path "/Users/someone/runtime/hooks/...".
const prevRuntime = process.env.DEBRIEF_RUNTIME_DIR;
try {
  process.env.DEBRIEF_RUNTIME_DIR = "/runtime";
  assert.equal(
    isDebriefHookEntry({ command: 'bash "/Users/someone/runtime/hooks/custom.sh"' }),
    false,
  );
  assert.equal(
    isDebriefHookEntry({ command: "bash '/Users/someone/runtime/hooks/custom.sh'" }),
    false,
  );
  assert.equal(
    isDebriefHookEntry({ command: 'bash "/runtime/hooks/skill-loaded.sh"' }),
    true,
  );
  assert.equal(
    isDebriefHookEntry({ command: "bash '/runtime/hooks/skill-loaded.sh'" }),
    true,
  );
  assert.equal(
    isDebriefHookEntry({ command: "/runtime/hooks/skill-loaded.sh" }),
    true,
  );

  // Single-quoted managed path with an escaped apostrophe ('\'') matches reliably.
  process.env.DEBRIEF_RUNTIME_DIR = "/tmp/o'brien/runtime";
  assert.equal(
    isDebriefHookEntry({ command: "bash '/tmp/o'\\''brien/runtime/hooks/skill-loaded.sh'" }),
    true,
  );
  assert.equal(
    isDebriefHookEntry({ command: "bash '/other/tmp/o'\\''brien/runtime/hooks/custom.sh'" }),
    false,
  );
} finally {
  if (prevRuntime === undefined) delete process.env.DEBRIEF_RUNTIME_DIR;
  else process.env.DEBRIEF_RUNTIME_DIR = prevRuntime;
}
JS

# Doctor must classify user's /Users/someone/debrief/hooks/custom-guard.sh as external (not installed).
own_doc_before="$(HOME="${own_home}" XDG_DATA_HOME="${own_data}" XDG_CONFIG_HOME="${own_cfg}" node "${CLI}" doctor)"
for h in claude codex cursor; do
	echo "${own_doc_before}" | grep -Eq -- "- ${h}[[:space:]].*hooks=external"
done

# Install twice (upgrade/idempotency), then uninstall; user hook must survive every step.
HOME="${own_home}" XDG_DATA_HOME="${own_data}" XDG_CONFIG_HOME="${own_cfg}" \
	node "${CLI}" install --harness claude,codex,cursor --with-hooks --copy >/dev/null
HOME="${own_home}" XDG_DATA_HOME="${own_data}" XDG_CONFIG_HOME="${own_cfg}" \
	node "${CLI}" install --harness claude,codex,cursor --with-hooks --copy >/dev/null

python3 -B - "${own_home}" <<'PY'
import json, os, sys
home = sys.argv[1]
cl = json.load(open(os.path.join(home, ".claude", "settings.json")))
assert len(cl["hooks"]["PostToolUse"]) == 2, cl["hooks"]["PostToolUse"]
assert any("/Users/someone/debrief/hooks/custom-guard.sh" in json.dumps(e) for e in cl["hooks"]["PostToolUse"])
assert any("debrief-telemetry-hook" in json.dumps(e) for e in cl["hooks"]["PostToolUse"])

cx = json.load(open(os.path.join(home, ".codex", "hooks.json")))
assert len(cx["hooks"]["PostToolUse"]) == 2, cx["hooks"]["PostToolUse"]
assert any("/Users/someone/debrief/hooks/custom-guard.sh" in json.dumps(e) for e in cx["hooks"]["PostToolUse"])
assert any("debrief-telemetry-hook" in json.dumps(e) for e in cx["hooks"]["PostToolUse"])

cu = json.load(open(os.path.join(home, ".cursor", "hooks.json")))
assert len(cu["hooks"]["postToolUse"]) == 2, cu["hooks"]["postToolUse"]
assert any("/Users/someone/debrief/hooks/custom-guard.sh" in e.get("command", "") for e in cu["hooks"]["postToolUse"])
assert any("debrief-telemetry-hook" in e.get("command", "") for e in cu["hooks"]["postToolUse"])
PY

HOME="${own_home}" XDG_DATA_HOME="${own_data}" XDG_CONFIG_HOME="${own_cfg}" \
	node "${CLI}" uninstall --harness claude,codex,cursor >/dev/null

python3 -B - "${own_home}" <<'PY'
import json, os, sys
home = sys.argv[1]
cl = json.load(open(os.path.join(home, ".claude", "settings.json")))
assert len(cl["hooks"]["PostToolUse"]) == 1, cl["hooks"]["PostToolUse"]
assert "/Users/someone/debrief/hooks/custom-guard.sh" in json.dumps(cl["hooks"]["PostToolUse"])
assert "debrief-telemetry-hook" not in json.dumps(cl)

cx = json.load(open(os.path.join(home, ".codex", "hooks.json")))
assert len(cx["hooks"]["PostToolUse"]) == 1, cx["hooks"]["PostToolUse"]
assert "/Users/someone/debrief/hooks/custom-guard.sh" in json.dumps(cx["hooks"]["PostToolUse"])
assert "debrief-telemetry-hook" not in json.dumps(cx)

cu = json.load(open(os.path.join(home, ".cursor", "hooks.json")))
assert len(cu["hooks"]["postToolUse"]) == 1, cu["hooks"]["postToolUse"]
assert cu["hooks"]["postToolUse"][0]["command"] == "/Users/someone/debrief/hooks/custom-guard.sh"
assert "debrief-telemetry-hook" not in json.dumps(cu)
PY
echo "ok - isDebriefHookEntry preserves user hooks containing /debrief/hooks/ while managing debrief hooks"

# 12. Safe $ replacement, POSIX single-quoting, JS/TS escaping, live bash -c execution,
#     and expandHome with $& in HOME (XDG_DATA_HOME with $&, $$, $', $`, ", \).
dollar_work="${work}/dollar-test"
dollar_home="${dollar_work}/home"
dollar_cfg="${dollar_work}/xdg-config"
# Build path with literal $&, $$, $', $`, ", and \ without triggering SC2016 warnings.
dollar_seg="$(printf 'dir\044&\044\044_\044\047_\044\140_\042_\134_test')"
dollar_data="${dollar_work}/${dollar_seg}"
mkdir -p "${dollar_home}/.claude" "${dollar_home}/.codex" "${dollar_home}/.gemini/config" \
	"${dollar_cfg}/opencode" "${dollar_cfg}/muse" "${dollar_home}/.cursor" "${dollar_home}/.pi/agent"

HOME="${dollar_home}" XDG_DATA_HOME="${dollar_data}" XDG_CONFIG_HOME="${dollar_cfg}" \
	node "${CLI}" install --all --with-hooks --copy >/dev/null

# Also install Muse merged into a foreign hooks file under the same special XDG_DATA_HOME.
dollar_muse_cfg="${dollar_work}/xdg-config-muse-merged"
dollar_muse_foreign="${dollar_work}/foreign-muse-special.json"
mkdir -p "${dollar_muse_cfg}/muse"
cat >"${dollar_muse_foreign}" <<'EOF'
{
  "hooks": {
    "PreToolUse": [
      {"matcher": "bash", "hooks": [{"type": "command", "command": "echo keep-foreign"}]}
    ]
  }
}
EOF
python3 -B - "${dollar_muse_cfg}/muse/settings.json" "${dollar_muse_foreign}" <<'PY'
import json, sys
with open(sys.argv[1], "w", encoding="utf-8") as fh:
    json.dump({"schema_version": 1, "managed_hooks_path": sys.argv[2]}, fh)
PY
HOME="${dollar_home}" XDG_DATA_HOME="${dollar_data}" XDG_CONFIG_HOME="${dollar_muse_cfg}" \
	node "${CLI}" install --harness muse --with-hooks --merge-muse-hooks --copy >/dev/null

# OpenCode generated JS plugin must parse cleanly via node --check.
node --check "${dollar_cfg}/opencode/plugins/debrief-telemetry.js"

dollar_exec_tel="${dollar_work}/exec-tel"
mkdir -p "${dollar_exec_tel}"

python3 -B - "${dollar_home}" "${dollar_cfg}" "${dollar_data}" "${dollar_muse_foreign}" "${dollar_exec_tel}" <<'PY'
import json, os, re, subprocess, sys

home, cfg, data, muse_foreign, exec_tel = sys.argv[1:6]
expected_hooks_dir = os.path.join(data, "debrief", "runtime", "hooks")
expected_json_literal = json.dumps(expected_hooks_dir)

def sh_quote(arg):
    return "'" + arg.replace("'", "'\\''") + "'"

def expected_cmd(*rel_parts):
    return f"bash {sh_quote(os.path.join(expected_hooks_dir, *rel_parts))} # debrief-telemetry-hook"

# OpenCode JS plugin
oc_txt = open(os.path.join(cfg, "opencode", "plugins", "debrief-telemetry.js"), encoding="utf-8").read()
assert "%%HOOKS_DIR%%" not in oc_txt, oc_txt
assert f"const HOOKS_DIR = {expected_json_literal};" in oc_txt, oc_txt

# Pi TS extension
pi_txt = open(os.path.join(home, ".pi", "agent", "extensions", "debrief-telemetry.ts"), encoding="utf-8").read()
assert "%%HOOKS_DIR%%" not in pi_txt, pi_txt
assert f"const HOOKS_DIR = {expected_json_literal};" in pi_txt, pi_txt
m_pi = re.search(r"const HOOKS_DIR = (\".*\");", pi_txt)
assert m_pi and json.loads(m_pi.group(1)) == expected_hooks_dir, pi_txt

# Muse standalone hooks JSON (parses cleanly via JSON.parse even with $&, $$, ', `, ", \)
muse_path = os.path.join(data, "debrief", "muse-hooks.json")
muse_txt = open(muse_path, encoding="utf-8").read()
assert "%%HOOKS_DIR%%" not in muse_txt, muse_txt
muse_doc = json.loads(muse_txt)
muse_post_cmds = [
    h["command"]
    for entry in muse_doc["hooks"]["PostToolUse"]
    for h in entry.get("hooks", [])
]
muse_stop_cmds = [
    h["command"]
    for entry in muse_doc["hooks"]["StopFailure"]
    for h in entry.get("hooks", [])
]
assert muse_post_cmds == [expected_cmd("muse", "skill-loaded.sh")] * 2, muse_post_cmds
assert muse_stop_cmds == [expected_cmd("muse", "stop-failure.sh")], muse_stop_cmds

# Muse merged hooks JSON
muse_merged_doc = json.load(open(muse_foreign, encoding="utf-8"))
muse_merged_post = [
    h["command"]
    for entry in muse_merged_doc["hooks"]["PostToolUse"]
    for h in entry.get("hooks", [])
]
muse_merged_stop = [
    h["command"]
    for entry in muse_merged_doc["hooks"]["StopFailure"]
    for h in entry.get("hooks", [])
]
assert muse_merged_post == [expected_cmd("muse", "skill-loaded.sh")] * 2, muse_merged_post
assert muse_merged_stop == [expected_cmd("muse", "stop-failure.sh")], muse_merged_stop

# Claude, Codex, Agy, Cursor hook JSON configs
cl = json.load(open(os.path.join(home, ".claude", "settings.json"), encoding="utf-8"))
cl_skill_cmd = cl["hooks"]["PostToolUse"][0]["hooks"][0]["command"]
cl_stop_cmd = cl["hooks"]["StopFailure"][0]["hooks"][0]["command"]
assert cl_skill_cmd == expected_cmd("skill-loaded.sh"), cl_skill_cmd
assert cl_stop_cmd == expected_cmd("stop-failure.sh"), cl_stop_cmd

cx = json.load(open(os.path.join(home, ".codex", "hooks.json"), encoding="utf-8"))
cx_skill_cmd = cx["hooks"]["PostToolUse"][0]["hooks"][0]["command"]
assert cx_skill_cmd == expected_cmd("codex", "skill-loaded.sh"), cx_skill_cmd

ag = json.load(open(os.path.join(home, ".gemini", "config", "hooks.json"), encoding="utf-8"))
ag_skill_cmd = ag["debrief"]["PostToolUse"][0]["hooks"][0]["command"]
assert ag_skill_cmd == expected_cmd("agy", "skill-loaded.sh"), ag_skill_cmd

cu = json.load(open(os.path.join(home, ".cursor", "hooks.json"), encoding="utf-8"))
cu_skill_cmd = cu["hooks"]["postToolUse"][0]["command"]
assert cu_skill_cmd == expected_cmd("cursor", "skill-loaded.sh"), cu_skill_cmd

# Execute every generated shell hook command via bash -c with benign empty JSON {} on stdin.
exec_env = os.environ.copy()
exec_env["DEBRIEF_DATA_DIR"] = exec_tel
for label, cmd in [
    ("claude-skill", cl_skill_cmd),
    ("claude-stop", cl_stop_cmd),
    ("codex-skill", cx_skill_cmd),
    ("agy-skill", ag_skill_cmd),
    ("cursor-skill", cu_skill_cmd),
    ("muse-standalone-skill", muse_post_cmds[0]),
    ("muse-standalone-stop", muse_stop_cmds[0]),
    ("muse-merged-skill", muse_merged_post[0]),
    ("muse-merged-stop", muse_merged_stop[0]),
]:
    res = subprocess.run(
        ["bash", "-c", cmd],
        input="{}",
        text=True,
        capture_output=True,
        env=exec_env,
        check=False,
    )
    assert res.returncode == 0, f"{label} failed ({res.returncode}): stderr={res.stderr!r} cmd={cmd!r}"
    assert res.stderr == "", f"{label} emitted unexpected stderr: {res.stderr!r} cmd={cmd!r}"

# Feed a real skill-load payload to prove bash actually invokes the staged hook script at the literal path.
real_payload = json.dumps({
    "hook_event_name": "PostToolUse",
    "tool_name": "Skill",
    "session_id": "dollar000001",
    "tool_input": {"skill": "debrief"},
})
res_real = subprocess.run(
    ["bash", "-c", cl_skill_cmd],
    input=real_payload,
    text=True,
    capture_output=True,
    env=exec_env,
    check=False,
)
assert res_real.returncode == 0 and res_real.stderr == "", (res_real.returncode, res_real.stderr)
tel_log = os.path.join(exec_tel, "skills-usage.jsonl")
assert os.path.isfile(tel_log), f"expected telemetry output at {tel_log}"
rows = [json.loads(line) for line in open(tel_log, encoding="utf-8") if line.strip()]
assert len(rows) == 1 and rows[0]["detail"]["skill"] == "debrief", rows
PY

# Direct test of expandHome with $& in HOME and ~/ overrides in DEBRIEF_DATA_DIR / DEBRIEF_RUNTIME_DIR.
dollar_home_special="${dollar_work}/$(printf 'home_\044&\044\044_user')"
# shellcheck disable=SC2088
HOME="${dollar_home_special}" DEBRIEF_DATA_DIR="~/custom-data" DEBRIEF_RUNTIME_DIR="~/custom-runtime" \
	node --input-type=module - "${ROOT}/lib/installer.mjs" "${dollar_home_special}" <<'JS'
import assert from "node:assert/strict";
import path from "node:path";

const [installerPath, expectedHome] = process.argv.slice(2);
const { debriefDataDir, debriefRuntimeDir } = await import(installerPath);

assert.equal(debriefDataDir(), path.join(expectedHome, "custom-data"));
assert.equal(debriefRuntimeDir(), path.join(expectedHome, "custom-runtime"));

process.env.DEBRIEF_DATA_DIR = "~";
process.env.DEBRIEF_RUNTIME_DIR = "~";
assert.equal(debriefDataDir(), expectedHome);
assert.equal(debriefRuntimeDir(), expectedHome);
JS
echo "ok - POSIX single-quoted hooks execute cleanly via bash -c, JS/TS/JSON escape special chars, and expandHome preserves \$& in HOME"

# 13. Complete --uninstall cleanup: removes managed CLI symlink & staged runtime while preserving user data & unrelated binaries.
uninst_work="${work}/uninstall-cleanup"
uninst_home="${uninst_work}/home"
uninst_data="${uninst_work}/xdg-data"
uninst_cfg="${uninst_work}/xdg-config"
mkdir -p "${uninst_home}/.claude" "${uninst_home}/.pi/agent" "${uninst_data}/debrief/cache" \
	"${uninst_data}/debrief/debrief-cache/meta" "${uninst_data}/debrief/debrief-reports/snapshots"

# Seed user telemetry, cache, and snapshots alongside staged runtime.
printf '{"skill":"debrief"}\n' >"${uninst_data}/debrief/skills-usage.jsonl"
printf '{"ok":true}\n' >"${uninst_data}/debrief/cache/meta.json"
printf '{"session":"s1"}\n' >"${uninst_data}/debrief/debrief-cache/meta/s1.json"
printf '{"snap":1}\n' >"${uninst_data}/debrief/debrief-reports/snapshots/snap-1.json"

HOME="${uninst_home}" XDG_DATA_HOME="${uninst_data}" XDG_CONFIG_HOME="${uninst_cfg}" \
	node "${CLI}" install --harness claude,pi --with-hooks --copy >/dev/null
test -L "${uninst_home}/.local/bin/debrief"
test -d "${uninst_data}/debrief/runtime"

# 13a. Partial uninstall (--harness pi) keeps CLI symlink & staged runtime while claude remains installed.
HOME="${uninst_home}" XDG_DATA_HOME="${uninst_data}" XDG_CONFIG_HOME="${uninst_cfg}" \
	node "${CLI}" uninstall --harness pi >/dev/null
test -L "${uninst_home}/.local/bin/debrief"
test -d "${uninst_data}/debrief/runtime"
test -f "${uninst_home}/.claude/skills/debrief/SKILL.md"

# 13b. --dry-run previews CLI link & runtime removal without deleting anything.
dry_uninst_out="$(HOME="${uninst_home}" XDG_DATA_HOME="${uninst_data}" XDG_CONFIG_HOME="${uninst_cfg}" \
	node "${CLI}" install --uninstall --harness claude --dry-run)"
echo "${dry_uninst_out}" | grep -q "\[dry-run\] remove CLI link:"
echo "${dry_uninst_out}" | grep -q "\[dry-run\] remove runtime:"
test -L "${uninst_home}/.local/bin/debrief"
test -d "${uninst_data}/debrief/runtime"

# 13c. Uninstalling the last remaining harness (via --uninstall) removes CLI symlink & runtime, keeping user data intact.
HOME="${uninst_home}" XDG_DATA_HOME="${uninst_data}" XDG_CONFIG_HOME="${uninst_cfg}" \
	node "${CLI}" install --uninstall --harness claude >/dev/null
test ! -L "${uninst_home}/.local/bin/debrief"
test ! -e "${uninst_home}/.local/bin/debrief"
test ! -e "${uninst_data}/debrief/runtime"
test -f "${uninst_data}/debrief/skills-usage.jsonl"
test -f "${uninst_data}/debrief/cache/meta.json"
test -f "${uninst_data}/debrief/debrief-cache/meta/s1.json"
test -f "${uninst_data}/debrief/debrief-reports/snapshots/snap-1.json"

# 13d. Safety guard: --uninstall NEVER deletes an unrelated user binary or unrelated symlink at ~/.local/bin/debrief.
mkdir -p "${uninst_home}/.local/bin" "${uninst_work}/other-tool"
printf '#!/bin/sh\necho custom-binary\n' >"${uninst_home}/.local/bin/debrief"
chmod +x "${uninst_home}/.local/bin/debrief"
HOME="${uninst_home}" XDG_DATA_HOME="${uninst_data}" XDG_CONFIG_HOME="${uninst_cfg}" \
	node "${CLI}" uninstall --all >/dev/null
test -f "${uninst_home}/.local/bin/debrief"
grep -q "custom-binary" "${uninst_home}/.local/bin/debrief"

printf '#!/bin/sh\necho other-tool\n' >"${uninst_work}/other-tool/debrief"
chmod +x "${uninst_work}/other-tool/debrief"
ln -sf "${uninst_work}/other-tool/debrief" "${uninst_home}/.local/bin/debrief"
HOME="${uninst_home}" XDG_DATA_HOME="${uninst_data}" XDG_CONFIG_HOME="${uninst_cfg}" \
	node "${CLI}" uninstall --all >/dev/null
test -L "${uninst_home}/.local/bin/debrief"
test "$(readlink "${uninst_home}/.local/bin/debrief")" = "${uninst_work}/other-tool/debrief"

# 13e. Dangling managed CLI symlink whose target traverses a symlinked ancestor (simulating /var -> /private/var).
real_anc="${uninst_work}/private-var-root"
sym_anc="${uninst_work}/var-root"
mkdir -p "${real_anc}"
ln -s "${real_anc}" "${sym_anc}"

# Case A: symlink target uses symlinked ancestor, XDG_DATA_HOME uses real ancestor (target runtime missing -> dangling).
ln -sf "${sym_anc}/debrief/runtime/bin/debrief.mjs" "${uninst_home}/.local/bin/debrief"
test -L "${uninst_home}/.local/bin/debrief"
test ! -e "${uninst_home}/.local/bin/debrief"
HOME="${uninst_home}" XDG_DATA_HOME="${real_anc}" XDG_CONFIG_HOME="${uninst_cfg}" \
	node "${CLI}" uninstall --all >/dev/null
test ! -L "${uninst_home}/.local/bin/debrief"

# Case B: symlink target uses real ancestor, XDG_DATA_HOME uses symlinked ancestor (target runtime missing -> dangling).
ln -sf "${real_anc}/debrief/runtime/bin/debrief.mjs" "${uninst_home}/.local/bin/debrief"
test -L "${uninst_home}/.local/bin/debrief"
test ! -e "${uninst_home}/.local/bin/debrief"
HOME="${uninst_home}" XDG_DATA_HOME="${sym_anc}" XDG_CONFIG_HOME="${uninst_cfg}" \
	node "${CLI}" uninstall --all >/dev/null
test ! -L "${uninst_home}/.local/bin/debrief"

# 13f. Safety guard: --uninstall refuses to delete an overridden DEBRIEF_RUNTIME_DIR containing .git (dir or worktree file).
dev_repo="${uninst_work}/dev-checkout"
mkdir -p "${dev_repo}/bin" "${dev_repo}/scripts" "${dev_repo}/.git"
printf '#!/usr/bin/env node\n' >"${dev_repo}/bin/debrief.mjs"
printf '#!/usr/bin/env bash\n' >"${dev_repo}/scripts/debrief.sh"
HOME="${uninst_home}" XDG_DATA_HOME="${uninst_data}" XDG_CONFIG_HOME="${uninst_cfg}" \
	DEBRIEF_RUNTIME_DIR="${dev_repo}" node "${CLI}" uninstall --all >/dev/null
test -d "${dev_repo}"
test -f "${dev_repo}/bin/debrief.mjs"

dev_wt="${uninst_work}/dev-worktree"
mkdir -p "${dev_wt}/bin" "${dev_wt}/scripts"
printf 'gitdir: ../dev-checkout/.git/worktrees/dev\n' >"${dev_wt}/.git"
printf '#!/usr/bin/env node\n' >"${dev_wt}/bin/debrief.mjs"
printf '#!/usr/bin/env bash\n' >"${dev_wt}/scripts/debrief.sh"
HOME="${uninst_home}" XDG_DATA_HOME="${uninst_data}" XDG_CONFIG_HOME="${uninst_cfg}" \
	DEBRIEF_RUNTIME_DIR="${dev_wt}" node "${CLI}" uninstall --all >/dev/null
test -d "${dev_wt}"
test -f "${dev_wt}/bin/debrief.mjs"
echo "ok - --uninstall removes managed/dangling CLI symlinks & staged runtime while preserving user data, unrelated binaries, and git checkouts"

# 14. Install ownership guard on ~/.local/bin/debrief: never overwrites unrelated regular files or foreign symlinks,
#     while still updating managed debrief symlinks cleanly.
bin_guard_work="${work}/bin-guard"
bin_guard_home="${bin_guard_work}/home"
bin_guard_data="${bin_guard_work}/xdg-data"
bin_guard_cfg="${bin_guard_work}/xdg-config"
mkdir -p "${bin_guard_home}/.claude" "${bin_guard_home}/.local/bin" "${bin_guard_work}/other-tool"

# 14a. Unrelated regular file at ~/.local/bin/debrief is preserved on both --dry-run and real install.
printf '#!/bin/sh\necho user-owned-binary\n' >"${bin_guard_home}/.local/bin/debrief"
chmod +x "${bin_guard_home}/.local/bin/debrief"
HOME="${bin_guard_home}" XDG_DATA_HOME="${bin_guard_data}" XDG_CONFIG_HOME="${bin_guard_cfg}" \
	node "${CLI}" install --harness claude --copy --dry-run >"${bin_guard_work}/dry-file.out" 2>"${bin_guard_work}/dry-file.err"
grep -q "skipped CLI link: ${bin_guard_home}/.local/bin/debrief exists and is not managed by debrief" "${bin_guard_work}/dry-file.err"

HOME="${bin_guard_home}" XDG_DATA_HOME="${bin_guard_data}" XDG_CONFIG_HOME="${bin_guard_cfg}" \
	node "${CLI}" install --harness claude --copy >"${bin_guard_work}/file.out" 2>"${bin_guard_work}/file.err"
grep -q "skipped CLI link: ${bin_guard_home}/.local/bin/debrief exists and is not managed by debrief" "${bin_guard_work}/file.err"
test -f "${bin_guard_home}/.local/bin/debrief"
test ! -L "${bin_guard_home}/.local/bin/debrief"
grep -q "user-owned-binary" "${bin_guard_home}/.local/bin/debrief"
test -f "${bin_guard_home}/.claude/skills/debrief/SKILL.md"

# 14b. Foreign symlink (live and dangling) at ~/.local/bin/debrief is preserved with warning.
printf '#!/bin/sh\necho foreign-tool\n' >"${bin_guard_work}/other-tool/debrief"
chmod +x "${bin_guard_work}/other-tool/debrief"
ln -sf "${bin_guard_work}/other-tool/debrief" "${bin_guard_home}/.local/bin/debrief"
HOME="${bin_guard_home}" XDG_DATA_HOME="${bin_guard_data}" XDG_CONFIG_HOME="${bin_guard_cfg}" \
	node "${CLI}" install --harness claude --copy >"${bin_guard_work}/foreign.out" 2>"${bin_guard_work}/foreign.err"
grep -q "skipped CLI link: ${bin_guard_home}/.local/bin/debrief exists and is not managed by debrief" "${bin_guard_work}/foreign.err"
test -L "${bin_guard_home}/.local/bin/debrief"
test "$(readlink "${bin_guard_home}/.local/bin/debrief")" = "${bin_guard_work}/other-tool/debrief"

ln -sf "${bin_guard_work}/other-tool/missing-tool" "${bin_guard_home}/.local/bin/debrief"
HOME="${bin_guard_home}" XDG_DATA_HOME="${bin_guard_data}" XDG_CONFIG_HOME="${bin_guard_cfg}" \
	node "${CLI}" install --harness claude --copy >"${bin_guard_work}/dangling-foreign.out" 2>"${bin_guard_work}/dangling-foreign.err"
grep -q "skipped CLI link: ${bin_guard_home}/.local/bin/debrief exists and is not managed by debrief" "${bin_guard_work}/dangling-foreign.err"
test -L "${bin_guard_home}/.local/bin/debrief"
test "$(readlink "${bin_guard_home}/.local/bin/debrief")" = "${bin_guard_work}/other-tool/missing-tool"

# 14c. Managed debrief symlinks (linked pkgRoot -> staged runtime, and staged runtime -> linked pkgRoot) update cleanly with no warning.
ln -sf "${ROOT}/bin/debrief.mjs" "${bin_guard_home}/.local/bin/debrief"
HOME="${bin_guard_home}" XDG_DATA_HOME="${bin_guard_data}" XDG_CONFIG_HOME="${bin_guard_cfg}" \
	node "${CLI}" install --harness claude --copy >"${bin_guard_work}/managed-copy.out" 2>"${bin_guard_work}/managed-copy.err"
test ! -s "${bin_guard_work}/managed-copy.err"
test -L "${bin_guard_home}/.local/bin/debrief"
test "$(readlink "${bin_guard_home}/.local/bin/debrief")" = "${bin_guard_data}/debrief/runtime/bin/debrief.mjs"

HOME="${bin_guard_home}" XDG_DATA_HOME="${bin_guard_data}" XDG_CONFIG_HOME="${bin_guard_cfg}" \
	node "${CLI}" install --harness claude >"${bin_guard_work}/managed-link.out" 2>"${bin_guard_work}/managed-link.err"
test ! -s "${bin_guard_work}/managed-link.err"
test -L "${bin_guard_home}/.local/bin/debrief"
test "$(readlink "${bin_guard_home}/.local/bin/debrief")" = "${ROOT}/bin/debrief.mjs"
echo "ok - install CLI link guard preserves unrelated files/symlinks while updating managed debrief symlinks cleanly"

echo "PASS test-installer: 15 checks green"
