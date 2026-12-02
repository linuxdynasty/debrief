#!/usr/bin/env bash
# telemetry-events.sh — sourced by debrief telemetry hooks, never run on its own.
#
# Appends one local-only, content-free JSONL event per call to
# $DEBRIEF_DATA_DIR/skills-usage.jsonl (default $XDG_DATA_HOME/debrief/skills-usage.jsonl),
# guarded by fcntl.flock on .skills-usage.lock and rotated at 5 MiB keeping one .1 spare.
#
# Fail-open contract: every failure path exits/returns 0 without writing stdout/stderr,
# logging diagnostics to capped $DEBRIEF_DATA_DIR/telemetry-errors.log (64 KiB / 200 lines).
# Opt-out: set DEBRIEF_TELEMETRY_OFF=1.
#
# debrief_event <type> <session_id> [key=value ...]
#   type:       skill-load | model-failure
#   session_id: any session string; sanitized and capped at 64 chars.
#   key=value:  safe scalar detail fields (skill=..., category=...).

DEBRIEF_TELEMETRY_MAX_BYTES="${DEBRIEF_TELEMETRY_MAX_BYTES:-5242880}"
DEBRIEF_TELEMETRY_ERR_MAX_BYTES="${DEBRIEF_TELEMETRY_ERR_MAX_BYTES:-65536}"
DEBRIEF_TELEMETRY_ERR_MAX_LINES="${DEBRIEF_TELEMETRY_ERR_MAX_LINES:-200}"

debrief_telemetry_error() { # hook_name message
	local hook_name="${1:-telemetry-events.sh}" msg="${2:-unknown error}"
	[ -n "${msg}" ] || return 0
	local data_dir="${DEBRIEF_DATA_DIR:-${XDG_DATA_HOME:-${HOME:-}/.local/share}/${DEBRIEF_APP_NAME:-debrief}}"
	[ -n "${data_dir}" ] || return 0
	if command -v python3 >/dev/null 2>&1; then
		DEBRIEF_ERR_DIR="${data_dir}" DEBRIEF_ERR_HOOK="${hook_name}" \
		DEBRIEF_ERR_MSG="${msg}" \
		DEBRIEF_ERR_MAX_BYTES="${DEBRIEF_TELEMETRY_ERR_MAX_BYTES}" \
		DEBRIEF_ERR_MAX_LINES="${DEBRIEF_TELEMETRY_ERR_MAX_LINES}" \
		python3 -B -c '
import datetime
import os
import re

try:
    import fcntl
except ImportError:
    fcntl = None

try:
    logdir = os.path.expanduser(os.environ.get("DEBRIEF_ERR_DIR") or "")
    if not logdir:
        raise SystemExit(0)
    os.makedirs(logdir, exist_ok=True)
    err_log = os.path.join(logdir, "telemetry-errors.log")
    lock_path = os.path.join(logdir, ".telemetry-errors.lock")
    hook = re.sub(r"[^A-Za-z0-9._-]", "_", os.environ.get("DEBRIEF_ERR_HOOK") or "telemetry")[:48]
    msg = re.sub(r"[\r\n\t]+", " ", os.environ.get("DEBRIEF_ERR_MSG") or "").strip()[:300]
    if not msg:
        raise SystemExit(0)
    max_bytes = max(1024, int(os.environ.get("DEBRIEF_ERR_MAX_BYTES") or 65536))
    max_lines = max(10, int(os.environ.get("DEBRIEF_ERR_MAX_LINES") or 200))
    ts = datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds")
    entry = f"{ts} [{hook}] {msg}\n"
    with open(lock_path, "a+", encoding="utf-8") as lfh:
        if fcntl is not None:
            fcntl.flock(lfh.fileno(), fcntl.LOCK_EX)
        try:
            lines = []
            if os.path.isfile(err_log):
                with open(err_log, "r", encoding="utf-8", errors="replace") as rf:
                    lines = rf.readlines()
            lines.append(entry)
            if len(lines) > max_lines:
                lines = lines[-max_lines:]
            while len(lines) > 1 and sum(len(x.encode("utf-8")) for x in lines) > max_bytes:
                lines.pop(0)
            with open(err_log, "w", encoding="utf-8") as wf:
                wf.writelines(lines)
        finally:
            if fcntl is not None:
                try:
                    fcntl.flock(lfh.fileno(), fcntl.LOCK_UN)
                except OSError:
                    pass
except Exception:
    pass
' >/dev/null 2>&1 || true
	fi
	return 0
}

debrief_event() { # type session_id [key=value ...]
	[ $# -ge 2 ] || return 0
	local ev_type="$1" raw_sid="$2"
	shift 2
	[ "${DEBRIEF_TELEMETRY_OFF:-0}" = "1" ] && return 0
	command -v python3 >/dev/null 2>&1 || return 0
	[ -n "${ev_type}" ] && [ -n "${raw_sid}" ] || return 0
	local harness="${DEBRIEF_HARNESS:-${KIT_HARNESS:-claude}}"
	local data_dir="${DEBRIEF_DATA_DIR:-${XDG_DATA_HOME:-${HOME:-}/.local/share}/${DEBRIEF_APP_NAME:-debrief}}"
	local hook_name
	hook_name="${DEBRIEF_HOOK_NAME:-$(basename -- "${BASH_SOURCE[1]:-${0:-telemetry-events.sh}}")}"
	local py_err=""
	py_err="$(DEBRIEF_EV_TYPE="${ev_type}" DEBRIEF_EV_SID="${raw_sid}" \
	DEBRIEF_EV_DETAIL="$(printf '%s\n' "$@")" \
	DEBRIEF_EV_HARNESS="${harness}" \
	DEBRIEF_EV_HOOK="${hook_name}" \
	DEBRIEF_EV_DIR="${data_dir}" \
	DEBRIEF_EV_MAX="${DEBRIEF_TELEMETRY_MAX_BYTES}" \
	DEBRIEF_ERR_MAX_BYTES="${DEBRIEF_TELEMETRY_ERR_MAX_BYTES}" \
	DEBRIEF_ERR_MAX_LINES="${DEBRIEF_TELEMETRY_ERR_MAX_LINES}" \
	python3 -B -c '
import datetime
import json
import os
import re

try:
    import fcntl
except ImportError:
    fcntl = None


def _log_err(logdir, hook, msg):
    try:
        if not logdir:
            return
        os.makedirs(logdir, exist_ok=True)
        err_log = os.path.join(logdir, "telemetry-errors.log")
        lock_path = os.path.join(logdir, ".telemetry-errors.lock")
        clean_hook = re.sub(r"[^A-Za-z0-9._-]", "_", str(hook or "telemetry"))[:48]
        clean_msg = re.sub(r"[\r\n\t]+", " ", str(msg or "")).strip()[:300]
        if not clean_msg:
            return
        max_b = max(1024, int(os.environ.get("DEBRIEF_ERR_MAX_BYTES") or 65536))
        max_l = max(10, int(os.environ.get("DEBRIEF_ERR_MAX_LINES") or 200))
        ts = datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds")
        entry = f"{ts} [{clean_hook}] {clean_msg}\n"
        with open(lock_path, "a+", encoding="utf-8") as lfh:
            if fcntl is not None:
                fcntl.flock(lfh.fileno(), fcntl.LOCK_EX)
            try:
                lines = []
                if os.path.isfile(err_log):
                    with open(err_log, "r", encoding="utf-8", errors="replace") as rf:
                        lines = rf.readlines()
                lines.append(entry)
                if len(lines) > max_l:
                    lines = lines[-max_l:]
                while len(lines) > 1 and sum(len(x.encode("utf-8")) for x in lines) > max_b:
                    lines.pop(0)
                with open(err_log, "w", encoding="utf-8") as wf:
                    wf.writelines(lines)
            finally:
                if fcntl is not None:
                    try:
                        fcntl.flock(lfh.fileno(), fcntl.LOCK_UN)
                    except OSError:
                        pass
    except Exception:
        pass


logdir = os.path.expanduser(os.environ.get("DEBRIEF_EV_DIR") or "")
hook = os.environ.get("DEBRIEF_EV_HOOK") or "telemetry-events.sh"
try:
    if not logdir:
        raise SystemExit(0)
    os.makedirs(logdir, exist_ok=True)
    detail = {}
    for line in (os.environ.get("DEBRIEF_EV_DETAIL") or "").splitlines():
        if "=" not in line:
            continue
        key, _, value = line.partition("=")
        key = key.strip()
        if not re.fullmatch(r"[a-z][a-z0-9_-]{0,31}", key):
            continue
        words = value.split()
        if key == "skills":
            items = [re.sub(r"[^A-Za-z0-9._-]", "", w)[:40] for w in words]
            items = [w for w in items if w]
            if items:
                detail[key] = items
        elif len(words) == 1 and re.fullmatch(r"[0-9]+", words[0]):
            detail[key] = int(words[0])
        elif len(words) == 1:
            clean = re.sub(r"[^A-Za-z0-9._-]", "", words[0])[:64]
            if clean:
                detail[key] = clean
    sid = re.sub(r"[^A-Za-z0-9._-]", "-", os.environ.get("DEBRIEF_EV_SID") or "")[:64]
    if not sid:
        raise SystemExit(0)
    event = {
        "ts": datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds"),
        "session": sid,
        "harness": re.sub(r"[^a-z]", "", (os.environ.get("DEBRIEF_EV_HARNESS") or "claude").lower())[:16] or "claude",
        "type": re.sub(r"[^a-z-]", "", os.environ.get("DEBRIEF_EV_TYPE") or "")[:32],
        "detail": detail,
    }
    if not event["type"]:
        raise SystemExit(0)
    payload_line = json.dumps(event, sort_keys=True) + "\n"
    max_bytes = int(os.environ.get("DEBRIEF_EV_MAX") or 5242880)
    log = os.path.join(logdir, "skills-usage.jsonl")
    lock_path = os.path.join(logdir, ".skills-usage.lock")
    with open(lock_path, "a+", encoding="utf-8") as lfh:
        if fcntl is not None:
            fcntl.flock(lfh.fileno(), fcntl.LOCK_EX)
        try:
            try:
                if os.path.isfile(log) and os.path.getsize(log) >= max_bytes:
                    os.replace(log, log + ".1")
            except OSError as exc:
                _log_err(logdir, hook, f"rotate: {exc}")
            with open(log, "a", encoding="utf-8") as fh:
                fh.write(payload_line)
                fh.flush()
        finally:
            if fcntl is not None:
                try:
                    fcntl.flock(lfh.fileno(), fcntl.LOCK_UN)
                except OSError:
                    pass
except SystemExit:
    pass
except Exception as exc:
    _log_err(logdir, hook, f"{type(exc).__name__}: {exc}")
' 2>&1 >/dev/null)" || true
	if [ -n "${py_err}" ]; then
		debrief_telemetry_error "${hook_name}" "${py_err}"
	fi
	return 0
}
