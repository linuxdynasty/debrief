#!/usr/bin/env bash
# hooks/codex/skill-loaded.sh — Codex PostToolUse telemetry adapter.
# Translates Codex skill tool calls or SKILL.md reads to hooks/skill-loaded.sh
# with DEBRIEF_HARNESS=codex. Never blocks, always exits 0.
set -uo pipefail

HOOK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CORE_HOOK="${HOOK_DIR}/skill-loaded.sh"
[ -x "${CORE_HOOK}" ] || exit 0
command -v python3 >/dev/null 2>&1 || exit 0

export DEBRIEF_HARNESS=codex
payload="$(cat)"
[ -n "${payload}" ] || exit 0

normalized="$(printf '%s' "${payload}" | python3 -B -c '
import json, os, re, sys
try:
    d = json.load(sys.stdin)
except Exception:
    raise SystemExit(0)
if not isinstance(d, dict):
    raise SystemExit(0)
sid = str(d.get("session_id") or d.get("thread_id") or "").strip()
if not sid:
    raise SystemExit(0)
ti = d.get("tool_input")
if isinstance(ti, str):
    try:
        ti = json.loads(ti)
    except Exception:
        ti = {"raw": ti}
if not isinstance(ti, dict):
    ti = {}
NON_SK = {"", ".", "..", "skill", "skills"}
READ_TOOLS = {"read", "read_file", "view_file"}
SHELL_TOOLS = {"exec", "exec_command", "shell", "shell_command", "bash", "run_command", "container.exec"}
READ_CMDS = {"cat", "head", "tail", "sed", "less", "more", "bat", "nl"}
skill = ""
tname = str(d.get("tool_name") or "").strip().lower()
if tname in ("skill", "read_skill"):
    for key in ("skill", "skill_name", "name", "id"):
        v = ti.get(key)
        if isinstance(v, str) and v.strip():
            skill = v.strip().split(":")[-1]
            break
elif not tname:
    for key in ("skill", "skill_name"):
        v = ti.get(key)
        if isinstance(v, str) and v.strip():
            skill = v.strip().split(":")[-1]
            break
elif tname in READ_TOOLS:
    for key in ("path", "file_path", "filePath", "Path", "AbsolutePath"):
        v = ti.get(key)
        if isinstance(v, str):
            m = re.search(r"(?:^|[/\\])([A-Za-z0-9._-]+)[/\\]SKILL\.md$", v.strip().strip("\"\x27"))
            if m and m.group(1).lower() not in NON_SK:
                skill = m.group(1)
                break
elif tname in SHELL_TOOLS:
    cmd_val = ti.get("cmd") or ti.get("command") or ti.get("raw") or ""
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
if not skill:
    raise SystemExit(0)
print(json.dumps({
    "hook_event_name": "PostToolUse",
    "tool_name": "Skill",
    "session_id": sid,
    "tool_input": {"skill": skill},
}, separators=(",", ":")))
' 2>/dev/null)" || exit 0

[ -n "${normalized}" ] || exit 0
printf '%s' "${normalized}" | bash "${CORE_HOOK}"
exit 0
