#!/usr/bin/env python3
"""Report text for hook health: summary sentences, coaching cards, and the HTML table.

Split from ``debrief_hook_health.py`` (classification and aggregation) to keep
both modules under the 500-line limit.
"""
from debrief_common import safe_int
from debrief_format import html_escape as _e
from debrief_hook_causes import POST_COMPACT_CALLS
from debrief_hook_health import (
    BROKEN_MIN,
    BROKEN_RATE_MIN_PCT,
    REASON_LABELS,
    RESOLVED_OK_MIN,
    RETRY_LOOP_MIN,
    SLOW_MIN,
)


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


def _is_resolved(row):
    return bool(row.get("resolved_historical") or row.get("verdict") == "resolved_historical")


def build_hook_summary(rows):
    """Plain-language read of hook health, worst first; empty when no hook activity."""
    out = []
    broken = [r for r in rows if r["verdict"] == "broken" and not _is_resolved(r)]
    if broken:
        note = _failing_note(
            broken, " {n} {verb} still failing at the end of the window: {names}.",
            " None are still failing; the last failure was on {date}.")
        out.append(
            f"{len(broken)} broken hook{_s(len(broken))} exceeded the failure threshold "
            f"({sum(r['failed'] for r in broken):,} failures): {_names(broken)}.{note}"
        )
    looping = sorted((r for r in rows if r["retry_loops"]), key=lambda r: -r["retry_loops"])
    if looping:
        loops = sum(r["retry_loops"] for r in looping)
        out.append(
            f"{len(looping)} hook{_s(len(looping))} caused {loops:,} retry loop{_s(loops)} "
            f"(the same guard blocking {RETRY_LOOP_MIN}+ times in a row): {_names(looping)}."
        )
    slow = sorted((r for r in rows if r["timed_out"] >= SLOW_MIN and not _is_resolved(r)), key=lambda r: -r["timed_out"])
    if slow:
        out.append(
            f"{len(slow)} unresolved hook{_s(len(slow))} timed out {SLOW_MIN}+ times "
            f"({sum(r['timed_out'] for r in slow):,} timeouts): {_names(slow)}."
        )
    guarding = [r for r in rows if r.get("verdict") == "guarding" and safe_int(r.get("blocked"), 0) > 0]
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
    """Build active-only coaching cards from the full (untruncated) list of per-hook rows."""
    cards = []
    broken = [
        r for r in hooks
        if r.get("verdict") == "broken" and not _is_resolved(r) and r.get("failing") is not False
    ]
    if broken:
        names = ", ".join(
            f"{r['hook']} ({r['failed']:,}, {REASON_LABELS.get(r.get('top_reason'), 'failed')})" for r in broken[:3]
        )
        cards.append({
            "title": "Repair hooks that are failing to run",
            "evidence": f"{sum(r['failed'] for r in broken):,} hook runs failed instead of running: {names}.{_span(broken)}",
            "action": "Restore the missing or crashing scripts, or remove their entries from the hook config. A hook that fails to run is not protecting anything, and every failure adds noise to the agent's context.",
        })
    looping = sorted(
        (r for r in hooks if r.get("retry_loops") and r.get("ongoing") is not False),
        key=lambda r: -r["retry_loops"],
    )
    if looping:
        names = ", ".join(f"{r['hook']} ({r['retry_loops']:,} of {r['blocked']:,} blocks)" for r in looping[:3])
        cards.append({
            "title": "Break retry loops into guard hooks",
            "evidence": f"Retry loops (the same guard blocking {RETRY_LOOP_MIN}+ times in a row): {sum(r['retry_loops'] for r in looping):,} in total — {names}.",
            "action": "Make the block message state the exact next step, pre-load what the guard demands (for a skill guard, the skill) in role and subagent briefs, or narrow the hook's matcher if it fires on work it should allow.",
        })
    slow = sorted(
        (r for r in hooks if r.get("timed_out", 0) >= SLOW_MIN and not _is_resolved(r) and r.get("ongoing") is not False),
        key=lambda r: -r["timed_out"],
    )
    if slow:
        names = ", ".join(f"{r['hook']} ({r['timed_out']:,})" for r in slow[:3])
        cards.append({
            "title": "Speed up hooks that time out",
            "evidence": f"{sum(r['timed_out'] for r in slow):,} hook runs were cancelled at their timeout: {names}.",
            "action": "Move slow work out of the hook or raise its timeout. A timed-out hook delays every matching tool call and then does nothing.",
        })
    return cards


def hook_coaching_cards(agg):
    """Coaching cards for hooks.

    Friction cards fire only for broken hooks, retry loops, and slow hooks, and
    each names the hooks involved; a guard that blocks an action is doing its
    job and is never reported as friction. Guard blocks alone do produce one
    explanatory card, "Make X fire less", for the busiest guard with
    ``MIN_EXPLAIN_BLOCKS`` or more explained blocks: it says why the guard
    fired and what upstream change would reduce it. Prefers the cards and
    explanations pre-computed by ``aggregate_hook_health`` from the untruncated
    rows, so hooks past ``MAX_HOOK_ROWS`` are never dropped.
    """
    hh = agg.get("hook_health") if isinstance(agg.get("hook_health"), dict) else {}
    if isinstance(hh.get("coaching_cards"), list):
        cards = list(hh["coaching_cards"])
    else:
        cards = build_hook_coaching_cards(hh.get("hooks") or [])
    explained = hook_explanations(hh)
    if explained:
        top = max(explained, key=lambda x: x["blocks"])
        cards.append({
            "title": f"Make {top['hook']} fire less",
            "evidence": top["because"],
            "action": " ".join(top["suggestions"][:2]),
        })
    return cards


MIN_EXPLAIN_BLOCKS = 10
CAUSE_MIN_SHARE = 0.2
_CAUSE_PHRASES = {
    "subagent_without_skill": "{p}% were subagents that had not loaded the demanded skill when the guard fired",
    "skill_not_triggered": "{p}% were the main agent, which had not loaded the demanded skill when the guard fired",
    "context_lost": "{p}% demanded a skill that had already been loaded earlier in the session",
    "re_demanded": "{p}% re-demanded a skill that was already loaded without compaction",
    "skill_demanded": "{p}% demanded a skill, and this harness does not record whether it had been loaded",
    "subagent_cold_start": "{p}% were a subagent's first steps",
    "post_compaction": "{p}% came soon after a compaction",
    "main_cold_start": "{p}% were in the first steps of a main session",
    "subagent_mid_session": "{p}% were later in a subagent's run",
    "mid_session": "{p}% were mid-session in the main agent",
}


_READONLY_GIT_PREFIXES = (
    "git merge-base",
    "git merge-tree",
    "git status",
    "git log",
    "git diff",
    "git show",
    "git rev-parse",
    "git branch",
)


def _skill_list(demands, limit=3):
    names = list(demands)[:limit]
    return ", ".join(names) if names else "what the guard demands"


def hook_explanations(hook_health, rows=None):
    """Explain why each busy guard fired and what upstream change would make it fire less.

    Args:
        hook_health: The aggregate's ``hook_health`` section.
        rows: Full per-hook rows to explain. When omitted, pre-computed
            ``explanations`` are returned if present, else the (possibly
            truncated) ``hooks`` rows are explained.

    Returns:
        A list of ``{"hook", "blocks", "because", "suggestions"}`` for guards
        with at least ``MIN_EXPLAIN_BLOCKS`` explained blocks, busiest first.
        ``because`` states where the blocks happened, what the hook said, what
        it demanded, and what triggered it; ``suggestions`` are tied to those
        causes.
    """
    # Prefer explanations pre-computed from the untruncated rows.
    if rows is None and isinstance(hook_health.get("explanations"), list):
        return list(hook_health["explanations"])
    failing_compact = ((hook_health.get("compaction") or {}).get("failing_hooks")) or []
    out = []
    for r in (rows if rows is not None else hook_health.get("hooks") or []):
        why = r.get("why")
        if not isinstance(why, dict) or safe_int(why.get("explained"), 0) < MIN_EXPLAIN_BLOCKS:
            continue
        total = why["explained"]
        shares = {c["cause"]: c["share"] for c in why.get("causes") or []}
        parts = [
            _CAUSE_PHRASES[c["cause"]].format(p=round(c["share"] * 100))
            for c in (why.get("causes") or []) if c["cause"] in _CAUSE_PHRASES and c["share"] >= 0.05
        ]
        # State the hook's full block count; shares below are of the blocks that carry context.
        blocked = max(safe_int(r.get("blocked"), 0), total)
        because = f"{r['hook']} blocked {blocked:,} actions" + (f" (context recorded for {total:,})" if total < blocked else "") + "."
        if parts:
            because += " Of those, " + ", ".join(parts) + "."
        reason = next(iter(why.get("reason") or {}), "")
        if reason:
            because += f' The hook said: "{reason}".'
        demands = why.get("demands") or {}
        if demands:
            because += " Most demanded: " + ", ".join(f"{k} ({v:,})" for k, v in list(demands.items())[:3]) + "."
        near_compact = safe_int((why.get("phase") or {}).get("post_compaction"), 0)
        if near_compact:
            because += f" {near_compact:,} block{'' if near_compact == 1 else 's'} came within {POST_COMPACT_CALLS} tool calls of a compaction."
        trig = why.get("trigger") or {}
        top_trig, top_n = next(iter(trig.items()), ("", 0))
        # Share of all explained blocks: the trigger counter only keeps the top few commands.
        trig_total = max(total, sum(trig.values())) or 1
        dominant_cmd = bool(top_trig) and " " in top_trig and top_n / trig_total >= 0.5
        if dominant_cmd:
            because += f" {round(100 * top_n / trig_total)}% of blocks were triggered by `{top_trig}`."
        elif trig:
            because += " Triggered by: " + ", ".join(f"{k} ({v:,})" for k, v in list(trig.items())[:3]) + "."

        sug = []
        skills = _skill_list(demands)
        if shares.get("subagent_without_skill", 0) >= CAUSE_MIN_SHARE:
            sug.append(
                f"Put {skills} in the brief of the subagent roles that do this work, so their first step complies"
                " without the guard."
            )
        if shares.get("context_lost", 0) + shares.get("post_compaction", 0) >= CAUSE_MIN_SHARE:
            note = (
                "Skills loaded earlier in the session are being demanded again. Check what clears them: re-load"
                " skills and restate the goal right after compaction (a compaction hook or a standing instruction),"
                " and confirm the guard's own record of loaded skills survives the session."
            )
            if failing_compact:
                note += (
                    f" Compaction hooks failed to run in this window ({', '.join(failing_compact[:3])}); if they are meant"
                    " to restore skills in the same harness as this guard, repairing them is the first thing to check."
                )
            sug.append(note)
        if shares.get("re_demanded", 0) >= CAUSE_MIN_SHARE:
            sug.append(
                f"The guard re-demanded {skills} even though no compaction occurred in the session."
                " Check the guard's loaded-skill matcher and session state tracking (for example, alias"
                " normalization, path matching, or per-session state persistence) rather than blaming compaction."
            )
        if shares.get("skill_not_triggered", 0) >= CAUSE_MIN_SHARE:
            sug.append(
                f"{skills} did not load on their own in the main agent. Tighten the skill descriptions so they trigger"
                " when this work starts, or point to them from AGENTS.md or a session-start hook."
            )
        if shares.get("skill_demanded", 0) >= CAUSE_MIN_SHARE:
            sug.append(
                f"Make sure {skills} load before this work starts: role or subagent briefs, AGENTS.md, or a"
                " session-start hook."
            )
        ro_trigs = []
        r_low = reason.lower()
        if "protected branch" in r_low or "cannot commit/merge" in r_low or "directly on" in r_low:
            for tk, tv in trig.items():
                tk_l = str(tk or "").strip().lower()
                if any(tk_l == p or tk_l.startswith(p + " ") for p in _READONLY_GIT_PREFIXES):
                    ro_trigs.append((tk, safe_int(tv, 0)))
        ro_tot = sum(v for _, v in ro_trigs)
        ro_suggested = False
        if ro_trigs and (ro_tot >= 5 or ro_tot / trig_total >= 0.20):
            ro_trigs.sort(key=lambda kv: -kv[1])
            ro_lbl = ", ".join(f"{k} ({v:,})" for k, v in ro_trigs[:3])
            sug.append(
                f"False-positive protected-branch match: read-only git commands ({ro_lbl}) triggered "
                f"{ro_tot:,} block(s) ({round(100 * ro_tot / trig_total)}%); the hook's command matcher appears overly "
                "broad. Verify in a few sessions and narrow the matcher so it only matches mutating commands (for "
                "example `git commit` or `git merge ` with a trailing word boundary) and excludes read-only "
                "subcommands like `git merge-base` / `git merge-tree`."
            )
            ro_suggested = True
        if top_trig and " " in top_trig and top_n / trig_total >= 0.25 and not ro_suggested:
            sug.append(
                f"`{top_trig}` appears to have triggered {round(100 * top_n / trig_total)}% of blocks. That is inferred"
                " from the hook's message, so verify it in a few sessions; if the hook's matcher is not meant to"
                " cover that command, narrow the matcher."
            )
        if not sug:
            sug.append("No single cause dominates. Read the sessions with the most blocks before changing the hook or the briefs.")
        out.append({"hook": r["hook"], "blocks": blocked, "because": because, "suggestions": sug})
    out.sort(key=lambda x: -x["blocks"])
    return out


_VERDICT_STYLE = {
    "broken": ("BROKEN", "var(--adverse-ink)"),
    "friction": ("FRICTION", "var(--adverse-ink)"),
    "slow": ("SLOW", "var(--direction)"),
    "flaky": ("FLAKY", "var(--direction)"),
    "resolved_historical": ("RESOLVED", "var(--muted)"),
    "guarding": ("GUARDING", "var(--evidence-ink)"),
    "healthy": ("HEALTHY", "var(--evidence-ink)"),
}


def render_hook_health_card(agg):
    """Render the per-hook Hook Health table, or "" when no hook activity was mined."""
    hh = agg.get("hook_health") if isinstance(agg.get("hook_health"), dict) else {}
    hooks = hh.get("hooks") or []
    if not hooks:
        return ""
    e = _e
    rows = []
    for r in hooks:
        lbl, fg = _VERDICT_STYLE.get(r.get("verdict"), (str(r.get("verdict") or "").upper(), "var(--ink)"))
        res_note = str(r.get("resolved_note") or "").strip()
        notes = [n for n in (
            REASON_LABELS.get(r.get("top_reason"), ""),
            f"last {r['last_failed']}" if r.get("last_failed") else "",
            "still failing" if r.get("failing") else "",
            res_note if r.get("failed") else "",
        ) if n]
        failed = f"{safe_int(r.get('failed'), 0):,}" + (f" ({e(', '.join(notes))})" if notes and r.get("failed") else "")
        timed_out = f"{safe_int(r.get('timed_out'), 0):,}" + (f" ({e(res_note)})" if res_note and not r.get("failed") else "")
        rows.append(
            f"<tr><td><strong>{e(r.get('hook'))}</strong></td>"
            f'<td><span class="verdict" style="color:{fg}">{e(lbl)}</span></td>'
            f"<td>{failed}</td><td class=\"num\">{timed_out}</td>"
            f'<td class="num">{safe_int(r.get("blocked"), 0):,}</td><td class="num">{safe_int(r.get("retry_loops"), 0):,}</td>'
            f'<td class="num">{safe_int(r.get("sessions"), 0):,}</td>'
            f'<td class="date">{e(r.get("last_seen") or "—")}{" (ongoing)" if r.get("ongoing") else ""}</td></tr>'
        )
    summ = "".join(f"<li>{e(line)}</li>" for line in (hh.get("summary") or []))
    summ_html = f'<ul class="hook-summary-list">{summ}</ul>' if summ else ""

    def _guard_card(x):
        desc = x["because"].removeprefix(x["hook"] + " ")
        sugs = "".join(f"<li>{e(sg)}</li>" for sg in x["suggestions"])
        return (
            '<div class="guard-why">'
            f'<div class="guard-why-head"><strong>{e(x["hook"])}</strong>'
            f'<span class="guard-why-blocks">{safe_int(x.get("blocks"), 0):,} blocks</span></div>'
            f'<p class="guard-why-desc">{e(desc)}</p>'
            f'<ul class="guard-why-sugs">{sugs}</ul></div>'
        )

    explained = hook_explanations(hh)
    why_html = ""
    if explained:
        top_cards = "".join(_guard_card(x) for x in explained[:3])
        extra = explained[3:]
        extra_html = ""
        if extra:
            extra_blocks = sum(safe_int(x.get("blocks"), 0) for x in extra)
            extra_cards = "".join(_guard_card(x) for x in extra)
            extra_html = (
                '<details class="more-guards">'
                f'<summary>Show {len(extra)} more guard{"" if len(extra) == 1 else "s"} ({extra_blocks:,} blocks)</summary>'
                f'<div class="guard-why-list">{extra_cards}</div></details>'
            )
        why_html = (
            '<div class="chart-title guard-why-heading">Why the guards fired</div>'
            '<div class="card-hint">'
            "Each block is evidence of a gap upstream. Fix the cause and the hook fires less."
            f'</div><div class="guard-why-list">{top_cards}</div>{extra_html}'
        )
    more = safe_int(hh.get("hooks_total"), 0) - len(hooks)
    foot = f'<p class="chart-foot">Showing {len(hooks)} of {len(hooks) + more} hooks, worst first.</p>' if more > 0 else ""
    rate_pct = f"{BROKEN_RATE_MIN_PCT:g}%"
    return (
        '<div class="chart-card" id="section-hook-health">'
        '<div class="chart-title">Hook Health</div>'
        '<div class="card-hint">'
        "A block is a guard doing its job and is not counted as an error. "
        f"<strong>Broken</strong>: failed to run {BROKEN_MIN}+ times at &ge;{rate_pct} failure rate "
        f"(or {BROKEN_MIN}+ times when total runs are unobservable). "
        f"<strong>Flaky</strong>: 1&ndash;{BROKEN_MIN - 1} failures/timeouts, or {BROKEN_MIN}+ failures below the {rate_pct} broken rate threshold. "
        f"<strong>Resolved</strong>: historical pre-fix failures followed by {RESOLVED_OK_MIN}+ clean runs. "
        f"<strong>Friction</strong>: the same guard blocked {RETRY_LOOP_MIN}+ times in a row (a retry loop). "
        f"<strong>Slow</strong>: timed out {SLOW_MIN}+ times. <strong>Guarding</strong>: blocks only, no loops. <strong>Healthy</strong>: clean runs only."
        "</div>"
        f"{summ_html}"
        '<div class="table-scroll"><table class="skill-table">'
        '<thead><tr><th>Hook</th><th>Verdict</th><th>Failed to Run</th><th class="num">Timed Out</th>'
        '<th class="num">Guard Blocks</th><th class="num">Retry Loops</th><th class="num">Sessions</th>'
        '<th class="date" title="Last problem date for hooks with issues; last activity date for guarding/healthy hooks">Last Issue / Activity</th></tr></thead>'
        f'<tbody>{"".join(rows)}</tbody></table></div>{foot}{why_html}</div>'
    )
