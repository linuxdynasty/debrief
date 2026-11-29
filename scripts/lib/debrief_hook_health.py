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
import html
import re
from collections import Counter, defaultdict

from debrief_common import safe_int, truncate_text

RETRY_LOOP_MIN = 3
BROKEN_MIN = 3
SLOW_MIN = 3
MAX_HOOK_ROWS = 15
ONGOING_WINDOW_S = 2 * 86400
UNNAMED_HOOK = "(unnamed hook)"
VERDICT_ORDER = ("broken", "friction", "slow", "flaky", "guarding")

_SCRIPT_RE = re.compile(r"([A-Za-z0-9_.-]+\.(?:sh|bash|zsh|py|mjs|cjs|js|ts|rb|pl))\b")
_MUSE_KEY_RE = re.compile(r":([a-z_]+):def-([0-9a-f]{8})[0-9a-f]*$")
_GENERIC_CMD_RE = re.compile(r"^command hook(\s+\d+)?$", re.IGNORECASE)
_GUARD_ERROR_RE = re.compile(r"^\s*([A-Za-z]+(?::[\w.-]+)?) hook (?:blocking )?error:\s*(?:\[([^\]]*)\])?")
_REASON_LABELS = {
    "missing_script": "script missing",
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
    if exit_code in (126, 127) or "no such file" in text or "command not found" in text:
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
    return _failure_reason(ec, f"{err} {str(ev.get('stderr') or '').lower()}")


def is_guard_block_text(text):
    """True when a tool error is a hook deliberately rejecting the call."""
    s = str(text or "")
    return bool(_GUARD_ERROR_RE.match(s)) or "blocked by hook" in s.lower()


class HookTracker:
    """Accumulates hook outcomes for one session, in transcript order."""

    def __init__(self):
        self.failed = Counter()
        self.timed_out = Counter()
        self.blocked = Counter()
        self.retry_loops = Counter()
        self.reasons = defaultdict(Counter)
        self.aliases = {}
        self.samples = []
        self._seen_samples = set()
        self._streak_hook = None
        self._streak = 0

    def record_failed(self, hook, reason, detail=""):
        self.failed[hook] += 1
        self.reasons[hook][reason] += 1
        if (hook, reason) not in self._seen_samples and len(self.samples) < 3:
            self._seen_samples.add((hook, reason))
            self.samples.append(f"hook failed ({hook}, {reason}): {truncate_text(detail, 140)}")

    def record_timeout(self, hook):
        self.timed_out[hook] += 1

    def record_blocked(self, hook):
        self.blocked[hook] += 1
        if hook == self._streak_hook:
            self._streak += 1
        else:
            self._streak_hook, self._streak = hook, 1
        if self._streak == RETRY_LOOP_MIN:
            self.retry_loops[hook] += 1

    def tool_ran(self):
        """A tool call got past the guards: any block streak is over."""
        self._streak_hook, self._streak = None, 0

    def muse_event(self, ev):
        """Record one Muse ``hook_run_terminal`` event; returns its kind."""
        kind, reason = classify_muse_hook(ev)
        if kind == "ok":
            return kind
        hook = hook_label(ev.get("hook_key") or "", fallback=str(ev.get("event") or ""))
        detail = str(ev.get("stderr") or ev.get("error") or ev.get("stdout") or "")
        if kind == "blocked":
            self.record_blocked(hook)
        elif kind == "timed_out":
            self.record_timeout(hook)
        else:
            if reason == "missing_script":
                names = _SCRIPT_RE.findall(detail)
                if names and names[-1] != hook:
                    self.aliases[hook] = names[-1]
            self.record_failed(hook, reason, detail)
        return kind

    def claude_tool_error(self, text):
        """Record a Claude tool error if it is a guard block; returns True if so."""
        if not is_guard_block_text(text):
            return False
        m = _GUARD_ERROR_RE.match(str(text or ""))
        self.record_blocked(hook_label(m.group(2) if m else "", fallback=m.group(1) if m else ""))
        return True

    def claude_attachment(self, att):
        """Record a Claude ``hook_*`` attachment (non-blocking error, timeout, block)."""
        atype = att.get("type")
        hook = hook_label(att.get("command") or "", fallback=str(att.get("hookName") or att.get("hookEvent") or ""))
        if atype == "hook_non_blocking_error":
            detail = str(att.get("stderr") or "")
            kind, reason = _failure_reason(_exit_code(att.get("exitCode")), detail.lower())
            if kind == "timed_out":
                self.record_timeout(hook)
            else:
                self.record_failed(hook, reason, detail)
        elif atype == "hook_cancelled" and str(att.get("timedOut")).lower() == "true":
            self.record_timeout(hook)
        elif atype == "hook_blocking_error":
            self.record_blocked(hook)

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
    metas = list(metas)
    aliases = {}
    for m in metas:
        hh = m.get("hook_health") if isinstance(m.get("hook_health"), dict) else {}
        aliases.update(hh.get("aliases") or {})
    rows = {}
    reasons = defaultdict(Counter)
    seen = defaultdict(list)
    seen_problem = defaultdict(list)
    sess = Counter()
    for m in metas:
        hh = m.get("hook_health") if isinstance(m.get("hook_health"), dict) else {}
        per = defaultdict(Counter)
        for kind in ("failed", "timed_out", "blocked", "retry_loops"):
            for hook, n in (hh.get(kind) or {}).items():
                per[aliases.get(hook, hook)][kind] += safe_int(n, 0)
        legacy = safe_int((m.get("error_categories") or {}).get("Hook Blocked"), 0)
        if legacy:
            per[UNNAMED_HOOK]["blocked"] += legacy
        for hook, rc in (hh.get("reasons") or {}).items():
            for reason, n in (rc or {}).items():
                reasons[aliases.get(hook, hook)][reason] += safe_int(n, 0)
        first, last = m.get("first_epoch"), m.get("last_epoch") or m.get("first_epoch")
        flags = Counter()
        for hook, c in per.items():
            row = rows.setdefault(hook, {"hook": hook, "failed": 0, "timed_out": 0, "blocked": 0, "retry_loops": 0, "sessions": 0})
            for kind, n in c.items():
                row[kind] += n
            row["sessions"] += 1
            seen[hook].extend(e for e in (first, last) if e)
            if c["failed"] or c["timed_out"] or c["retry_loops"]:
                seen_problem[hook].extend(e for e in (first, last) if e)
            flags["failed"] |= int(bool(c["failed"] or c["timed_out"]))
            flags["blocked"] |= int(bool(c["blocked"]))
            flags["looped"] |= int(bool(c["retry_loops"]))
        sess.update(flags)
    ends = [e for m in metas for e in (m.get("last_epoch") or m.get("first_epoch"),) if e]
    window_end = max(ends) if ends else 0.0
    out = []
    for hook, row in rows.items():
        row["verdict"] = _verdict(row)
        row["top_reason"] = reasons[hook].most_common(1)[0][0] if reasons[hook] else None
        # Date the problem, not the hook: a repaired hook that still blocks must not look still broken.
        days = seen_problem[hook] or seen[hook]
        row["first_seen"] = _day(min(days)) if days else None
        row["last_seen"] = _day(max(days)) if days else None
        # Ongoing: the problem was still happening near the end of the window. None for hooks with no problem.
        row["ongoing"] = (window_end - max(seen_problem[hook])) <= ONGOING_WINDOW_S if seen_problem[hook] else None
        out.append(row)
    out.sort(key=lambda r: (VERDICT_ORDER.index(r["verdict"]), -(r["failed"] + r["timed_out"] + r["retry_loops"]), -r["blocked"], r["hook"]))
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
        "hooks_total": len(out),
        "summary": _summary(out),
    }


def _names(rows, limit=3):
    return ", ".join(r["hook"] for r in rows[:limit]) + (f" (+{len(rows) - limit} more)" if len(rows) > limit else "")


def _s(n):
    return "" if n == 1 else "s"


def _ongoing_note(rows, still_fmt, stopped_fmt):
    """Say whether a set of problem hooks is still happening or when it stopped."""
    still = [r for r in rows if r.get("ongoing")]
    if still:
        return still_fmt.format(n=len(still), verb="is" if len(still) == 1 else "are", names=_names(still))
    last = max((r.get("last_seen") or "" for r in rows), default="")
    return stopped_fmt.format(date=last) if last else ""


def _summary(rows):
    """Plain-language read of hook health, worst first; empty when no hook activity."""
    out = []
    broken = [r for r in rows if r["verdict"] == "broken"]
    if broken:
        note = _ongoing_note(
            broken, " {n} {verb} still failing at the end of the window: {names}.",
            " None are still failing; the last failure was on {date}.")
        out.append(
            f"{len(broken)} hook{_s(len(broken))} failed to run {BROKEN_MIN}+ times "
            f"({sum(r['failed'] for r in broken):,} failures): {_names(broken)}.{note}"
        )
    looping = sorted((r for r in rows if r["retry_loops"]), key=lambda r: -r["retry_loops"])
    if looping:
        loops = sum(r["retry_loops"] for r in looping)
        out.append(
            f"{len(looping)} hook{_s(len(looping))} caused {loops:,} retry loop{_s(loops)} "
            f"(the same guard blocking {RETRY_LOOP_MIN}+ times in a row): {_names(looping)}."
        )
    slow = sorted((r for r in rows if r["timed_out"] >= SLOW_MIN), key=lambda r: -r["timed_out"])
    if slow:
        out.append(
            f"{len(slow)} hook{_s(len(slow))} timed out {SLOW_MIN}+ times "
            f"({sum(r['timed_out'] for r in slow):,} timeouts): {_names(slow)}."
        )
    guarding = [r for r in rows if r["verdict"] == "guarding"]
    if guarding:
        out.append(
            f"{len(guarding)} hook{_s(len(guarding))} only blocked actions and agents complied "
            f"({sum(r['blocked'] for r in guarding):,} blocks): working as intended."
        )
    return out


def _span(rows):
    first = min((r.get("first_seen") or "9999" for r in rows), default="9999")
    note = _ongoing_note(
        rows, " Still failing at the end of the window: {names}.", " None have failed since {date}.")
    return (f" First seen {first}." if first != "9999" else "") + note


def hook_coaching_cards(agg):
    """Coaching cards for hooks that are actually causing friction.

    Guard blocks alone never produce a card: a hook that stops a bad action is
    doing its job. Cards fire for broken hooks, retry loops, and slow hooks, and
    each names the hooks involved.
    """
    hooks = ((agg.get("hook_health") or {}).get("hooks")) or []
    cards = []
    broken = [r for r in hooks if r.get("verdict") == "broken"]
    if broken:
        names = ", ".join(
            f"{r['hook']} ({r['failed']:,}, {_REASON_LABELS.get(r.get('top_reason'), 'failed')})" for r in broken[:3]
        )
        cards.append({
            "title": "Repair hooks that are failing to run",
            "evidence": f"{sum(r['failed'] for r in broken):,} hook runs failed instead of running: {names}.{_span(broken)}",
            "action": "Restore the missing or crashing scripts, or remove their entries from the hook config. A hook that fails to run is not protecting anything, and every failure adds noise to the agent's context.",
        })
    looping = sorted((r for r in hooks if r.get("retry_loops")), key=lambda r: -r["retry_loops"])
    if looping:
        names = ", ".join(f"{r['hook']} ({r['retry_loops']:,} of {r['blocked']:,} blocks)" for r in looping[:3])
        cards.append({
            "title": "Break retry loops into guard hooks",
            "evidence": f"Retry loops (the same guard blocking {RETRY_LOOP_MIN}+ times in a row): {sum(r['retry_loops'] for r in looping):,} in total — {names}.",
            "action": "Make the block message state the exact next step, pre-load what the guard demands (for a skill guard, the skill) in role and subagent briefs, or narrow the hook's matcher if it fires on work it should allow.",
        })
    slow = sorted((r for r in hooks if r.get("timed_out", 0) >= SLOW_MIN), key=lambda r: -r["timed_out"])
    if slow:
        names = ", ".join(f"{r['hook']} ({r['timed_out']:,})" for r in slow[:3])
        cards.append({
            "title": "Speed up hooks that time out",
            "evidence": f"{sum(r['timed_out'] for r in slow):,} hook runs were cancelled at their timeout: {names}.",
            "action": "Move slow work out of the hook or raise its timeout. A timed-out hook delays every matching tool call and then does nothing.",
        })
    return cards


_VERDICT_STYLE = {
    "broken": ("BROKEN", "var(--adverse-ink)"),
    "friction": ("FRICTION", "var(--adverse-ink)"),
    "slow": ("SLOW", "var(--direction)"),
    "flaky": ("FLAKY", "var(--direction)"),
    "guarding": ("GUARDING", "var(--evidence-ink)"),
}


def render_hook_health_card(agg):
    """Render the per-hook Hook Health table, or "" when no hook activity was mined."""
    hh = agg.get("hook_health") if isinstance(agg.get("hook_health"), dict) else {}
    hooks = hh.get("hooks") or []
    if not hooks:
        return ""
    e = lambda v: html.escape(str(v), quote=True)  # noqa: E731
    rows = []
    for r in hooks:
        lbl, fg = _VERDICT_STYLE.get(r.get("verdict"), (str(r.get("verdict") or "").upper(), "var(--ink)"))
        reason = _REASON_LABELS.get(r.get("top_reason"), "")
        failed = f"{safe_int(r.get('failed'), 0):,}" + (f" ({e(reason)})" if reason and r.get("failed") else "")
        rows.append(
            f"<tr><td><strong>{e(r.get('hook'))}</strong></td>"
            f'<td><span class="verdict" style="color:{fg}">{e(lbl)}</span></td>'
            f"<td>{failed}</td><td>{safe_int(r.get('timed_out'), 0):,}</td>"
            f"<td>{safe_int(r.get('blocked'), 0):,}</td><td>{safe_int(r.get('retry_loops'), 0):,}</td>"
            f"<td>{safe_int(r.get('sessions'), 0):,}</td>"
            f"<td>{e(r.get('last_seen') or '—')}{' (ongoing)' if r.get('ongoing') else ''}</td></tr>"
        )
    summ = "".join(f"<li>{e(line)}</li>" for line in (hh.get("summary") or []))
    summ_html = f'<ul style="margin:0 0 var(--s3)">{summ}</ul>' if summ else ""
    more = safe_int(hh.get("hooks_total"), 0) - len(hooks)
    foot = f'<p class="chart-foot">Showing {len(hooks)} of {len(hooks) + more} hooks, worst first.</p>' if more > 0 else ""
    return (
        '<div class="chart-card" id="section-hook-health">'
        '<div class="chart-title">Hook Health</div>'
        '<div style="color:var(--muted);margin:0 0 var(--s3)">'
        "A block is a guard doing its job and is not counted as an error. "
        f"<strong>Broken</strong>: failed to run {BROKEN_MIN}+ times. "
        f"<strong>Friction</strong>: the same guard blocked {RETRY_LOOP_MIN}+ times in a row (a retry loop). "
        f"<strong>Slow</strong>: timed out {SLOW_MIN}+ times. <strong>Guarding</strong>: blocks only, no loops."
        "</div>"
        f"{summ_html}"
        '<table class="skill-table" style="width:100%">'
        "<thead><tr><th>Hook</th><th>Verdict</th><th>Failed to Run</th><th>Timed Out</th>"
        "<th>Guard Blocks</th><th>Retry Loops</th><th>Sessions</th><th>Last Seen</th></tr></thead>"
        f'<tbody>{"".join(rows)}</tbody></table>{foot}</div>'
    )
