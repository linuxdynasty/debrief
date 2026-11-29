#!/usr/bin/env python3
"""Hook health for the /debrief pipeline: broken hooks vs. guards doing their job.

A hook event in a transcript means one of three different things:

* **failed** — the hook could not run or crashed (missing script, invalid
  output, output over the size cap). It protects nothing while it fails.
* **timed_out** — the hook ran past its timeout and was cancelled.
* **blocked** — the hook ran and deliberately stopped an action. That is the
  guard working, not an error.

Only the first two are friction on their own. A block becomes friction when the
same guard blocks ``RETRY_LOOP_MIN`` times in a row with no tool call getting
through in between (a retry loop). Everything here is keyed by hook name so the
report can say which hook to repair, speed up, or re-brief.
"""
import datetime
import re
from collections import Counter, defaultdict

from debrief_common import safe_int, truncate_text
from debrief_hook_causes import GUARD_ERROR_RE as _GUARD_ERROR_RE, aggregate_causes, causes_to_meta, record_cause

RETRY_LOOP_MIN = 3
BROKEN_MIN = 3
SLOW_MIN = 3
MAX_HOOK_ROWS = 15
ONGOING_WINDOW_S = 2 * 86400
UNNAMED_HOOK = "(unnamed hook)"
VERDICT_ORDER = ("broken", "friction", "slow", "flaky", "guarding")

_SCRIPT_RE = re.compile(r"([A-Za-z0-9_.-]+\.(?:sh|bash|zsh|py|mjs|cjs|js|ts|rb|pl))\b")
_HOOK_DIR_SCRIPT_RE = re.compile(
    r"(?:^|[\s:\"'(\[])[^\s:\"'(\[]*hooks[/\\]([A-Za-z0-9_.-]+\.(?:sh|bash|zsh|py|mjs|cjs|js|ts|rb|pl))\b"
)
_LEADING_SCRIPT_RE = re.compile(
    r"^\s*(?:[^:\n]*[/\\])?([A-Za-z0-9_.-]+\.(?:sh|bash|zsh|py|mjs|cjs|js|ts|rb|pl)):"
)
_MISSING_SCRIPT_RE = re.compile(
    r"(?:no such file or directory|command not found|not found)[^\n]*?([A-Za-z0-9_.-]+\.(?:sh|bash|zsh|py|mjs|cjs|js|ts|rb|pl))\b",
    re.IGNORECASE,
)
_MUSE_KEY_RE = re.compile(r":([a-z_]+):def-([0-9a-f]{8})[0-9a-f]*$")
_GENERIC_CMD_RE = re.compile(r"^command hook(\s+\d+)?$", re.IGNORECASE)
_HOOK_FAIL_TEXT_RE = re.compile(
    r"\b(?:pre-tool|post-tool|pretooluse|posttooluse|stop|session)\s+hook\b[^\n]*\b"
    r"(?:failed|error|timed out|timeout|crashed|exited|exit status|no such file|not found)\b"
    r"|\bhook\s+(?:timed out|timeout|failed to run|script[^\n]*not found|crashed)\b",
    re.IGNORECASE,
)
_DENIED_BY_HOOK_RE = re.compile(r"\b(?:blocked|denied|rejected)\s+by\s+(?:[a-z_-]+\s+)?hook\b", re.IGNORECASE)
REASON_LABELS = {
    "missing_script": "script missing",
    "not_executable": "script not executable",
    "output_too_large": "output over the size cap",
    "invalid_output": "invalid hook output",
    "crashed": "crashed",
}


def hook_label(raw, fallback=""):
    """Return a short, path-free name for a hook.

    Args:
        raw: A hook command line, a Muse ``hook_key``, or stderr naming a script.
        fallback: Hook event name (e.g. ``PreToolUse:Bash``) used when ``raw``
            does not identify a script.

    Returns:
        The script basename when one is present, a shortened Muse definition
        key, or ``"<fallback> hook"``.
    """
    text = str(raw or "").strip()
    muse = _MUSE_KEY_RE.search(text)
    if muse:
        return f"{muse.group(1)}:def-{muse.group(2)}"
    if text and not _GENERIC_CMD_RE.match(text):
        scripts = _SCRIPT_RE.findall(text)
        if scripts:
            return scripts[-1]
        if ": " not in text:
            first = text.split()[0].strip("\"'")
            base = first.rstrip("/").rsplit("/", 1)[-1]
            if base and "$" not in base:
                return base[:60]
    fb = str(fallback or "").strip()
    return f"{fb} hook" if fb else UNNAMED_HOOK


def _exit_code(val):
    if isinstance(val, bool):
        return None
    if isinstance(val, int):
        return val
    if isinstance(val, str) and val.strip().lstrip("-").isdigit():
        return int(val.strip())
    return None


def _failure_reason(exit_code, text):
    """Classify a hook failure from its exit code and lower-cased error text."""
    if exit_code == 126 or "permission denied" in text:
        return ("failed", "not_executable")
    if exit_code == 127 or "no such file" in text or "command not found" in text:
        return ("failed", "missing_script")
    if "timed out" in text or "timeout" in text:
        return ("timed_out", "timeout")
    if "output_too_large" in text or "too large" in text:
        return ("failed", "output_too_large")
    if "hookspecificoutput" in text or "validation failed" in text or "must be" in text:
        return ("failed", "invalid_output")
    return ("failed", "crashed")


def classify_muse_hook(ev):
    """Classify one Muse ``hook_run_terminal`` event.

    Muse records the outcome in ``status``; the exit code alone is not enough
    (an oversized-output failure has no exit code, an invalid-output failure
    exits 0).

    Returns:
        ``(kind, reason)`` where kind is ``ok``, ``blocked``, ``failed`` or
        ``timed_out``.
    """
    status = str(ev.get("status") or "").lower()
    ec = _exit_code(ev.get("exit_code"))
    err = str(ev.get("error") or "").lower()
    effects = ev.get("effects") if isinstance(ev.get("effects"), list) else []
    if status == "blocked" or "blocked" in effects:
        return ("blocked", "")
    failed = status in ("failed", "error", "timed_out", "timeout") or bool(err) or ec not in (None, 0, 2)
    if not failed:
        return ("blocked", "") if (not status and ec == 2) else ("ok", "")
    if status in ("timed_out", "timeout"):
        return ("timed_out", "timeout")
    return _failure_reason(ec, f"{err} {str(ev.get('stderr') or '').lower()}")


def _extract_script_from_detail(detail):
    """Extract the hook script basename from stderr/error text without grabbing target filenames."""
    text = str(detail or "")
    if not text:
        return ""
    m = _HOOK_DIR_SCRIPT_RE.search(text)
    if m:
        return m.group(1)
    m = _LEADING_SCRIPT_RE.search(text)
    if m:
        return m.group(1)
    m = _MISSING_SCRIPT_RE.search(text)
    if m:
        return m.group(1)
    return ""


def is_guard_block_text(text):
    """True when a tool error is a hook deliberately rejecting the call."""
    head = str(text or "").lstrip()[:320]
    low = head.lower()
    return (
        bool(_GUARD_ERROR_RE.match(head))
        or bool(_DENIED_BY_HOOK_RE.search(head))
        or "blocked (auto-hook)" in low
        or "hook blocked" in low
    )


def is_hook_failure_text(text):
    """True when a tool error describes a hook crashing, missing its script, or timing out."""
    return bool(_HOOK_FAIL_TEXT_RE.search(str(text or "").lstrip()[:320]))


class HookTracker:
    """Accumulates hook outcomes for one session, in transcript order."""

    def __init__(self, tracks_skill_loads=False):
        # Skills confirmed loaded so far this session. A load attempt that errored is not a load.
        self.loaded_skills = set()
        self._pending_skills = {}
        # True for extractors that report confirmed loads; without it a demand's load state is unknown.
        self.tracks_skill_loads = tracks_skill_loads
        self.tool_calls = 0
        self.compactions = 0
        self.since_compact = 0
        self.causes = defaultdict(lambda: defaultdict(Counter))
        self.events = defaultdict(Counter)
        self.failed = Counter()
        self.timed_out = Counter()
        self.blocked = Counter()
        self.retry_loops = Counter()
        self.reasons = defaultdict(Counter)
        self.aliases = {}
        self.times = defaultdict(dict)
        self.samples = []
        self._seen_samples = set()
        self._streak_hook = None
        self._streak = 0
        self._streak_turn = None
        self._blocked_call_ids = set()

    def _stamp(self, hook, kind, ep):
        """Remember when a hook outcome happened: [first, last] event epoch per kind."""
        if ep is None:
            return
        cur = self.times[hook].get(kind)
        self.times[hook][kind] = [ep, ep] if not cur else [min(cur[0], ep), max(cur[1], ep)]

    def record_failed(self, hook, reason, detail="", ep=None):
        self._stamp(hook, "failed", ep)
        self.failed[hook] += 1
        self.reasons[hook][reason] += 1
        if (hook, reason) not in self._seen_samples and len(self.samples) < 3:
            self._seen_samples.add((hook, reason))
            self.samples.append(f"hook failed ({hook}, {reason}): {truncate_text(detail, 140)}")

    def record_timeout(self, hook, ep=None):
        self._stamp(hook, "timed_out", ep)
        self.timed_out[hook] += 1

    def record_blocked(self, hook, ep=None, turn=None, text="", trigger=""):
        self._stamp(hook, "blocked", ep)
        self.blocked[hook] += 1
        record_cause(self, hook, text, trigger)
        if hook == self._streak_hook:
            # Parallel tool calls in one assistant turn count as a single blocked turn, not a retry loop.
            if turn is not None and turn == self._streak_turn:
                return
            self._streak += 1
            self._streak_turn = turn
        else:
            self._streak_hook, self._streak, self._streak_turn = hook, 1, turn
        if self._streak == RETRY_LOOP_MIN:
            self._stamp(hook, "retry_loops", ep)
            self.retry_loops[hook] += 1

    def tool_ran(self):
        """A tool call got past the guards: any block streak is over."""
        self._streak_hook, self._streak, self._streak_turn = None, 0, None
        self.tool_calls += 1
        self.since_compact += 1

    def skill_loaded(self, skill):
        """A skill load completed successfully."""
        if skill:
            self.loaded_skills.add(skill)

    def skill_attempt(self, key, skill):
        """A skill load was requested by the tool call ``key``; ``call_result`` confirms it."""
        if key and skill:
            self._pending_skills.setdefault(key, []).append(skill)

    def call_result(self, key, ok):
        """The tool call ``key`` returned; its pending skill loads count only if it succeeded."""
        for skill in (self._pending_skills.pop(key, ()) if key else ()):
            if ok:
                self.loaded_skills.add(skill)

    def note_compaction(self):
        """The harness compacted context; blocks soon after are attributed to it."""
        self.compactions += 1
        self.since_compact = 0

    def muse_event(self, ev, ep=None, turn=None, trigger=""):
        """Record one Muse ``hook_run_terminal`` event at epoch ``ep``; returns its kind."""
        kind, reason = classify_muse_hook(ev)
        if kind == "ok":
            return kind
        hook = hook_label(ev.get("hook_key") or "", fallback=str(ev.get("event") or ""))
        detail = str(ev.get("stderr") or ev.get("error") or ev.get("stdout") or "")
        alias = _extract_script_from_detail(detail)
        if alias and alias != hook:
            self.aliases[hook] = alias
        if kind != "blocked" and ev.get("event"):
            self.events[hook][str(ev["event"])[:40]] += 1
        if kind == "blocked":
            self.record_blocked(hook, ep, turn=turn, text=detail, trigger=trigger)
        elif kind == "timed_out":
            self.record_timeout(hook, ep)
        else:
            self.record_failed(hook, reason, detail, ep)
        return kind

    def tool_error(self, text, tool="", ep=None, turn=None, trigger=""):
        """Classify a tool-result error across harnesses; returns True if it was a hook outcome."""
        s = str(text or "")
        if is_guard_block_text(s):
            m = _GUARD_ERROR_RE.match(s)
            raw = m.group(2) if (m and m.group(2)) else _extract_script_from_detail(s)
            fb = m.group(1) if m else (f"PreToolUse:{tool}" if tool else "")
            self.record_blocked(hook_label(raw, fallback=fb), ep, turn=turn, text=s, trigger=trigger or tool)
            return True
        if is_hook_failure_text(s):
            raw = _extract_script_from_detail(s)
            fb = f"PreToolUse:{tool}" if tool else ""
            hook = hook_label(raw, fallback=fb)
            kind, reason = _failure_reason(None, s.lower())
            if kind == "timed_out":
                self.record_timeout(hook, ep)
            else:
                self.record_failed(hook, reason, s, ep)
            return True
        return False

    def claude_tool_error(self, text, ep=None, turn=None, call_id="", trigger=""):
        """Record a Claude tool error if it is a guard block; returns True if so."""
        if not is_guard_block_text(text):
            return False
        cid = str(call_id or "")
        if cid:
            if cid in self._blocked_call_ids:
                return True
            self._blocked_call_ids.add(cid)
        m = _GUARD_ERROR_RE.match(str(text or ""))
        raw = m.group(2) if (m and m.group(2)) else _extract_script_from_detail(text)
        self.record_blocked(hook_label(raw, fallback=m.group(1) if m else ""), ep, turn=turn, text=text, trigger=trigger)
        return True

    def claude_attachment(self, att, ep=None, turn=None, trigger=""):
        """Record a Claude ``hook_*`` attachment (non-blocking error, timeout, block)."""
        atype = att.get("type")
        hook = hook_label(att.get("command") or "", fallback=str(att.get("hookName") or att.get("hookEvent") or ""))
        if atype in ("hook_non_blocking_error", "hook_cancelled") and att.get("hookEvent"):
            self.events[hook][str(att["hookEvent"])[:40]] += 1
        if atype == "hook_non_blocking_error":
            detail = str(att.get("stderr") or "")
            kind, reason = _failure_reason(_exit_code(att.get("exitCode")), detail.lower())
            if kind == "timed_out":
                self.record_timeout(hook, ep)
            else:
                self.record_failed(hook, reason, detail, ep)
        elif atype == "hook_cancelled" and str(att.get("timedOut")).lower() == "true":
            self.record_timeout(hook, ep)
        elif atype == "hook_blocking_error":
            cid = str(att.get("toolUseID") or "")
            if cid:
                if cid in self._blocked_call_ids:
                    return
                self._blocked_call_ids.add(cid)
            msg = att.get("blockingError")
            msg = msg.get("blockingError") if isinstance(msg, dict) else msg
            self.record_blocked(hook, ep, turn=turn, text=str(msg or ""), trigger=trigger or str(att.get("hookEvent") or ""))

    def totals(self):
        return {k: sum(getattr(self, k).values()) for k in ("failed", "timed_out", "blocked", "retry_loops")}

    def error_categories(self):
        """Tool-error chart categories for hook problems (guard blocks are not errors)."""
        t = self.totals()
        return {k: v for k, v in (("Hook Failed", t["failed"]), ("Hook Timeout", t["timed_out"])) if v}

    def to_meta(self):
        return {
            "failed": dict(self.failed),
            "timed_out": dict(self.timed_out),
            "blocked": dict(self.blocked),
            "retry_loops": dict(self.retry_loops),
            "reasons": {h: dict(c) for h, c in self.reasons.items()},
            "aliases": dict(self.aliases),
            "times": {h: dict(k) for h, k in self.times.items()},
            "causes": causes_to_meta(self.causes),
            "events": {h: dict(c) for h, c in self.events.items()},
            "compactions": self.compactions,
        }


def session_hook_problems(meta):
    """Hook failures + timeouts + retry loops in one session (guard blocks excluded)."""
    hh = meta.get("hook_health") if isinstance(meta.get("hook_health"), dict) else {}
    return sum(safe_int(v, 0) for k in ("failed", "timed_out", "retry_loops") for v in (hh.get(k) or {}).values())


def tool_error_chart(err_cats, limit=8):
    """Top tool-error categories with deliberate guard blocks left out."""
    return dict(Counter({k: v for k, v in err_cats.items() if k != "Hook Blocked"}).most_common(limit))


def _day(epoch):
    try:
        return datetime.datetime.fromtimestamp(float(epoch), tz=datetime.timezone.utc).strftime("%Y-%m-%d")
    except (TypeError, ValueError, OverflowError, OSError):
        return None


def _verdict(row):
    if row["failed"] >= BROKEN_MIN:
        return "broken"
    if row["retry_loops"] >= 1:
        return "friction"
    if row["timed_out"] >= SLOW_MIN:
        return "slow"
    if row["failed"] or row["timed_out"]:
        return "flaky"
    return "guarding"


def aggregate_hook_health(metas):
    """Roll per-session hook outcomes up into per-hook verdicts.

    Args:
        metas: Session meta dicts. Sessions extracted without hook detail fall
            back to their ``Hook Blocked`` error category as unnamed blocks.

    Returns:
        ``{"totals": {...}, "hooks": [row, ...], "hooks_total": int}`` with rows
        ordered worst first (broken, friction, slow, flaky, guarding).
    """
    from debrief_hook_report import build_hook_coaching_cards, build_hook_summary, hook_explanations  # late import: report imports us

    metas = list(metas)
    aliases = {}
    for m in metas:
        hh = m.get("hook_health") if isinstance(m.get("hook_health"), dict) else {}
        aliases.update(hh.get("aliases") or {})
    rows = {}
    reasons = defaultdict(Counter)
    # Event epochs per hook and outcome kind. Sessions extracted without event times fall back to
    # their own start and end.
    seen = defaultdict(lambda: defaultdict(list))
    sess = Counter()
    for m in metas:
        hh = m.get("hook_health") if isinstance(m.get("hook_health"), dict) else {}
        per = defaultdict(Counter)
        bounds = [e for e in (m.get("first_epoch"), m.get("last_epoch") or m.get("first_epoch")) if e]
        times = hh.get("times") if isinstance(hh.get("times"), dict) else {}
        for kind in ("failed", "timed_out", "blocked", "retry_loops"):
            for hook, n in (hh.get(kind) or {}).items():
                if not safe_int(n, 0):
                    continue
                name = aliases.get(hook, hook)
                per[name][kind] += safe_int(n, 0)
                stamped = (times.get(hook) or {}).get(kind)
                seen[name][kind].extend([e for e in stamped if e] if isinstance(stamped, list) and stamped else bounds)
        legacy = safe_int((m.get("error_categories") or {}).get("Hook Blocked"), 0)
        if legacy:
            per[UNNAMED_HOOK]["blocked"] += legacy
            seen[UNNAMED_HOOK]["blocked"].extend(bounds)
        for hook, rc in (hh.get("reasons") or {}).items():
            for reason, n in (rc or {}).items():
                reasons[aliases.get(hook, hook)][reason] += safe_int(n, 0)
        flags = Counter()
        for hook, c in per.items():
            row = rows.setdefault(hook, {"hook": hook, "failed": 0, "timed_out": 0, "blocked": 0, "retry_loops": 0, "sessions": 0})
            for kind, n in c.items():
                row[kind] += n
            row["sessions"] += 1
            flags["failed"] |= int(bool(c["failed"] or c["timed_out"]))
            flags["blocked"] |= int(bool(c["blocked"]))
            flags["looped"] |= int(bool(c["retry_loops"]))
        sess.update(flags)
    why, compaction_hooks, compactions = aggregate_causes(metas, aliases)
    ends = [e for m in metas for e in (m.get("last_epoch") or m.get("first_epoch"),) if e]
    window_end = max(ends) if ends else 0.0
    out = []
    for hook, row in rows.items():
        row["verdict"] = _verdict(row)
        row["top_reason"] = reasons[hook].most_common(1)[0][0] if reasons[hook] else None
        # Date the problem, not the hook: a repaired hook that still blocks must not look still broken.
        t = seen[hook]
        problem = t["failed"] + t["timed_out"] + t["retry_loops"]
        days = problem or t["blocked"]
        row["first_seen"] = _day(min(days)) if days else None
        row["last_seen"] = _day(max(days)) if days else None
        # ongoing: any problem (failure, timeout, retry loop) near the end of the window.
        # failing: failures specifically, so a repaired hook that later loops is not called still failing.
        # Both are None when there is nothing of that kind to date.
        row["ongoing"] = (window_end - max(problem)) <= ONGOING_WINDOW_S if problem else None
        row["last_failed"] = _day(max(t["failed"])) if t["failed"] else None
        row["failing"] = (window_end - max(t["failed"])) <= ONGOING_WINDOW_S if t["failed"] else None
        # Why the guard fired (None when it never blocked or the sessions carry no block context).
        row["why"] = why.get(hook)
        out.append(row)
    out.sort(key=lambda r: (VERDICT_ORDER.index(r["verdict"]), -(r["failed"] + r["timed_out"] + r["retry_loops"]), -r["blocked"], r["hook"]))
    compaction = {
        "compactions": compactions,
        "failing_hooks": sorted(r["hook"] for r in out if r["failed"] and r["hook"] in compaction_hooks),
    }
    return {
        "totals": {
            "failed": sum(r["failed"] for r in out),
            "timed_out": sum(r["timed_out"] for r in out),
            "blocked": sum(r["blocked"] for r in out),
            "retry_loops": sum(r["retry_loops"] for r in out),
            "sessions_failed": sess["failed"],
            "sessions_blocked": sess["blocked"],
            "sessions_looped": sess["looped"],
        },
        "hooks": out[:MAX_HOOK_ROWS],
        "compaction": compaction,
        # Built from the untruncated rows, like coaching_cards, so a busy guard past MAX_HOOK_ROWS is kept.
        "explanations": hook_explanations({"compaction": compaction}, rows=out),
        "hooks_total": len(out),
        "summary": build_hook_summary(out),
        "coaching_cards": build_hook_coaching_cards(out),
    }
