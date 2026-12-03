#!/usr/bin/env python3
"""Offline HTML & inline-SVG renderers for /debrief v3 Delta Strip & History & Progress tab."""
import math

from debrief_common import safe_float, safe_int
from debrief_format import html_escape as _e
from debrief_history import fmt_plain_num

_REPO_COLORS = (
    "var(--direction)",
    "var(--evidence)",
    "var(--adverse)",
    "#D97706",
    "#0284C7",
    "#9333EA",
    "#059669",
    "#E11D48",
)


def window_label_for_agg(agg):
    """Return a concise human window label for Tab 1 (e.g. 'Last 30 Days', 'All Time')."""
    meta = agg.get("meta") if isinstance(agg.get("meta"), dict) else {}
    scope = meta.get("scope") if isinstance(meta.get("scope"), dict) else {}
    if scope.get("all_time"):
        return "All Time"
    mode = str(scope.get("mode") or "")
    if mode == "session":
        return "Single Session"
    if mode == "sessions":
        return "Selected Sessions"
    days = scope.get("days")
    if isinstance(days, int) and days > 0:
        return f"Last {days} Days"
    return "Last 30 Days"


def _fmt_signed_change(val, decimals=2, suffix=""):
    """Format a non-zero signed delta cleanly; never emit +0.0 or -0.0."""
    if val is None:
        return ""
    v = round(float(val), decimals) + 0.0
    if v == 0.0:
        return "no change"
    sign = "+" if v > 0 else "-"
    return f"{sign}{fmt_plain_num(abs(v), decimals)}{suffix}"


def _fmt_int_delta(val):
    if val is None:
        return "—"
    iv = int(val)
    if iv > 0:
        return f"+{iv:,}"
    return f"{iv:,}"


def _fmt_net_int_delta(val):
    if val is None:
        return "—"
    iv = int(val)
    if iv > 0:
        return f"+{iv:,} net"
    if iv < 0:
        return f"{iv:,} net"
    return "0 net"


def _fmt_start_now(metric, suffix="", decimals=2):
    if not isinstance(metric, dict):
        return "—"
    s, n = metric.get("start"), metric.get("now")
    if n is None:
        return "—"
    if s is None:
        return f"{fmt_plain_num(n, decimals)}{suffix}"
    return f"{fmt_plain_num(s, decimals)}{suffix} &rarr; {fmt_plain_num(n, decimals)}{suffix}"


def _direction_note(metric, unit="", decimals=2, empty_note="Not enough data yet"):
    if not isinstance(metric, dict) or metric.get("now") is None:
        return empty_note, "delta-flat"
    if metric.get("start") is None:
        bdate = str(metric.get("baseline_date") or "").strip()
        if bdate:
            return f"Now {fmt_plain_num(metric['now'], decimals)}{unit} · baseline starts {bdate}", "delta-flat"
        return "Baseline starts today", "delta-flat"
    d = metric.get("delta")
    imp = metric.get("improved")
    since_date = str(metric.get("since_date") or "").strip()
    since_suffix = f" (since {since_date})" if since_date else ""
    if d is None or round(float(d), decimals) == 0.0:
        if since_date:
            return f"No change (since {since_date})", "delta-flat"
        return "No change since start", "delta-flat"
    mag = fmt_plain_num(abs(float(d)), decimals)
    verb = "Down" if float(d) < 0 else "Up"
    cls = "delta-up" if imp is True else ("delta-down" if imp is False else "delta-flat")
    if unit == "%":
        return f"{verb} {mag} points{since_suffix}", cls
    return f"{verb} by {mag}{unit}{since_suffix}", cls


def render_mode_switcher(agg, history):
    """Render high-contrast accessible two-tab mode switcher when >=2 distinct checkpoints exist."""
    if not isinstance(history, dict) or not history.get("has_history"):
        return ""
    win_lbl = window_label_for_agg(agg)
    return (
        '<div class="mode-switcher" role="tablist" aria-label="Report view">'
        f'<button class="mode-tab is-active" id="tab-current" role="tab" type="button" '
        f'aria-selected="true" aria-controls="panel-current" data-view="current">'
        f'Current Report ({_e(win_lbl)})</button>'
        f'<button class="mode-tab" id="tab-history" role="tab" type="button" '
        f'aria-selected="false" aria-controls="panel-history" data-view="history" tabindex="-1">'
        f'History &amp; Progress (Start &rarr; Now)</button>'
        '</div>'
    )


def render_history_masthead(agg, history):
    """Return (history_subtitle_html, history_kpi_dl_html) for dynamic masthead swapping."""
    if not isinstance(history, dict) or not history.get("has_history"):
        return "", ""
    traj = history.get("trajectory") or {}
    meta = agg.get("meta") if isinstance(agg.get("meta"), dict) else {}
    harnesses_lbl = ", ".join(str(x) for x in (meta.get("harnesses") or ["muse", "agy", "claude"]))
    proj_lbl = f" &middot; Project: {_e(meta['project'])}" if meta.get("project") else " &middot; All projects"
    since_txt = str(traj.get("tracking_since") or "Start")
    cp_n = safe_int(traj.get("checkpoints"), 0)
    fixes_n = safe_int(traj.get("fixes_verified"), 0)

    epc_str = _fmt_start_now(traj.get("errors_per_chat"), suffix="", decimals=2)
    clean_str = _fmt_start_now(traj.get("clean_prs_pct"), suffix="%", decimals=1)
    self_str = _fmt_start_now(traj.get("skills_self_loaded_pct"), suffix="%", decimals=1)

    subtitle_html = (
        f'<p class="subtitle" data-view-panel="history" hidden>'
        f'Tracking since {_e(since_txt)} &middot; {cp_n:,} checkpoints &middot; '
        f'Harnesses: {_e(harnesses_lbl)}{proj_lbl}</p>'
    )
    kpi_html = (
        '<dl class="masthead-meta masthead-meta-history" data-view-panel="history" hidden>'
        f'<div><dt>Tracking since</dt><dd data-history-kpi="tracking-since">{_e(since_txt)}</dd></div>'
        f'<div><dt>Checkpoints</dt><dd data-history-kpi="checkpoints">{cp_n:,}</dd></div>'
        f'<div><dt>Errors/chat</dt><dd data-history-kpi="errors-per-chat">{epc_str}</dd></div>'
        f'<div><dt>Clean PRs</dt><dd data-history-kpi="clean-prs">{clean_str}</dd></div>'
        f'<div><dt>Skills self-loaded</dt><dd data-history-kpi="skills-self-loaded">{self_str}</dd></div>'
        f'<div><dt>Fixes verified</dt><dd data-history-kpi="fixes-verified">{fixes_n:,}</dd></div>'
        '</dl>'
    )
    return subtitle_html, kpi_html


def render_history_nav_links(history):
    """Render the sticky .site-nav link set for the History & Progress view."""
    if not isinstance(history, dict) or not history.get("has_history"):
        return ""
    return (
        '<div class="nav-links" data-view-panel="history" hidden>'
        '<a href="#history-start-now" data-index="01">Start vs Now</a>'
        '<a href="#history-mistakes" data-index="02">Fewer Mistakes</a>'
        '<a href="#history-pr-bugs" data-index="03">Cleaner PRs</a>'
        '<a href="#history-fixes" data-index="04">Fixes &amp; Impact</a>'
        '</div>'
    )


def render_delta_strip(delta_strip):
    """Render the plain-English 'What Changed Since Your Last Run' strip at the top of 01 Summary."""
    if not isinstance(delta_strip, dict):
        return ""

    prev_date = str(delta_strip.get("prev_date") or "").strip()
    if delta_strip.get("unchanged"):
        since_part = f" from {_e(prev_date)}" if prev_date else ""
        return (
            '<div class="delta-strip delta-strip-unchanged" id="section-delta-strip" data-unchanged="true">'
            '<div class="delta-strip-head">'
            '<span class="delta-strip-title">Nothing Changed Since Your Last Run</span>'
            '</div>'
            f'<p class="delta-strip-calm">Everything matches your last debrief{since_part} '
            '&mdash; no new chats, repo commits, or PR reviews since then.</p>'
            '</div>'
        )

    tiles = []

    new_chats = delta_strip.get("new_chats")
    if new_chats is not None:
        nc_val = int(new_chats)
        prev_chats = delta_strip.get("prev_chats")
        curr_chats = delta_strip.get("curr_chats")
        cls = "delta-flat"
        sub = (
            f'<div class="delta-tile-sub">{safe_int(prev_chats, 0):,} &rarr; {safe_int(curr_chats, 0):,} in window</div>'
            if (prev_chats is not None and curr_chats is not None)
            else '<div class="delta-tile-sub">net change in window</div>'
        )
        tiles.append(
            f'<div class="delta-tile" data-delta-metric="new-chats" data-delta-value="{nc_val}">'
            '<div class="delta-tile-label">Chats in window</div>'
            f'<div class="delta-tile-value {cls}">{_e(_fmt_net_int_delta(nc_val))}</div>'
            f'{sub}</div>'
        )

    new_pr = delta_strip.get("new_pr_catches")
    if new_pr is not None:
        npc_val = int(new_pr)
        prev_pr = delta_strip.get("prev_pr_catches")
        curr_pr = delta_strip.get("curr_pr_catches")
        cls = "delta-up" if npc_val < 0 else ("delta-down" if npc_val > 0 else "delta-flat")
        sub = (
            f'<div class="delta-tile-sub">{safe_int(prev_pr, 0):,} &rarr; {safe_int(curr_pr, 0):,} serious P0/P1 in window</div>'
            if (prev_pr is not None and curr_pr is not None)
            else '<div class="delta-tile-sub">serious P0/P1 in window</div>'
        )
        tiles.append(
            f'<div class="delta-tile" data-delta-metric="new-pr-catches" data-delta-value="{npc_val}">'
            '<div class="delta-tile-label">Serious PR bugs in window</div>'
            f'<div class="delta-tile-value {cls}">{_e(_fmt_net_int_delta(npc_val))}</div>'
            f'{sub}</div>'
        )

    vf = safe_int(delta_strip.get("verified_fixes"), 0)
    vf_cls = "delta-up" if vf > 0 else "delta-flat"
    tiles.append(
        f'<div class="delta-tile" data-delta-metric="verified-fixes" data-delta-value="{vf}">'
        '<div class="delta-tile-label">Verified fixes</div>'
        f'<div class="delta-tile-value {vf_cls}">{vf:,}</div>'
        '</div>'
    )

    err_mv = delta_strip.get("error_movement")
    if isinstance(err_mv, dict) and err_mv.get("prev") is not None and err_mv.get("curr") is not None:
        ep = fmt_plain_num(err_mv["prev"], 2)
        ec = fmt_plain_num(err_mv["curr"], 2)
        ed_txt = _fmt_signed_change(err_mv.get("delta"), 2)
        imp = err_mv.get("improved")
        cls = "delta-up" if imp is True else ("delta-down" if imp is False else "delta-flat")
        tiles.append(
            f'<div class="delta-tile" data-delta-metric="errors-per-chat" '
            f'data-delta-prev="{_e(ep)}" data-delta-curr="{_e(ec)}" '
            f'data-delta-value="{_e(fmt_plain_num(err_mv.get("delta"), 2))}">'
            '<div class="delta-tile-label">Errors / chat</div>'
            f'<div class="delta-tile-value {cls}">{_e(ep)} &rarr; {_e(ec)}</div>'
            f'<div class="delta-tile-sub">{_e(ed_txt)}</div>'
            '</div>'
        )

    sc_mv = delta_strip.get("score_movement")
    if isinstance(sc_mv, dict) and sc_mv.get("prev") is not None and sc_mv.get("curr") is not None:
        sp = fmt_plain_num(sc_mv["prev"], 1)
        sc = fmt_plain_num(sc_mv["curr"], 1)
        sd_txt = _fmt_signed_change(sc_mv.get("delta"), 1, " pts")
        imp = sc_mv.get("improved")
        cls = "delta-up" if imp is True else ("delta-down" if imp is False else "delta-flat")
        tiles.append(
            f'<div class="delta-tile" data-delta-metric="health-score" '
            f'data-delta-prev="{_e(sp)}" data-delta-curr="{_e(sc)}" '
            f'data-delta-value="{_e(fmt_plain_num(sc_mv.get("delta"), 1))}">'
            '<div class="delta-tile-label">Health score</div>'
            f'<div class="delta-tile-value {cls}">{_e(sp)} &rarr; {_e(sc)}</div>'
            f'<div class="delta-tile-sub">{_e(sd_txt)}</div>'
            '</div>'
        )

    if not tiles:
        return ""

    since_badge = f'<span class="delta-strip-since">Since {_e(prev_date)}</span>' if prev_date else ""
    return (
        '<div class="delta-strip" id="section-delta-strip" data-unchanged="false">'
        '<div class="delta-strip-head">'
        '<span class="delta-strip-title">What Changed Since Your Last Run</span>'
        f'{since_badge}'
        '</div>'
        f'<div class="delta-strip-grid">{"".join(tiles)}</div>'
        '</div>'
    )


def _render_line_trend_svg(
    title,
    chart_id,
    points,
    value_key,
    unit_label,
    stroke_var="var(--direction)",
    total_checkpoints=None,
    granularity=None,
):
    """Render an offline inline SVG line/area trend chart with exact data point tooltips."""
    valid = [p for p in (points or []) if p.get(value_key) is not None]
    if not valid:
        return (
            f'<div class="chart-card history-chart-card" data-chart="{_e(chart_id)}">'
            f'<div class="chart-title">{_e(title)}</div>'
            '<div class="card-hint">Not enough session data recorded across checkpoints yet.</div>'
            '</div>'
        )

    w, h = 520.0, 230.0
    pl, pr, pt, pb = 50.0, 26.0, 24.0, 42.0
    plot_w = w - pl - pr
    plot_h = h - pt - pb

    vals = [safe_float(p.get(value_key), 0.0) for p in valid]
    raw_max = max(vals)
    y_max = max(0.5, raw_max * 1.2)
    # Choose clean rounded top tick that ALWAYS stays strictly above raw_max
    if y_max <= 1.0:
        y_max = round(max(1.0, raw_max * 1.2), 1)
    elif y_max <= 5.0:
        y_max = float(int(y_max) + 1)
    else:
        step = max(1.0, float(math.ceil(y_max / 4.0)))
        y_max = step * 4.0

    n = len(valid)
    coords = []
    for idx, p in enumerate(valid):
        x = pl + (plot_w / 2.0 if n == 1 else (plot_w * idx / float(n - 1)))
        v = safe_float(p.get(value_key), 0.0)
        y = pt + plot_h - (v / y_max) * plot_h
        coords.append((x, y, p, v))

    svg = [
        f'<svg viewBox="0 0 {int(w)} {int(h)}" width="520" height="230" role="img" '
        f'aria-label="{_e(title)}" class="history-svg" data-chart-svg="{_e(chart_id)}">'
    ]

    # Horizontal grid lines & Y ticks (0, 25%, 50%, 75%, 100%)
    for step_i in range(5):
        frac = step_i / 4.0
        yv = y_max * frac
        yy = pt + plot_h - frac * plot_h
        svg.append(f'<line x1="{pl:.1f}" y1="{yy:.1f}" x2="{w - pr:.1f}" y2="{yy:.1f}" class="plot-grid" stroke-width="1"/>')
        svg.append(
            f'<text x="{pl - 8:.1f}" y="{yy:.1f}" text-anchor="end" dy="0.35em" '
            f'class="plot-tick" font-size="11">{_e(fmt_plain_num(yv, 2))}</text>'
        )

    # X axis baseline
    base_y = pt + plot_h
    svg.append(f'<line x1="{pl:.1f}" y1="{base_y:.1f}" x2="{w - pr:.1f}" y2="{base_y:.1f}" class="plot-axis" stroke-width="1"/>')

    # Soft area polygon + trend line
    if len(coords) >= 2:
        area_pts = [f"{coords[0][0]:.1f},{base_y:.1f}"]
        line_pts = []
        for x, y, _, _ in coords:
            area_pts.append(f"{x:.1f},{y:.1f}")
            line_pts.append(f"{x:.1f},{y:.1f}")
        area_pts.append(f"{coords[-1][0]:.1f},{base_y:.1f}")
        svg.append(f'<polygon points="{" ".join(area_pts)}" fill="{stroke_var}" fill-opacity="0.12"/>')
        svg.append(
            f'<polyline points="{" ".join(line_pts)}" fill="none" stroke="{stroke_var}" '
            'stroke-width="2.5" stroke-linejoin="round" stroke-linecap="round"/>'
        )

    # Data points, value labels, and X labels
    label_stride = max(1, (n + 5) // 6)
    for idx, (x, y, p, v) in enumerate(coords):
        lbl = str(p.get("week_label") or p.get("week") or "")
        sess = safe_int(p.get("sessions"), 0)
        val_txt = fmt_plain_num(v, 2)
        tip = f"{lbl}: {val_txt} {unit_label} ({sess:,} chats)"
        svg.append(
            f'<circle cx="{x:.1f}" cy="{y:.1f}" r="4.5" fill="{stroke_var}" class="dot-ring" stroke-width="1.5" '
            f'data-point-label="{_e(lbl)}" data-point-value="{_e(val_txt)}" data-point-sessions="{sess}">'
            f'<title>{_e(tip)}</title></circle>'
        )
        svg.append(
            f'<text x="{x:.1f}" y="{max(pt + 9.0, y - 9.0):.1f}" text-anchor="middle" '
            f'class="plot-label" font-size="11" font-weight="600">{_e(val_txt)}</text>'
        )
        if idx % label_stride == 0 or idx == n - 1:
            svg.append(
                f'<text x="{x:.1f}" y="{base_y + 18:.1f}" text-anchor="middle" '
                f'class="plot-tick" font-size="11">{_e(lbl)}</text>'
            )

    svg.append("</svg>")
    tot_cp = safe_int(total_checkpoints, 0) if total_checkpoints is not None else 0
    wk_noun = "week" if n == 1 else "weeks"
    if granularity == "week":
        if tot_cp > 0:
            cp_noun = "checkpoint" if tot_cp == 1 else "checkpoints"
            foot_scope = f"measured across {n:,} {wk_noun} ({tot_cp:,} {cp_noun})."
        else:
            foot_scope = f"measured across {n:,} {wk_noun}."
    elif tot_cp > 0 and tot_cp != n:
        cp_noun = "checkpoint" if tot_cp == 1 else "checkpoints"
        foot_scope = f"measured across {n:,} of {tot_cp:,} {cp_noun}."
    else:
        cp_noun = "checkpoint" if n == 1 else "checkpoints"
        foot_scope = f"measured across {n:,} {cp_noun}."
    return (
        f'<div class="chart-card history-chart-card" data-chart="{_e(chart_id)}">'
        f'<div class="chart-title">{_e(title)}</div>'
        f'<div class="plot-scroll">{"".join(svg)}</div>'
        f'<p class="chart-foot">Lower is better &middot; {foot_scope}</p>'
        '</div>'
    )


def _render_pr_bugs_stacked_svg(weekly_pr_bugs, repos, pr_bugs_mode=None):
    """Render an offline inline SVG stacked bar chart of serious P0/P1 PR bugs by repo."""
    measured = [b for b in (weekly_pr_bugs or []) if isinstance(b, dict) and isinstance(b.get("by_repo"), dict)]
    if not measured:
        return (
            '<div class="chart-card history-empty-card" data-chart="weekly-pr-bugs">'
            '<div class="chart-title">Serious PR Bugs Caught After Push (P0 / P1)</div>'
            '<p class="card-hint">No PR review history synced yet. Run <code>debrief sync-github</code> '
            'to track critical and blocker bugs caught after push over time.</p>'
            '</div>'
        )

    mode = "snapshot_window" if pr_bugs_mode == "snapshot_window" else "event_week"
    if mode == "snapshot_window":
        chart_title = "Serious PR Bugs per Snapshot Window by Repository"
        aria_lbl = "Serious PR Bugs per Snapshot Window by Repository"
        caption_txt = "Serious P0/P1 bugs per snapshot window by repository (rolling window totals; CI-timing false alarms excluded)"
        noise_scope = " across checkpoints"
        foot_lead = (
            "Each bar shows rolling-window totals recorded at that checkpoint for real critical and blocker (P0/P1) bugs. "
            "CI-timing and sandbox false alarms are excluded"
        )
    else:
        chart_title = "Serious PR Bugs Caught After Push by Repository"
        aria_lbl = "Weekly Serious PR Bugs Caught After Push by Repo"
        caption_txt = "Serious P0/P1 bugs caught after push each week by repository (CI-timing false alarms excluded)"
        noise_scope = ""
        foot_lead = (
            "Counts only real critical and blocker (P0/P1) bugs bucketed by each PR's event week "
            "(deduplicated across overlapping runs). CI-timing and sandbox false alarms are excluded"
        )

    color_map = {r: _REPO_COLORS[i % len(_REPO_COLORS)] for i, r in enumerate(repos)}
    w, h = 680.0, 250.0
    pl, pr, pt, pb = 48.0, 24.0, 28.0, 44.0
    plot_w = w - pl - pr
    plot_h = h - pt - pb

    max_tot = max((safe_int(b.get("total"), 0) for b in measured), default=0)
    raw_top = max(4, max_tot + (1 if max_tot >= 4 else 0))
    y_steps = 4
    tick_step = max(1, int(math.ceil(raw_top / float(y_steps))))
    y_max = float(tick_step * y_steps)

    svg = [
        f'<svg viewBox="0 0 {int(w)} {int(h)}" width="680" height="250" role="img" '
        f'aria-label="{_e(aria_lbl)}" class="history-svg" data-chart-svg="weekly-pr-bugs">'
    ]

    base_y = pt + plot_h
    for si in range(y_steps + 1):
        yv = si * tick_step
        yy = base_y - (float(yv) / y_max) * plot_h
        svg.append(f'<line x1="{pl:.1f}" y1="{yy:.1f}" x2="{w - pr:.1f}" y2="{yy:.1f}" class="plot-grid" stroke-width="1"/>')
        svg.append(
            f'<text x="{pl - 8:.1f}" y="{yy:.1f}" text-anchor="end" dy="0.35em" '
            f'class="plot-tick" font-size="11">{int(yv)}</text>'
        )

    svg.append(f'<line x1="{pl:.1f}" y1="{base_y:.1f}" x2="{w - pr:.1f}" y2="{base_y:.1f}" class="plot-axis" stroke-width="1"/>')

    n = len(measured)
    slot_w = plot_w / float(max(1, n))
    bar_w = min(56.0, max(18.0, slot_w * 0.56))

    for idx, bucket in enumerate(measured):
        cx = pl + slot_w * (idx + 0.5)
        bx = cx - bar_w / 2.0
        wkey = str(bucket.get("week") or "")
        lbl = str(bucket.get("week_label") or wkey or "")
        tot = safe_int(bucket.get("total"), 0)
        by_repo = bucket.get("by_repo") if isinstance(bucket.get("by_repo"), dict) else {}

        curr_y = base_y
        for rname in repos:
            cnt = max(0, safe_int(by_repo.get(rname), 0))
            if cnt <= 0:
                continue
            seg_h = (float(cnt) / y_max) * plot_h
            seg_y = curr_y - seg_h
            col = color_map[rname]
            tip = f"{lbl} — {rname}: {cnt} serious P0/P1 bug{'s' if cnt != 1 else ''}"
            svg.append(
                f'<rect x="{bx:.1f}" y="{seg_y:.1f}" width="{bar_w:.1f}" height="{max(1.0, seg_h):.1f}" '
                f'rx="2" fill="{col}" data-week="{_e(lbl)}" data-iso-week="{_e(wkey)}" data-repo="{_e(rname)}" data-count="{cnt}">'
                f'<title>{_e(tip)}</title></rect>'
            )
            curr_y = seg_y

        svg.append(
            f'<text x="{cx:.1f}" y="{max(pt + 10.0, curr_y - 7.0):.1f}" text-anchor="middle" '
            f'class="plot-label" font-size="12" font-weight="600" '
            f'data-week-label="{_e(lbl)}" data-iso-week="{_e(wkey)}" data-week-total="{tot}">{tot}</text>'
        )
        svg.append(
            f'<text x="{cx:.1f}" y="{base_y + 18:.1f}" text-anchor="middle" '
            f'class="plot-tick" font-size="11">{_e(lbl)}</text>'
        )

    svg.append("</svg>")

    legend_items = []
    for rname in repos:
        col = color_map[rname]
        legend_items.append(
            f'<span class="history-legend-item">'
            f'<i class="history-legend-swatch" style="background:{col}"></i>{_e(rname)}</span>'
        )
    legend_html = f'<div class="history-legend">{"".join(legend_items)}</div>' if legend_items else ""

    tot_noise_excl = sum(safe_int(b.get("timing_noise_excluded"), 0) for b in measured)
    noise_note = (
        f" ({tot_noise_excl:,} CI-timing/sandbox false alarm{'s' if tot_noise_excl != 1 else ''} excluded{noise_scope})"
        if tot_noise_excl > 0
        else ""
    )

    return (
        f'<div class="chart-card" data-chart="weekly-pr-bugs" data-pr-bugs-mode="{_e(mode)}">'
        f'<div class="chart-title">{_e(chart_title)}</div>'
        f'<p class="card-hint">{_e(caption_txt)}</p>'
        f'{legend_html}'
        f'<div class="plot-scroll">{"".join(svg)}</div>'
        f'<p class="chart-foot">{_e(foot_lead)}{_e(noise_note)}.</p>'
        '</div>'
    )


def render_history_panel(history):
    """Render Tab 2: History & Progress (Start -> Now) with 4 plain-English sections."""
    if not isinstance(history, dict) or not history.get("has_history"):
        return ""

    traj = history.get("trajectory") or {}
    since_txt = str(traj.get("tracking_since") or "Start")
    latest_txt = str(traj.get("latest_date") or "Now")
    cp_n = safe_int(traj.get("checkpoints"), 0)
    fixes_n = safe_int(traj.get("fixes_verified"), 0)

    # 01: Start vs Now journey cards
    epc = traj.get("errors_per_chat") or {}
    rpc = traj.get("redirects_per_chat") or {}
    cpr = traj.get("clean_prs_pct") or {}
    slf = traj.get("skills_self_loaded_pct") or {}

    epc_note, epc_cls = _direction_note(epc, " per chat", decimals=2)
    rpc_note, rpc_cls = _direction_note(rpc, " per chat", decimals=2)
    cpr_note, cpr_cls = _direction_note(cpr, "%", decimals=1, empty_note="No PR reviews synced yet")
    slf_note, slf_cls = _direction_note(slf, "%", decimals=1, empty_note="Not measured yet")
    fix_note = "Confirmed to help" if fixes_n > 0 else "No verified fixes yet"
    fix_cls = "delta-up" if fixes_n > 0 else "delta-flat"

    journey_cards = (
        '<div class="journey-grid">'
        f'<div class="journey-card" data-journey-metric="errors-per-chat">'
        '<div class="journey-label">Errors per chat</div>'
        f'<div class="journey-value">{_fmt_start_now(epc, "", 2)}</div>'
        f'<div class="journey-note {epc_cls}">{_e(epc_note)}</div>'
        '</div>'
        f'<div class="journey-card" data-journey-metric="redirects-per-chat">'
        '<div class="journey-label">Goal redirects per chat</div>'
        f'<div class="journey-value">{_fmt_start_now(rpc, "", 2)}</div>'
        f'<div class="journey-note {rpc_cls}">{_e(rpc_note)}</div>'
        '</div>'
        f'<div class="journey-card" data-journey-metric="clean-prs-pct">'
        '<div class="journey-label">Clean PRs after push</div>'
        f'<div class="journey-value">{_fmt_start_now(cpr, "%", 1)}</div>'
        f'<div class="journey-note {cpr_cls}">{_e(cpr_note)}</div>'
        '</div>'
        f'<div class="journey-card" data-journey-metric="skills-self-loaded-pct">'
        '<div class="journey-label">Skills self-loaded</div>'
        f'<div class="journey-value">{_fmt_start_now(slf, "%", 1)}</div>'
        f'<div class="journey-note {slf_cls}">{_e(slf_note)}</div>'
        '</div>'
        f'<div class="journey-card" data-journey-metric="fixes-verified">'
        '<div class="journey-label">Verified fixes</div>'
        f'<div class="journey-value">{fixes_n:,}</div>'
        f'<div class="journey-note {fix_cls}">{_e(fix_note)}</div>'
        '</div>'
        '</div>'
    )

    # 02: Fewer Mistakes SVG charts
    mistakes = history.get("weekly_mistakes") or []
    gran = history.get("bucket_granularity")
    err_chart = _render_line_trend_svg(
        "Tool Errors per Chat",
        "errors-per-chat",
        mistakes,
        "errors_per_chat",
        "errors/chat",
        stroke_var="var(--adverse)",
        total_checkpoints=cp_n,
        granularity=gran,
    )
    red_chart = _render_line_trend_svg(
        "Goal Redirects per Chat",
        "redirects-per-chat",
        mistakes,
        "redirects_per_chat",
        "redirects/chat",
        stroke_var="var(--direction)",
        total_checkpoints=cp_n,
        granularity=gran,
    )

    # 03: Cleaner PRs stacked bar chart
    pr_bugs_mode = history.get("pr_bugs_mode")
    pr_bugs_html = _render_pr_bugs_stacked_svg(
        history.get("weekly_pr_bugs") or [],
        history.get("pr_bug_repos") or [],
        pr_bugs_mode=pr_bugs_mode,
    )
    if pr_bugs_mode == "snapshot_window":
        pr_section_intro = (
            "Serious P0/P1 bugs per snapshot window by repository "
            "(rolling window totals; CI-timing false alarms excluded)."
        )
    else:
        pr_section_intro = (
            "Serious P0/P1 bugs caught after push each week by repository "
            "(CI-timing false alarms excluded)."
        )

    # 04: Fixes & Impact timeline
    fixes = history.get("fixes_timeline") or []
    if fixes:
        fix_rows = []
        for item in fixes:
            pill_lbl = str(item.get("status_pill") or "Still watching")
            pill_key = str(item.get("status_key") or "watching")
            target = str(item.get("target") or "")
            title = str(item.get("title") or "")
            date_txt = str(item.get("date") or "")
            impact_txt = str(item.get("impact") or "")
            fix_rows.append(
                f'<tr data-fix-target="{_e(target)}" data-fix-status="{_e(pill_lbl)}">'
                f'<td class="mono">{_e(date_txt)}</td>'
                f'<td><strong>{_e(target)}</strong><div class="card-hint">{_e(title)}</div></td>'
                f'<td class="mono">{_e(impact_txt)}</td>'
                f'<td><span class="history-pill history-pill-{_e(pill_key)}">{_e(pill_lbl)}</span></td>'
                '</tr>'
            )
        fixes_body = (
            '<div class="chart-card">'
            '<div class="table-scroll">'
            '<table class="skill-table history-fixes-table">'
            '<thead><tr><th>Date</th><th>Fix</th><th>Before &rarr; After</th><th>Result</th></tr></thead>'
            f'<tbody>{"".join(fix_rows)}</tbody>'
            '</table></div></div>'
        )
    else:
        fixes_body = (
            '<div class="chart-card history-empty-card">'
            '<p class="card-hint">No skill, hook, or rule fixes have been tracked across checkpoints yet.</p>'
            '</div>'
        )

    skipped = safe_int(history.get("collapsed_noop_runs"), 0)
    footer_html = (
        f'<p class="history-footer" data-skipped-runs="{skipped}">'
        f'{skipped:,} unchanged {"run" if skipped == 1 else "runs"} skipped from this timeline.</p>'
        if skipped > 0
        else ""
    )

    return (
        '<div id="panel-history" class="history-panel" role="tabpanel" '
        'aria-labelledby="tab-history" data-view-panel="history" hidden>\n'
        '  <section class="history-section" id="history-start-now">\n'
        '    <h2 id="heading-history-start-now">Where You Started vs. Where You Are Now</h2>\n'
        f'    <p class="section-intro">Comparing your earliest checkpoint on {_e(since_txt)} '
        f'to your latest run on {_e(latest_txt)} across {cp_n:,} checkpoints.</p>\n'
        f'    {journey_cards}\n'
        '  </section>\n'
        '  <section class="history-section" id="history-mistakes">\n'
        '    <h2 id="heading-history-mistakes">Are Agents Making Fewer Mistakes Over Time?</h2>\n'
        '    <p class="section-intro">Tracking tool errors per chat and how often you had to redirect an agent mid-task.</p>\n'
        f'    <div class="history-charts-grid">{err_chart}{red_chart}</div>\n'
        '  </section>\n'
        '  <section class="history-section" id="history-pr-bugs">\n'
        '    <h2 id="heading-history-pr-bugs">Are Fewer Serious Bugs Slipping Into PR Reviews?</h2>\n'
        f'    <p class="section-intro">{_e(pr_section_intro)}</p>\n'
        f'    {pr_bugs_html}\n'
        '  </section>\n'
        '  <section class="history-section" id="history-fixes">\n'
        '    <h2 id="heading-history-fixes">Fixes You Made &amp; Whether They Actually Helped</h2>\n'
        '    <p class="section-intro">Changes you made to skills, hooks, or rules and how the numbers moved afterward.</p>\n'
        f'    {fixes_body}\n'
        f'    {footer_html}\n'
        '  </section>\n'
        '</div>'
    )
