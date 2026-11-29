#!/usr/bin/env python3
"""Report text for hook health: summary sentences, coaching cards, and the HTML table.

Split from ``debrief_hook_health.py`` (classification and aggregation) to keep
both modules under the 500-line limit.
"""
import html

from debrief_common import safe_int
from debrief_hook_health import BROKEN_MIN, REASON_LABELS, RETRY_LOOP_MIN, SLOW_MIN


def _names(rows, limit=3):
    return ", ".join(r["hook"] for r in rows[:limit]) + (f" (+{len(rows) - limit} more)" if len(rows) > limit else "")


def _s(n):
    return "" if n == 1 else "s"


def _failing_note(rows, still_fmt, stopped_fmt):
    """Say which broken hooks are still failing, or when the failures stopped.

    Uses failure recency only (``failing`` / ``last_failed``), never later retry
    loops or timeouts on the same hook.
    """
    still = [r for r in rows if r.get("failing")]
    if still:
        return still_fmt.format(n=len(still), verb="is" if len(still) == 1 else "are", names=_names(still))
    last = max((r.get("last_failed") or "" for r in rows), default="")
    return stopped_fmt.format(date=last) if last else ""


def build_hook_summary(rows):
    """Plain-language read of hook health, worst first; empty when no hook activity."""
    out = []
    broken = [r for r in rows if r["verdict"] == "broken"]
    if broken:
        note = _failing_note(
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
    note = _failing_note(
        rows, " Still failing at the end of the window: {names}.", " None have failed since {date}.")
    return (f" First seen {first}." if first != "9999" else "") + note


def build_hook_coaching_cards(hooks):
    """Build coaching cards from the full (untruncated) list of per-hook rows."""
    cards = []
    broken = [r for r in hooks if r.get("verdict") == "broken"]
    if broken:
        names = ", ".join(
            f"{r['hook']} ({r['failed']:,}, {REASON_LABELS.get(r.get('top_reason'), 'failed')})" for r in broken[:3]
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


def hook_coaching_cards(agg):
    """Coaching cards for hooks that are actually causing friction.

    Guard blocks alone never produce a card: a hook that stops a bad action is
    doing its job. Cards fire for broken hooks, retry loops, and slow hooks, and
    each names the hooks involved. Prefers pre-computed untruncated cards from
    ``aggregate_hook_health`` so hooks past ``MAX_HOOK_ROWS`` are never dropped.
    """
    hh = agg.get("hook_health") if isinstance(agg.get("hook_health"), dict) else {}
    if isinstance(hh.get("coaching_cards"), list):
        return list(hh["coaching_cards"])
    return build_hook_coaching_cards(hh.get("hooks") or [])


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
        notes = [n for n in (
            REASON_LABELS.get(r.get("top_reason"), ""),
            f"last {r['last_failed']}" if r.get("last_failed") else "",
            "still failing" if r.get("failing") else "",
        ) if n]
        failed = f"{safe_int(r.get('failed'), 0):,}" + (f" ({e(', '.join(notes))})" if notes and r.get("failed") else "")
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
