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
python3 -B - "${HOME}" "${XDG_CONFIG_HOME}" <<'PY'
import json, os, sys
home, cfg = sys.argv[1:3]
assert not os.path.exists(os.path.join(home, ".claude", "skills", "debrief"))
assert not os.path.exists(os.path.join(cfg, "opencode", "plugins", "debrief-telemetry.js"))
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
DEBRIEF_DATA_DIR="${other_data}" node "${CLI}" uninstall --all >/dev/null
echo "ok - staged runtime stays under XDG_DATA_HOME/debrief/runtime even when DEBRIEF_DATA_DIR is overridden"

# 7. The package excludes local bytecode but includes the offline font runtime.
mkdir -p "$(dirname "${probe}")"
printf 'packaging probe' >"${probe}"
npm pack --dry-run --json >"${work}/pack.json"
python3 -B - "${work}/pack.json" <<'PY'
import json, sys
pack = json.load(open(sys.argv[1]))[0]
files = {entry["path"] for entry in pack["files"]}
assert not any(path.endswith((".pyc", ".pyo")) or "__pycache__" in path for path in files), sorted(files)
required = {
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

echo "PASS test-installer: 10 checks green"
