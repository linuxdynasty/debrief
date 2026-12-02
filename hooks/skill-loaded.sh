#!/usr/bin/env bash
# skill-loaded.sh — PostToolUse telemetry hook for skill invocations.
# Records a content-free `skill-load` event in skills-usage.jsonl.
# Never blocks, never writes stdout, always exits 0.
set -u

[ "${DEBRIEF_TELEMETRY_OFF:-0}" = "1" ] && exit 0

INPUT="$(cat)"
[ -n "${INPUT}" ] || exit 0

# Pure-bash fast-path: skip Python completely on ordinary Read calls that touch
# neither SKILL.md nor a Skill/skill tool invocation.
case "${INPUT}" in
	*Skill*|*skill*|*SKILL*) ;;
	*) exit 0 ;;
esac

# shellcheck source=hooks/lib/telemetry-events.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/telemetry-events.sh" 2>/dev/null || exit 0

command -v python3 >/dev/null 2>&1 || exit 0

ERR_FILE="$(mktemp "${TMPDIR:-/tmp}/debrief-skill-loaded.XXXXXX" 2>/dev/null || true)"
if [ -n "${ERR_FILE}" ]; then
	trap 'rm -f "${ERR_FILE}"' EXIT
fi
PARSED="$(printf '%s' "${INPUT}" | python3 -B -c '
import json, re, sys
try:
    d = json.load(sys.stdin)
except Exception as exc:
    sys.stderr.write(f"json parse: {exc}\n")
    raise SystemExit(0)
if not isinstance(d, dict):
    raise SystemExit(0)
sid = re.sub(r"[\t\r\n]+", "-", str(d.get("session_id") or d.get("thread_id") or "").strip())[:64]
if not sid:
    raise SystemExit(0)
ti = d.get("tool_input") or {}
if isinstance(ti, str):
    try:
        ti = json.loads(ti)
    except Exception:
        ti = {}
if not isinstance(ti, dict):
    ti = {}
tname = str(d.get("tool_name") or "").strip().lower()
if tname in ("edit", "write", "multiedit", "edit_file", "write_file", "apply_patch"):
    raise SystemExit(0)
name = ""
if tname not in ("read", "read_file", "view_file"):
    for key in ("skill", "skill_name", "name"):
        v = ti.get(key)
        if isinstance(v, str) and v.strip():
            name = v.strip().split(":")[-1]
            break
if not name:
    for key in ("file_path", "filePath", "path", "Path", "AbsolutePath"):
        v = ti.get(key)
        if isinstance(v, str):
            m = re.search(r"(?:^|[/\\])([A-Za-z0-9._-]+)[/\\]SKILL\.md$", v.strip())
            if m and m.group(1).lower() not in ("skill", "skills", ".", ".."):
                name = m.group(1)
                break
safe = re.sub(r"[^a-zA-Z0-9._-]", "", name)[:40]
if safe:
    print(f"{sid}\t{safe}")
' 2>"${ERR_FILE:-/dev/null}")" || PARSED=""

if [ -n "${ERR_FILE}" ]; then
	if [ -s "${ERR_FILE}" ]; then
		debrief_telemetry_error "skill-loaded.sh" "$(head -n 1 "${ERR_FILE}")"
	fi
	rm -f "${ERR_FILE}"
fi

[ -n "${PARSED}" ] || exit 0
SID="${PARSED%%	*}"
SAFE="${PARSED#*	}"
[ -n "${SID}" ] && [ -n "${SAFE}" ] || exit 0
DEBRIEF_HOOK_NAME="skill-loaded.sh" debrief_event "skill-load" "${SID}" "skill=${SAFE}"
exit 0
