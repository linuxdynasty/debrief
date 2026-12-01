#!/usr/bin/env bash
# hooks/cursor/skill-loaded.sh — Cursor hooks.json v1 postToolUse telemetry hook.
# Strictly filters for read-only SKILL.md operations and appends a content-free
# `skill-load` event via hooks/lib/telemetry-events.sh with DEBRIEF_HARNESS=cursor.
# Never blocks, never writes stdout, always exits 0.
set -uo pipefail

# shellcheck source=hooks/lib/telemetry-events.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib/telemetry-events.sh" 2>/dev/null || exit 0

INPUT="$(cat)"
[ -n "${INPUT}" ] || exit 0
command -v python3 >/dev/null 2>&1 || exit 0

PARSED="$(printf '%s' "${INPUT}" | python3 -B -c '
import json, os, re, sys
try:
    d = json.load(sys.stdin)
except Exception:
    raise SystemExit(0)
if not isinstance(d, dict):
    raise SystemExit(0)
raw_sid = str(
    d.get("conversation_id")
    or d.get("session_id")
    or d.get("conversationId")
    or d.get("sessionId")
    or ""
).strip()
sid = re.sub(r"[^A-Za-z0-9._-]", "-", raw_sid)[:12]
if not sid:
    raise SystemExit(0)
ti = d.get("tool_input")
if ti is None:
    ti = d.get("toolInput")
if ti is None:
    ti = d.get("arguments")
if isinstance(ti, str):
    try:
        ti = json.loads(ti)
    except Exception:
        ti = {"raw": ti}
if not isinstance(ti, dict):
    ti = {}

NON_SK = {"", ".", "..", "skill", "skills"}
READ_TOOLS = {"read", "read_file", "view_file", "readfile"}
SHELL_TOOLS = {"shell", "bash", "run_terminal_cmd", "run_command", "terminal", "exec", "exec_command"}
READ_CMDS = {"cat", "head", "tail", "sed", "less", "more", "bat", "nl"}
tname = str(d.get("tool_name") or d.get("toolName") or "").strip().lower()
skill = ""

if tname in ("skill", "read_skill"):
    for key in ("skill", "skill_name", "name"):
        v = ti.get(key)
        if isinstance(v, str) and v.strip():
            skill = v.strip().split(":")[-1]
            break
elif tname in READ_TOOLS:
    for key in ("path", "file_path", "filePath", "target_file", "targetFile", "relative_workspace_path", "Path", "AbsolutePath"):
        v = ti.get(key)
        if isinstance(v, str):
            m = re.search(r"(?:^|[/\\])([A-Za-z0-9._-]+)[/\\]SKILL\.md$", v.strip().strip("\"\x27"))
            if m and m.group(1).lower() not in NON_SK:
                skill = m.group(1)
                break
elif tname in SHELL_TOOLS:
    cmd_val = ti.get("command") or ti.get("cmd") or ti.get("command_line") or ti.get("CommandLine") or ti.get("raw") or ""
    if isinstance(cmd_val, list):
        cmd_val = cmd_val[-1] if (len(cmd_val) >= 3 and cmd_val[1] in ("-c", "-lc")) else " ".join(str(x) for x in cmd_val)
    if isinstance(cmd_val, str) and "SKILL.md" in cmd_val:
        for seg in re.split(r"(?:&&|\|\||[;|\n])", cmd_val):
            if "SKILL.md" not in seg or re.search(r">{1,2}\s*[\"\x27]?[^\s\"\x27]*SKILL\.md(?=$|[\s\"\x27`,;)\]}])", seg):
                continue
            cmd = ""
            for tok in seg.strip().split():
                if "=" in tok and not tok.startswith(("/", ".", "-")):
                    continue
                base = os.path.basename(tok.strip("\"\x27")).lower()
                if base in ("env", "command"):
                    continue
                cmd = base
                break
            if cmd not in READ_CMDS:
                continue
            if cmd == "sed" and re.search(r"(?:^|\s)-(?:[A-Za-z]*i|-in-place)\b", seg):
                continue
            m = re.search(r"(?:^|[\s\"\x27(=])([A-Za-z0-9._~:/\\-]*[A-Za-z0-9._-]+)[/\\]SKILL\.md(?=$|[\s\"\x27`,;)\]}])", seg)
            if m:
                cand = m.group(1).replace("\\", "/").rsplit("/", 1)[-1]
                if cand.lower() not in NON_SK:
                    skill = cand
                    break

safe = re.sub(r"[^A-Za-z0-9._-]", "", skill)[:40]
if safe:
    print(f"{sid}\t{safe}")
' 2>/dev/null)" || exit 0

[ -n "${PARSED}" ] || exit 0
SID="${PARSED%%	*}"
SAFE="${PARSED#*	}"
[ -n "${SID}" ] && [ -n "${SAFE}" ] || exit 0
export DEBRIEF_HARNESS=cursor
debrief_event "skill-load" "${SID}" "skill=${SAFE}"
exit 0
