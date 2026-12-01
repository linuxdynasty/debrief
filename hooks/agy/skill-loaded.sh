#!/usr/bin/env bash
# hooks/agy/skill-loaded.sh — Antigravity (agy) PostToolUse telemetry adapter
# for read_file|view_file on SKILL.md. Translates camelCase agy envelopes to
# hooks/skill-loaded.sh with DEBRIEF_HARNESS=agy. Always exits 0 with {}.
set -uo pipefail

HOOK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CORE_HOOK="${HOOK_DIR}/skill-loaded.sh"
[ -x "${CORE_HOOK}" ] || { printf '{}\n'; exit 0; }
command -v python3 >/dev/null 2>&1 || { printf '{}\n'; exit 0; }

export DEBRIEF_HARNESS=agy
payload="$(cat)"
if [ -n "${payload}" ]; then
	normalized="$(printf '%s' "${payload}" | python3 -B -c '
import json, re, sys

def unquote(val):
    if not isinstance(val, str):
        return ""
    s = val.strip()
    if len(s) >= 2 and s[0] == "\"" and s[-1] == "\"":
        try:
            dec = json.loads(s)
            if isinstance(dec, str):
                return dec.strip()
        except ValueError:
            return s[1:-1].strip()
    return s

try:
    d = json.load(sys.stdin)
except Exception:
    raise SystemExit(0)
if not isinstance(d, dict):
    raise SystemExit(0)
if d.get("error"):
    raise SystemExit(0)
tc = d.get("toolCall") if isinstance(d.get("toolCall"), dict) else {}
if tc.get("error"):
    raise SystemExit(0)
tname_raw = tc.get("name") or d.get("toolName") or d.get("tool_name") or ""
tname = tname_raw.strip().lower() if isinstance(tname_raw, str) else ""
if tname and tname not in ("read_file", "view_file"):
    raise SystemExit(0)
sid = re.sub(
    r"[\t\r\n]+",
    "-",
    str(d.get("sessionId") or d.get("conversationId") or d.get("session_id") or "").strip(),
)
if not sid:
    raise SystemExit(0)
ti = (
    tc.get("args")
    or tc.get("arguments")
    or tc.get("toolInput")
    or d.get("toolInput")
    or d.get("tool_input")
    or d.get("arguments")
    or {}
)
if isinstance(ti, str):
    try:
        ti = json.loads(ti)
    except Exception:
        ti = {}
if not isinstance(ti, dict):
    ti = {}
path = ""
for key in ("Path", "path", "filePath", "file_path", "AbsolutePath"):
    v = unquote(ti.get(key))
    if v:
        path = v
        break
m = re.search(r"(?:^|[/\\])([A-Za-z0-9._-]+)[/\\]SKILL\.md$", path)
if not m or m.group(1).lower() in ("skill", "skills", ".", ".."):
    raise SystemExit(0)
print(json.dumps({
    "hook_event_name": "PostToolUse",
    "tool_name": "Skill",
    "session_id": sid,
    "tool_input": {"skill": m.group(1)},
}, separators=(",", ":")))
' 2>/dev/null)" || normalized=""
	if [ -n "${normalized}" ]; then
		printf '%s' "${normalized}" | bash "${CORE_HOOK}" >/dev/null 2>&1 || true
	fi
fi
printf '{}\n'
exit 0
