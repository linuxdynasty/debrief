#!/usr/bin/env python3
"""Offline inline-SVG 6-axis Trajectory Radar chart for /debrief (standalone + diff overlay)."""
import math

from debrief_common import safe_float, safe_int
from debrief_format import extract_cache_pct, html_escape as _e

RADAR_AXES = (
    ("quality", "Outcome Quality", "Live workspace goal achievement from reviewed sessions (higher = better)"),
    ("trigger", "Trigger Precision", "Load-weighted unnudged self-load rate from live hooks (higher = better)"),
    ("reliability", "Reliability", "1 / (1 + errors/session / 2.0) (higher = fewer errors)"),
    ("alignment", "Goal Alignment", "1 / (1 + goal-redirects/session) (higher = less steering)"),
    ("efficiency", "Token Efficiency", "Load-weighted 1 / (1 + overhead/load / 5M) (higher = leaner skills)"),
    ("cache", "Cache Efficiency", "Weighted prompt cache hit rate (higher = better reuse)"),
)


def _clamp01(val):
    return round(max(0.0, min(1.0, float(val))), 4)


def _mean_score(scores):
    """Order-invariant arithmetic mean of non-None normalized axis scores in [0, 1]."""
    vals = [float(s) for s in scores if s is not None]
    if not vals:
        return None
    return round(sum(vals) / len(vals), 4)


def compute_radar_profile(agg):
    """Compute normalized [0, 1] 6-axis live operational profile (higher = better).

    Eval benchmarks (``eval_win_rate``, ``trigger_f1``) are exposed separately under
    ``eval_axes`` / ``eval_radar`` and never silently replace live operational axes.
    """
    meta = agg.get("meta") or {}
    charts = agg.get("charts") or {}
    by_h = agg.get("by_harness") or {}
    skills = agg.get("skill_table") or []
    trig = agg.get("trigger_evals") or {}

    total_sess = sum(safe_int(v.get("sessions"), 0) for v in by_h.values())
    top_sess = max(1, safe_int(meta.get("top_level_sessions"), 0))
    total_errs = sum(safe_int(v.get("errors"), 0) for v in by_h.values())

    axes = {}

    # 1. Quality: strictly live workspace facet outcomes (never swapped with eval_win_rate).
    outcomes = charts.get("outcomes") or {}
    tot_out = sum(safe_int(v, 0) for v in outcomes.values())
    if tot_out > 0:
        ach = (
            safe_int(outcomes.get("fully_achieved"), 0)
            + 0.7 * safe_int(outcomes.get("mostly_achieved"), 0)
            + 0.3 * safe_int(outcomes.get("partially_achieved"), 0)
        )
        rate = ach / tot_out
        axes["quality"] = {
            "score": _clamp01(rate),
            "raw": f"{rate * 100:.1f}% weighted outcome score ({tot_out:,} reviewed)",
            "source": "facets",
        }
    else:
        axes["quality"] = {"score": None, "raw": "n/a", "source": None}

    # 2. Trigger Precision: live hook-load-weighted unnudged rate (never swapped with trigger_f1).
    forced_num = 0.0
    forced_den = 0
    forced_skills = 0
    for r in skills:
        hl = safe_int(r.get("hook_loads"), 0)
        fp = r.get("forced_pct")
        if hl >= 1 and fp is not None:
            fp_f = safe_float(fp, -1.0)
            if 0.0 <= fp_f <= 100.0:
                forced_num += hl * fp_f
                forced_den += hl
                forced_skills += 1
    if forced_den > 0:
        weighted_forced = forced_num / float(forced_den)
        unforced = 1.0 - weighted_forced / 100.0
        axes["trigger"] = {
            "score": _clamp01(unforced),
            "raw": f"{unforced * 100:.1f}% unnudged ({forced_den:,} loads across {forced_skills} skills)",
            "source": "hook_forced",
        }
    else:
        axes["trigger"] = {"score": None, "raw": "n/a", "source": None}

    # 3. Reliability: 1 / (1 + errors_per_session / 2.0) — smooth, never saturates flat.
    if total_sess > 0:
        eps = total_errs / float(total_sess)
        axes["reliability"] = {
            "score": _clamp01(1.0 / (1.0 + eps / 2.0)),
            "raw": f"{eps:.2f} errors/session ({total_errs:,} / {total_sess:,})",
            "source": "transcripts",
        }
    else:
        axes["reliability"] = {"score": None, "raw": "n/a", "source": None}

    # 4. Goal Alignment: 1 / (1 + redirects_per_session).
    redirs = safe_int((charts.get("interjection_reasons") or {}).get("redirect_goal"), 0)
    if safe_int(meta.get("top_level_sessions"), 0) > 0:
        rr = redirs / float(top_sess)
        axes["alignment"] = {
            "score": _clamp01(1.0 / (1.0 + rr)),
            "raw": f"{rr:.2f} redirects/session ({redirs:,} / {top_sess:,})",
            "source": "interjections",
        }
    else:
        axes["alignment"] = {"score": None, "raw": "n/a", "source": None}

    # 5. Token Efficiency: load-weighted overhead per load (sum(tax) / sum(mined_loads)).
    ov_tax_sum = 0.0
    ov_loads_sum = 0
    ov_skills = 0
    for r in skills:
        loads = safe_int(r.get("mined_loads"), 0)
        tax = safe_float(r.get("estimated_context_tax_tokens"), 0.0)
        if loads > 0 and tax > 0:
            ov_tax_sum += tax
            ov_loads_sum += loads
            ov_skills += 1
    if ov_loads_sum > 0:
        avg_ov = ov_tax_sum / float(ov_loads_sum)
        axes["efficiency"] = {
            "score": _clamp01(1.0 / (1.0 + avg_ov / 5_000_000.0)),
            "raw": f"{avg_ov / 1e6:.2f}M overhead/load ({ov_loads_sum:,} loads across {ov_skills} skills)",
            "source": "skill_costs",
        }
    else:
        axes["efficiency"] = {"score": None, "raw": "n/a", "source": None}

    # 6. Cache Efficiency: weighted prompt cache hit % from cache_by_harness or skill_costs totals.
    ch = extract_cache_pct(agg)
    if ch is not None:
        axes["cache"] = {"score": _clamp01(ch), "raw": f"{ch * 100:.1f}% cache hit", "source": "cache_by_harness"}
    else:
        axes["cache"] = {"score": None, "raw": "n/a", "source": None}

    # Separate eval benchmarks (never replace live operational axes).
    eval_axes = {}
    eval_wrs = [safe_float(r.get("eval_win_rate"), -1.0) for r in skills if r.get("eval_win_rate") is not None]
    eval_wrs = [w for w in eval_wrs if 0.0 <= w <= 1.0]
    if eval_wrs:
        avg_wr = sum(eval_wrs) / len(eval_wrs)
        eval_axes["eval_win_rate"] = {
            "score": _clamp01(avg_wr),
            "raw": f"{avg_wr * 100:.1f}% eval win rate ({len(eval_wrs)} skills)",
            "source": "eval_win_rate",
        }
    f1s = []
    for per_dec in (trig.get("per_skill") or {}).values():
        if isinstance(per_dec, dict):
            for rec in per_dec.values():
                if isinstance(rec, dict) and rec.get("f1") is not None:
                    f1_val = safe_float(rec.get("f1"), -1.0)
                    if 0.0 <= f1_val <= 1.0:
                        f1s.append(f1_val)
    if not f1s:
        f1s = [safe_float(r.get("trigger_f1"), -1.0) for r in skills if r.get("trigger_f1") is not None]
        f1s = [f for f in f1s if 0.0 <= f <= 1.0]
    if f1s:
        mf1 = sum(f1s) / len(f1s)
        eval_axes["trigger_f1"] = {
            "score": _clamp01(mf1),
            "raw": f"F1 {mf1:.3f} ({len(f1s)} skill-deciders)",
            "source": "trigger_evals",
        }

    mean_score = _mean_score([axes[k]["score"] for k, _, _ in RADAR_AXES])
    profile = {
        "axes": axes,
        "order": [k for k, _, _ in RADAR_AXES],
        "mean_score": mean_score,
        "mean_score_pct": round(mean_score * 100.0, 1) if mean_score is not None else None,
    }
    if eval_axes:
        profile["eval_axes"] = eval_axes
        profile["eval_radar"] = {"axes": eval_axes, "order": list(eval_axes.keys())}
    return profile


def compare_radar_profiles(prev_profile, curr_profile):
    """Compare previous vs current 6-axis radar profiles using order-invariant shared-axis mean score."""
    p_axes = (prev_profile or {}).get("axes") or {}
    c_axes = (curr_profile or {}).get("axes") or {}
    deltas = {}
    shared_prev = []
    shared_curr = []
    improved = []
    regressed = []
    for key, label, _ in RADAR_AXES:
        pv = (p_axes.get(key) or {}).get("score")
        cv = (c_axes.get(key) or {}).get("score")
        d = round(cv - pv, 4) if (pv is not None and cv is not None) else None
        if d is None:
            direction = "n/a"
        elif d >= 0.02:
            direction = "improved"
            improved.append(label)
        elif d <= -0.02:
            direction = "regressed"
            regressed.append(label)
        else:
            direction = "flat"
        deltas[key] = {
            "label": label,
            "prev": pv,
            "curr": cv,
            "delta": d,
            "direction": direction,
            "prev_raw": (p_axes.get(key) or {}).get("raw") or "n/a",
            "curr_raw": (c_axes.get(key) or {}).get("raw") or "n/a",
        }
        if pv is not None and cv is not None:
            shared_prev.append(float(pv))
            shared_curr.append(float(cv))

    m_prev = _mean_score(shared_prev)
    m_curr = _mean_score(shared_curr)
    score_delta_pct = None
    if m_prev is not None and m_curr is not None:
        if m_prev > 0:
            score_delta_pct = round(((m_curr - m_prev) / m_prev) * 100.0, 1)
        elif m_curr > 0:
            score_delta_pct = 100.0
        else:
            score_delta_pct = 0.0

    # Compare separate eval axes if present on either snapshot.
    p_eval = (prev_profile or {}).get("eval_axes") or {}
    c_eval = (curr_profile or {}).get("eval_axes") or {}
    eval_deltas = {}
    for ekey, elabel in (("eval_win_rate", "Eval Win Rate"), ("trigger_f1", "Trigger F1")):
        if ekey not in p_eval and ekey not in c_eval:
            continue
        pv = (p_eval.get(ekey) or {}).get("score")
        cv = (c_eval.get(ekey) or {}).get("score")
        d = round(cv - pv, 4) if (pv is not None and cv is not None) else None
        eval_deltas[ekey] = {
            "label": elabel,
            "prev": pv,
            "curr": cv,
            "delta": d,
            "prev_raw": (p_eval.get(ekey) or {}).get("raw") or "n/a",
            "curr_raw": (c_eval.get(ekey) or {}).get("raw") or "n/a",
        }

    out = {
        "axes": deltas,
        "shared_axes_count": len(shared_curr),
        "mean_score_prev": m_prev,
        "mean_score_curr": m_curr,
        "score_delta_pct": score_delta_pct,
        # Backward-compatible keys backed by order-invariant shared-axis mean score (not polygon area).
        "area_prev": m_prev,
        "area_curr": m_curr,
        "area_delta_pct": score_delta_pct,
        "improved_axes": improved,
        "regressed_axes": regressed,
    }
    if eval_deltas:
        out["eval_axes"] = eval_deltas
    return out


def _xy(cx, cy, radius, idx, total):
    angle = -math.pi / 2.0 + (2.0 * math.pi * idx / total)
    return cx + radius * math.cos(angle), cy + radius * math.sin(angle)


def _series_svg(pts, css_class, stroke_width, extra_attrs=""):
    """Render polygon (>=3 points) or polyline (2 points); never fabricate vertices for None axes."""
    if len(pts) >= 3:
        return f'<polygon points="{" ".join(pts)}" class="{css_class}" stroke-width="{stroke_width}"{extra_attrs}/>'
    if len(pts) == 2:
        return f'<polyline points="{" ".join(pts)}" fill="none" class="{css_class}" stroke-width="{stroke_width}"{extra_attrs}/>'
    return ""


def _fmt_signed(val, decimals=2):
    v = round(float(val), decimals) + 0.0
    if v == 0.0:
        return f"{0.0:.{decimals}f}"
    return f"{v:+.{decimals}f}"


def render_radar_card(agg):
    """Render pure offline inline-SVG Trajectory Radar card (single or overlaid diff)."""
    curr_prof = agg.get("radar_profile") or compute_radar_profile(agg)
    c_axes = curr_prof.get("axes") or {}
    diff = agg.get("diff_from_prev") or {}
    radar_diff = diff.get("radar_diff") if isinstance(diff, dict) else None
    has_diff = bool(radar_diff and isinstance(radar_diff.get("axes"), dict))

    cx, cy, max_r = 190.0, 165.0, 112.0
    n = len(RADAR_AXES)
    svg = [
        '<svg viewBox="-70 0 520 330" width="420" height="266" role="img" aria-label="Operational Trajectory Radar" style="width:100%;max-width:420px;height:auto;display:block">',
    ]

    # Concentric grid rings (25%, 50%, 75%, 100%)
    for ring in (0.25, 0.5, 0.75, 1.0):
        pts = " ".join(f"{_xy(cx, cy, max_r * ring, i, n)[0]:.1f},{_xy(cx, cy, max_r * ring, i, n)[1]:.1f}" for i in range(n))
        svg.append(f'<polygon points="{pts}" class="plot-grid" fill="none" stroke-width="1"/>')
    # Spokes + labels (dashed indicator + n/a label for axes with no data)
    for i, (key, label, hint) in enumerate(RADAR_AXES):
        cv = (c_axes.get(key) or {}).get("score")
        x2, y2 = _xy(cx, cy, max_r, i, n)
        if cv is None:
            svg.append(
                f'<line x1="{cx:.1f}" y1="{cy:.1f}" x2="{x2:.1f}" y2="{y2:.1f}" '
                f'class="plot-grid plot-grid-missing" stroke-width="1" stroke-dasharray="3,4" opacity="0.55"/>'
            )
            mx, my = _xy(cx, cy, max_r * 0.55, i, n)
            svg.append(
                f'<text x="{mx:.1f}" y="{my:.1f}" text-anchor="middle" dy="0.35em" '
                f'class="plot-muted plot-na" font-size="11" opacity="0.7">n/a</text>'
            )
        else:
            svg.append(f'<line x1="{cx:.1f}" y1="{cy:.1f}" x2="{x2:.1f}" y2="{y2:.1f}" class="plot-grid" stroke-width="1"/>')
        lx, ly = _xy(cx, cy, max_r + 20.0, i, n)
        anchor = "middle" if abs(lx - cx) < 12 else ("start" if lx > cx else "end")
        dy = "0.35em"
        svg.append(f'<text x="{lx:.1f}" y="{ly:.1f}" text-anchor="{anchor}" dy="{dy}" class="plot-label" font-size="16" font-weight="600"><title>{_e(hint)}</title>{_e(label)}</text>')

    # Previous snapshot overlay (dashed slate) — omit None axes, never plot at r=0.0
    if has_diff:
        p_pts = []
        for i, (key, _, _) in enumerate(RADAR_AXES):
            pv = (radar_diff["axes"].get(key) or {}).get("prev")
            if pv is None:
                continue
            r = max_r * float(pv)
            px, py = _xy(cx, cy, r, i, n)
            p_pts.append(f"{px:.1f},{py:.1f}")
        prev_shape = _series_svg(p_pts, "series-prev-area", "2", ' stroke-dasharray="5,4"')
        if prev_shape:
            svg.append(prev_shape)

    # Current window shape (filled teal/indigo) — omit None axes, never plot at r=0.0
    c_pts = []
    dots = []
    for i, (key, label, _) in enumerate(RADAR_AXES):
        rec = c_axes.get(key) or {}
        cv = rec.get("score")
        if cv is None:
            continue
        r = max_r * float(cv)
        px, py = _xy(cx, cy, r, i, n)
        c_pts.append(f"{px:.1f},{py:.1f}")
        tip = f"{label}: {cv:.2f} ({rec.get('raw', '')})"
        if has_diff:
            drec = radar_diff["axes"].get(key) or {}
            if drec.get("delta") is not None:
                tip += f" | prev: {drec['prev']:.2f} (delta {_fmt_signed(drec['delta'], 2)})"
        dots.append(f'<circle cx="{px:.1f}" cy="{py:.1f}" r="4.2" class="dot-current" stroke-width="1.5"><title>{_e(tip)}</title></circle>')
    curr_shape = _series_svg(c_pts, "series-current-area", "2.2")
    if curr_shape:
        svg.append(curr_shape)
    svg.extend(dots)
    svg.append("</svg>")

    # Axis scorecard table alongside the SVG
    rows = []
    for key, label, _ in RADAR_AXES:
        rec = c_axes.get(key) or {}
        cv = rec.get("score")
        c_txt = f"{cv:.2f}" if cv is not None else "n/a"
        raw_txt = rec.get("raw") or "n/a"
        delta_td = ""
        if has_diff:
            drec = radar_diff["axes"].get(key) or {}
            pv = drec.get("prev")
            dv = drec.get("delta")
            p_txt = f"{pv:.2f}" if pv is not None else "n/a"
            if dv is None:
                badge = '<span class="delta-flat">n/a</span>'
            elif dv >= 0.02:
                badge = f'<span class="delta-up">{_fmt_signed(dv, 2)} &uarr;</span>'
            elif dv <= -0.02:
                badge = f'<span class="delta-down">{_fmt_signed(dv, 2)} &darr;</span>'
            else:
                badge = f'<span class="delta-flat">{_fmt_signed(dv, 2)} &rarr;</span>'
            delta_td = f'<td class="num mono">{_e(p_txt)}</td><td class="num mono">{badge}</td>'
        rows.append(
            f'<tr><td><strong>{_e(label)}</strong></td>'
            f'<td class="num mono">{_e(c_txt)}</td>'
            f'{delta_td}'
            f'<td class="card-hint raw-signal">{_e(raw_txt)}</td></tr>'
        )

    th_diff = '<th class="num">Previous</th><th class="num">Change</th>' if has_diff else ""
    legend = (
        '<div class="card-hint">'
        '<span class="legend-swatch"></span>Current '
        '&nbsp;&nbsp;<span class="legend-swatch legend-dash"></span>Previous'
        '</div>'
    ) if has_diff else ""
    banner = ""
    delta_pct = (
        radar_diff.get("score_delta_pct")
        if has_diff and radar_diff.get("score_delta_pct") is not None
        else (radar_diff.get("area_delta_pct") if has_diff else None)
    )
    if delta_pct is not None:
        disp_pct = round(float(delta_pct), 1) + 0.0
        cls = "delta-up" if disp_pct > 0 else ("delta-down" if disp_pct < 0 else "delta-flat")
        verb = "Expanded" if disp_pct > 0 else ("Contracted" if disp_pct < 0 else "Unchanged")
        banner = f'<span class="{cls}" style="margin-left:8px">Trajectory: {verb} {_fmt_signed(disp_pct, 1)}%</span>'

    eval_html = ""
    eval_axes = curr_prof.get("eval_axes") or {}
    if eval_axes:
        eparts = []
        for ekey, elbl in (("eval_win_rate", "Eval Win Rate"), ("trigger_f1", "Trigger F1")):
            erec = eval_axes.get(ekey)
            if isinstance(erec, dict) and erec.get("score") is not None:
                eparts.append(f'{_e(elbl)}: <span class="mono">{erec["score"]:.2f}</span> ({_e(erec.get("raw") or "")})')
        if eparts:
            eval_html = (
                '<div class="card-hint" style="margin-top:8px">'
                f'<strong>Eval Benchmarks (separate from live radar):</strong> {" &middot; ".join(eparts)}'
                '</div>'
            )

    return (
        '<div class="chart-card" id="section-radar">'
        f'<div class="chart-title">Operational Trajectory Radar (Outward = Better){banner}</div>'
        f'{legend}'
        '<div class="radar-split">'
        '<div class="radar-plot">'
        f'<div class="plot-scroll">{"".join(svg)}</div></div>'
        '<div class="radar-table">'
        '<table class="skill-table">'
        f'<thead><tr><th>Dimension</th><th class="num">Current</th>{th_diff}<th>Measured From</th></tr></thead>'
        f'<tbody>{"".join(rows)}</tbody></table>'
        f'{eval_html}'
        '</div></div>'
        '<details class="note"><summary>How to read</summary><p>'
        'Each score runs from 0 to 1 (higher is better) using live operational signals: weighted outcome score from reviewed sessions, load-weighted self-load rate, low tool-error rate, low mid-task steering, load-weighted skill context cost, and prompt cache reuse. Axes without data are omitted (marked n/a) rather than plotted at 0%. Offline replay/trigger eval benchmarks are reported separately when available. Composite trajectory deltas use the order-invariant mean score over shared axes.'
        '</p></details></div>'
    )


def render_diff_accountability_card(agg):
    """Render Last Report Diff & Recommendation Accountability HTML card."""
    diff = agg.get("diff_from_prev")
    if not isinstance(diff, dict) or not diff.get("prev_snapshot_id"):
        return ""
    warn_html = ""
    if diff.get("scope_warnings"):
        items = "".join(f"<li>{_e(w)}</li>" for w in diff["scope_warnings"])
        warn_html = f'<div class="notice notice-warn"><strong>Scope mismatch note:</strong><ul>{items}</ul></div>'
    fresh_html = ""
    if diff.get("short_interval"):
        note = diff.get("freshness_note") or "Previous snapshot was recorded less than 24h ago; unchanged recommendations are marked too recent rather than carried over."
        fresh_html = f'<div class="card-hint">{_e(note)}</div>'

    pills = []
    labels = {
        "errors_per_session": "Errors/Sess",
        "hook_failed": "Hook Failures",
        "hook_timed_out": "Hook Timeouts",
        "hook_retry_loops": "Hook Retry Loops",
        "redirect_per_session": "Redirects/Sess",
        "cache_hit_pct": "Cache Hit %",
        "post_edit_verified_pct": "Checks After Edit %",
        "false_green_rate_pct": "False-Green %",
        "eval_mean_win_rate": "Eval Win Rate",
        "trigger_mean_f1": "Trigger F1",
    }
    for key, lbl in labels.items():
        kd = (diff.get("kpi_deltas") or {}).get(key) or {}
        if kd.get("delta") is None:
            continue
        is_flat = abs(round(float(kd["delta"]), 2)) == 0.0
        col = "delta-flat" if is_flat else ("delta-up" if kd.get("improved") is True else ("delta-down" if kd.get("improved") is False else "delta-flat"))
        pills.append(
            f'<div class="pill">'
            f'<div class="pill-label">{_e(lbl)}</div>'
            f'<div class="pill-value {col}">{_e(kd["prev"])} &rarr; {_e(kd["curr"])} ({_fmt_signed(kd["delta"], 2)})</div></div>'
        )
    hv = diff.get("pareto_hv") or {}
    if hv.get("delta") is not None:
        hv_r = round(float(hv["delta"]), 3)
        col = "delta-up" if hv_r > 0 else ("delta-down" if hv_r < 0 else "delta-flat")
        pills.append(
            f'<div class="pill">'
            f'<div class="pill-label">Pareto Hypervolume</div>'
            f'<div class="pill-value {col}">{hv["prev"]:.3f} &rarr; {hv["curr"]:.3f} ({_fmt_signed(hv["delta"], 3)})</div></div>'
        )
    phv = diff.get("pareto_portfolio_hv") or {}
    if phv.get("delta") is not None:
        phv_r = round(float(phv["delta"]), 3)
        col = "delta-up" if phv_r > 0 else ("delta-down" if phv_r < 0 else "delta-flat")
        pills.append(
            f'<div class="pill">'
            f'<div class="pill-label">Portfolio Eval HV</div>'
            f'<div class="pill-value {col}">{phv["prev"]:.3f} &rarr; {phv["curr"]:.3f} ({_fmt_signed(phv["delta"], 3)})</div></div>'
        )
    pills_html = f'<div class="pill-row">{"".join(pills)}</div>' if pills else ""

    badge_styles = {
        "implemented_verified": ("DONE + VERIFIED", "status-good"),
        "implemented_ineffective": ("DONE + NO EFFECT", "status-bad"),
        "implemented_pending_data": ("DONE (PENDING DATA)", "status-neutral"),
        "not_done": ("NOT DONE", "status-warn"),
        "too_recent": ("No change yet", "status-neutral"),
        "no_longer_flagged": ("No longer flagged", "status-neutral"),
        "resolved_externally": ("RESOLVED", "status-neutral"),
    }
    def _fmt_metric_move(m):
        mname = str(m.get("name") or "")
        if not mname:
            return "n/a"
        pv, cv = m.get("prev"), m.get("curr")
        if mname.startswith("review_cat_rate:"):
            cat = mname.split(":", 1)[1]
            p_s = f"{safe_float(pv, 0.0):.2f}" if pv is not None else "n/a"
            c_s = f"{safe_float(cv, 0.0):.2f}" if cv is not None else "n/a"
            return f"{cat} catches/PR: {p_s} -> {c_s}"
        if mname.startswith("review_cat:"):
            cat = mname.split(":", 1)[1]
            return f"{cat} catches: {pv} -> {cv}"
        if mname == "review_unanswered_pct":
            p_s = f"{pv}%" if pv is not None else "n/a"
            c_s = f"{cv}%" if cv is not None else "n/a"
            return f"unanswered threads: {p_s} -> {c_s}"
        if mname == "review_timing_noise_rate":
            p_s = f"{safe_float(pv, 0.0):.2f}" if pv is not None else "n/a"
            c_s = f"{safe_float(cv, 0.0):.2f}" if cv is not None else "n/a"
            return f"timing-noise P1s/PR: {p_s} -> {c_s}"
        if mname == "review_timing_noise_p1":
            return f"timing-noise P1s: {pv} -> {cv}"
        if mname == "skill_on_disk_bytes":
            def _kb(v):
                if v is None:
                    return "n/a"
                return "removed" if safe_int(v, 0) == 0 else f"{safe_float(v, 0.0) / 1024.0:.1f} KB"
            return f"on disk: {_kb(pv)} -> {_kb(cv)}"
        if mname == "post_edit_verified_pct":
            p_s = f"{safe_float(pv, 0.0):.0f}%" if pv is not None else "n/a"
            c_s = f"{safe_float(cv, 0.0):.0f}%" if cv is not None else "n/a"
            return f"checks after edit: {p_s} -> {c_s}"
        if mname.startswith("chain_sessions:"):
            return f"improvised in chats: {pv} -> {cv}"
        if mname.startswith("hook_retry_loops:"):
            return f"retry loops: {pv} -> {cv}"
        if mname == "false_green_rate_pct":
            p_s = f"{safe_float(pv, 0.0):.0f}%" if pv is not None else "n/a"
            c_s = f"{safe_float(cv, 0.0):.0f}%" if cv is not None else "n/a"
            return f"false-green chats: {p_s} -> {c_s}"
        return f"{mname}: {pv} -> {cv}"

    rows = []
    for r in diff.get("accountability") or []:
        st = r.get("status") or "not_done"
        lbl, badge_cls = badge_styles.get(st, (st.upper(), "status-neutral"))
        if st == "not_done" and safe_int(r.get("carry_over_count"), 0) > 1:
            lbl += f" (x{r['carry_over_count']})"
        m_txt = _fmt_metric_move(r.get("metric") or {})
        ev_txt = "; ".join(r.get("evidence") or []) or "no target change detected"
        loc_parts = []
        if r.get("location"):
            loc_parts.append(_e(r["location"]))
        if r.get("location_path"):
            loc_parts.append(f'<code>{_e(r["location_path"])}</code>')
        loc_html = f'<div class="card-hint">{" &middot; ".join(loc_parts)}</div>' if loc_parts else ""
        rows.append(
            f'<tr>'
            f'<td><span class="status-badge {badge_cls}">{_e(lbl)}</span></td>'
            f'<td><strong>{_e(r.get("target"))}</strong>{loc_html}<div class="card-hint">{_e(r.get("summary"))}</div></td>'
            f'<td>{_e(ev_txt)}</td>'
            f'<td class="mono">{_e(m_txt)}</td></tr>'
        )
    table_html = (
        '<table class="skill-table">'
        '<thead><tr><th>Status</th><th>Previous Recommendation</th><th>Implementation Evidence</th><th>Metric Move</th></tr></thead>'
        f'<tbody>{"".join(rows)}</tbody></table>'
    ) if rows else '<div class="card-hint">No open recommendations were tracked in the previous snapshot.</div>'

    note_html = (
        '<details class="note"><summary>How to read</summary><p>'
        'Implemented edits are checked immediately against recent post-edit sessions (no 24h wait). '
        '<strong>No change yet</strong> means no edit was detected since the last report (&lt;24h ago); '
        '<strong>No longer flagged</strong> means the prior item is no longer recommended in this report; '
        '<strong>NOT DONE</strong> means an open item stayed unchanged for 24h+.'
        '</p></details>'
    )
    return (
        '<div class="chart-card" id="section-diff">'
        f'<div class="chart-title">Diff vs Previous Report ({_e(diff.get("prev_snapshot_id"))}) &amp; Recommendation Accountability</div>'
        f'{warn_html}{fresh_html}{pills_html}{table_html}{note_html}</div>'
    )
