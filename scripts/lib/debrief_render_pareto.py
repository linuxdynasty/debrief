#!/usr/bin/env python3
"""Offline inline-SVG plots and HTML card renderer for /debrief Pareto & observational scatter."""
import html
import math

from debrief_common import safe_float


def _e(val):
    return html.escape(str(val if val is not None else ""), quote=True)


def _fmt_ov_tick(val):
    if val <= 0:
        return "0"
    if val >= 1_000_000:
        return f"{val / 1e6:.2f}M".rstrip("0").rstrip(".")
    if val >= 1_000:
        return f"{val / 1e3:.0f}k"
    return f"{int(round(val))}"


def _place_labels(svg, label_order, pad_l, pad_r, pad_t, pad_b, w, h):
    """Place collision-free text labels around scatter dots."""
    boxes = []
    for p, cx, cy, rad, col_cls, wt, prefix in label_order:
        raw_name = str(p["skill"])
        short_name = (raw_name[:23] + "…") if len(raw_name) > 24 else raw_name
        lbl = prefix + short_name
        tw, th = max(44.0, len(lbl) * 7.4 + 8.0), 16.0
        for lx, ly, anc in (
            (cx + rad + 6, cy + 4.0, "start"), (cx - rad - 6, cy + 4.0, "end"),
            (cx + rad + 5, cy - rad - 3, "start"), (cx - rad - 5, cy - rad - 3, "end"),
            (cx + rad + 5, cy + rad + 11, "start"), (cx - rad - 5, cy + rad + 11, "end"),
            (cx, cy - rad - 5, "middle"), (cx, cy + rad + 13, "middle"),
        ):
            x0 = lx if anc == "start" else (lx - tw if anc == "end" else lx - tw / 2.0)
            x1, y0, y1 = x0 + tw, ly - th + 2.0, ly + 2.0
            if x0 < pad_l + 3 or x1 > w - pad_r - 3 or y0 < pad_t + 16 or y1 > h - pad_b - 3:
                continue
            cand_box = (x0 - 2, y0 - 2, x1 + 2, y1 + 2)
            if any(not (cand_box[2] < b[0] or cand_box[0] > b[2] or cand_box[3] < b[1] or cand_box[1] > b[3]) for b in boxes):
                continue
            boxes.append(cand_box)
            cls_attr = f"plot-label {col_cls}".strip()
            svg.append(
                f'<text x="{lx:.1f}" y="{ly:.1f}" text-anchor="{anc}" class="{cls_attr}" '
                f'font-size="13" font-weight="{wt}" stroke="var(--surface)" stroke-width="3" '
                f'paint-order="stroke">{_e(lbl)}</text>'
            )
            break


def _render_portfolio_svg(front):
    """Render readable offline inline SVG scatter plot (overhead/load vs effectiveness) for controlled evals."""
    pts = list(front.get("frontier") or []) + list(front.get("dominated") or [])
    if not pts:
        return ""
    w, h, pad_l, pad_r, pad_t, pad_b = 820.0, 340.0, 62.0, 28.0, 26.0, 48.0
    x_inset = 18.0
    pw, ph = w - pad_l - pad_r, h - pad_t - pad_b
    max_ov = max(max((p["overhead_per_load"] for p in pts), default=1.0) * 1.12, 1000.0)
    min_eff = max(0.0, min((p["effectiveness"] for p in pts), default=0.0) - 0.08)
    max_eff = min(1.0, max((p["effectiveness"] for p in pts), default=1.0) + 0.06)
    eff_span = max(max_eff - min_eff, 0.1)
    max_loads = max((p["loads"] for p in pts), default=1) or 1
    sx = lambda ov: pad_l + x_inset + (ov / max_ov) * max(pw - x_inset, 1.0)
    sy = lambda ef: pad_t + (1.0 - (ef - min_eff) / eff_span) * ph

    svg = [
        f'<svg viewBox="0 0 {int(w)} {int(h)}" width="{int(w)}" height="{int(h)}" '
        f'role="img" aria-label="Skill Portfolio Pareto Frontier" class="plot-frame" '
        f'style="width:100%;max-width:{int(w)}px;height:auto;display:block">'
    ]
    for step in (0.0, 0.25, 0.5, 0.75, 1.0):
        gy, val = pad_t + (1.0 - step) * ph, min_eff + step * eff_span
        gx, ov_val = pad_l + x_inset + step * max(pw - x_inset, 1.0), step * max_ov
        svg.append(f'<line x1="{pad_l:.1f}" y1="{gy:.1f}" x2="{w - pad_r:.1f}" y2="{gy:.1f}" class="plot-grid" stroke-width="1"/>')
        svg.append(f'<text x="{pad_l - 8:.1f}" y="{gy + 3.5:.1f}" text-anchor="end" class="plot-tick" font-size="13">{val:.2f}</text>')
        svg.append(f'<line x1="{gx:.1f}" y1="{pad_t:.1f}" x2="{gx:.1f}" y2="{h - pad_b:.1f}" class="plot-grid" stroke-width="1"/>')
        svg.append(f'<text x="{gx:.1f}" y="{h - pad_b + 16:.1f}" text-anchor="middle" class="plot-tick" font-size="13">{_e(_fmt_ov_tick(ov_val))}</text>')

    svg.append(f'<line x1="{pad_l:.1f}" y1="{pad_t:.1f}" x2="{pad_l:.1f}" y2="{h - pad_b:.1f}" class="plot-axis" stroke-width="1.3"/>')
    svg.append(f'<line x1="{pad_l:.1f}" y1="{h - pad_b:.1f}" x2="{w - pad_r:.1f}" y2="{h - pad_b:.1f}" class="plot-axis" stroke-width="1.3"/>')
    svg.append(f'<text x="{pad_l + pw / 2:.1f}" y="{h - 8:.1f}" text-anchor="middle" class="plot-label" font-size="13" font-weight="600">Overhead Tokens / Load (Lower is Better &larr;)</text>')
    svg.append(f'<text x="16" y="{pad_t + ph / 2:.1f}" text-anchor="middle" class="plot-label" font-size="13" font-weight="600" transform="rotate(-90 16 {pad_t + ph / 2:.1f})">Effectiveness (&uarr;)</text>')
    svg.append(f'<text x="{pad_l + x_inset:.1f}" y="{pad_t + 14:.1f}" class="plot-ideal" font-size="13" font-weight="600">&#9733; Ideal zone (high eff, low overhead)</text>')

    f_pts = sorted(front.get("frontier") or [], key=lambda p: (p["overhead_per_load"], -p["effectiveness"]))
    if len(f_pts) >= 2:
        poly = " ".join(f"{sx(p['overhead_per_load']):.1f},{sy(p['effectiveness']):.1f}" for p in f_pts)
        svg.append(f'<polyline points="{poly}" fill="none" class="series-current-line" stroke-width="2.2" stroke-dasharray="6,4"/>')

    ordered = sorted(pts, key=lambda p: (1 if p.get("pareto_status") == "frontier" else 0, 1 if p.get("is_knee") else 0, p["loads"]))
    placed = []
    for p in ordered:
        cx, cy = sx(p["overhead_per_load"]), sy(p["effectiveness"])
        rad = 5.0 + 6.5 * math.sqrt(p["loads"] / float(max_loads))
        is_front, is_knee = p.get("pareto_status") == "frontier", bool(p.get("is_knee"))
        dot_cls = "dot-knee" if is_knee else ("dot-frontier" if is_front else "dot-dominated")
        tip = f"{p['skill']} ({p['pareto_status']}{' / KNEE' if is_knee else ''}): eff={p['effectiveness']:.2f}, overhead={p['overhead_per_load']/1e6:.2f}M/load, friction={p['friction_per_load']:.2f}, loads={p['loads']}"
        if p.get("dominated_by"):
            tip += f" | dominated by: {', '.join(p['dominated_by'][:5])}"
        svg.append(f'<circle cx="{cx:.1f}" cy="{cy:.1f}" r="{rad:.1f}" class="{dot_cls} dot-ring" fill-opacity="0.82" stroke-width="1.6"><title>{_e(tip)}</title></circle>')
        col = "is-knee" if is_knee else ("is-front" if is_front else "is-dominated")
        wt = "700" if (is_front or is_knee) else "500"
        prio = 0 if is_knee else (1 if is_front else 2)
        placed.append((prio, -(p["loads"] + (1000 if p["overhead_per_load"] > max_ov * 0.6 else 0)), p, cx, cy, rad, col, wt, "★ " if is_knee else ""))

    placed.sort(key=lambda t: (t[0], t[1]))
    _place_labels(svg, [t[2:] for t in placed], pad_l, pad_r, pad_t, pad_b, w, h)
    svg.append("</svg>")
    return "".join(svg)


def _render_observational_svg(obs_pts):
    """Render neutral offline SVG scatter (overhead/load vs friction/load) for live observational skills."""
    if not obs_pts:
        return ""
    w, h, pad_l, pad_r, pad_t, pad_b = 820.0, 320.0, 62.0, 28.0, 26.0, 48.0
    x_inset, y_inset = 18.0, 12.0
    pw, ph = w - pad_l - pad_r, h - pad_t - pad_b
    max_ov = max(max((p["overhead_per_load"] for p in obs_pts), default=1.0) * 1.12, 1000.0)
    max_fr = max(max((p["friction_per_load"] for p in obs_pts), default=0.5) * 1.15, 0.5)
    max_loads = max((p["loads"] for p in obs_pts), default=1) or 1
    sx = lambda ov: pad_l + x_inset + (ov / max_ov) * max(pw - x_inset, 1.0)
    sy = lambda fr: (h - pad_b - y_inset) - (fr / max_fr) * max(ph - y_inset, 1.0)

    svg = [
        f'<svg viewBox="0 0 {int(w)} {int(h)}" width="{int(w)}" height="{int(h)}" '
        f'role="img" aria-label="Observational Cost vs. Friction Scatter" class="plot-frame" '
        f'style="width:100%;max-width:{int(w)}px;height:auto;display:block">'
    ]
    for step in (0.0, 0.25, 0.5, 0.75, 1.0):
        gy, fr_val = (h - pad_b - y_inset) - step * max(ph - y_inset, 1.0), step * max_fr
        gx, ov_val = pad_l + x_inset + step * max(pw - x_inset, 1.0), step * max_ov
        svg.append(f'<line x1="{pad_l:.1f}" y1="{gy:.1f}" x2="{w - pad_r:.1f}" y2="{gy:.1f}" class="plot-grid" stroke-width="1"/>')
        svg.append(f'<text x="{pad_l - 8:.1f}" y="{gy + 3.5:.1f}" text-anchor="end" class="plot-tick" font-size="13">{fr_val:.2f}</text>')
        svg.append(f'<line x1="{gx:.1f}" y1="{pad_t:.1f}" x2="{gx:.1f}" y2="{h - pad_b:.1f}" class="plot-grid" stroke-width="1"/>')
        svg.append(f'<text x="{gx:.1f}" y="{h - pad_b + 16:.1f}" text-anchor="middle" class="plot-tick" font-size="13">{_e(_fmt_ov_tick(ov_val))}</text>')

    svg.append(f'<line x1="{pad_l:.1f}" y1="{pad_t:.1f}" x2="{pad_l:.1f}" y2="{h - pad_b:.1f}" class="plot-axis" stroke-width="1.3"/>')
    svg.append(f'<line x1="{pad_l:.1f}" y1="{h - pad_b:.1f}" x2="{w - pad_r:.1f}" y2="{h - pad_b:.1f}" class="plot-axis" stroke-width="1.3"/>')
    svg.append(f'<text x="{pad_l + pw / 2:.1f}" y="{h - 8:.1f}" text-anchor="middle" class="plot-label" font-size="13" font-weight="600">Overhead Tokens / Load (Lower is Better &larr;)</text>')
    svg.append(f'<text x="16" y="{pad_t + ph / 2:.1f}" text-anchor="middle" class="plot-label" font-size="13" font-weight="600" transform="rotate(-90 16 {pad_t + ph / 2:.1f})">Friction / Load (Lower is Better &darr;)</text>')
    svg.append(f'<text x="{pad_l + x_inset:.1f}" y="{pad_t + 14:.1f}" class="plot-muted" font-size="12">Observational live runs (not Pareto-ranked; dot size = usage)</text>')

    placed = []
    for p in sorted(obs_pts, key=lambda r: (r["loads"], r["skill"])):
        cx, cy = sx(p["overhead_per_load"]), sy(p["friction_per_load"])
        rad = 5.0 + 6.5 * math.sqrt(p["loads"] / float(max_loads))
        tip = (
            f"{p['skill']} (observational): overhead={_fmt_ov_tick(p['overhead_per_load'])}/load, "
            f"friction={p['friction_per_load']:.2f} "
            f"(err={p['error_rate_per_session']:.2f}, redir={p['redirect_rate_per_load']:.2f}, "
            f"forced={round(p['forced_rate'] * 100)}%), loads={p['loads']}"
        )
        svg.append(f'<circle cx="{cx:.1f}" cy="{cy:.1f}" r="{rad:.1f}" class="dot-current dot-ring" fill-opacity="0.78" stroke-width="1.6"><title>{_e(tip)}</title></circle>')
        placed.append((-(p["loads"] + (1000 if p["overhead_per_load"] > max_ov * 0.6 else 0)), p, cx, cy, rad, "", "600", ""))

    placed.sort(key=lambda t: t[0])
    _place_labels(svg, [t[1:] for t in placed], pad_l, pad_r, pad_t, pad_b, w, h)
    svg.append("</svg>")
    return "".join(svg)


def _front_group_label(front):
    q_labels = {
        "eval_win_rate": "Replay evals",
        "trigger_f1": "Trigger evals",
        "eval": "Replay evals",
        "operational": "Live runs",
    }
    q_src = str(front.get("quality_source") or "")
    stratum = str(front.get("stratum") or "")
    q_lbl = q_labels.get(q_src, q_src.replace("_", " ").capitalize() or "Controlled evals")
    if not stratum or stratum == q_src:
        return q_lbl
    return f"{stratum.replace('_', ' ').capitalize()} ({q_lbl.lower()})"


def _zero_overhead_note(pts):
    if pts and all(safe_float(p.get("overhead_per_load"), 0.0) <= 0.0 for p in pts):
        return (
            '<div class="chart-foot">Overhead is 0 because no matching <code>SKILL.md</code> sizes were available; '
            'skills stack on x = 0 (pass <code>--skills-dir</code> pointing to matching skill folders to plot context overhead).</div>'
        )
    return ""


def _render_observational_section(obs_scatter, standalone):
    svg_html = _render_observational_svg(obs_scatter)
    zero_note = _zero_overhead_note(obs_scatter)
    rows = []
    for p in obs_scatter[:15]:
        forced_pct = f"{round(safe_float(p.get('forced_rate'), 0.0) * 100)}%"
        rows.append(
            f'<tr><td><strong>{_e(p["skill"])}</strong></td>'
            f'<td class="num mono">{int(p["loads"]):,}</td>'
            f'<td class="num mono">{_e(_fmt_ov_tick(p["overhead_per_load"]))}</td>'
            f'<td class="num mono">{p["friction_per_load"]:.2f}</td>'
            f'<td class="num mono">{p["error_rate_per_session"]:.2f}</td>'
            f'<td class="num mono">{p["redirect_rate_per_load"]:.2f}</td>'
            f'<td class="num mono">{_e(forced_pct)}</td></tr>'
        )
    more_note = (
        f'<div class="chart-foot">Showing top 15 of {len(obs_scatter)} observational skills by usage. Hover any dot for details.</div>'
        if len(obs_scatter) > 15 else ""
    )
    heading = "" if standalone else '<h4>Observational Cost vs. Friction Scatter (Live Runs)</h4>'
    disclaimer = (
        '<div class="notice notice-warn">'
        '<strong>Observational live data — confounded by task complexity:</strong> '
        'These skills lack controlled A/B replay or trigger evals. Harder workflows naturally produce higher error and redirect rates, '
        'so live runs are shown as a descriptive Cost vs. Friction scatter only — not a controlled Pareto comparison, and no skill here is marked as dominated.'
        '</div>'
    )
    table = (
        '<div class="table-scroll"><table class="skill-table">'
        '<thead><tr><th>Skill</th><th class="num">Loads</th><th class="num">Overhead / Load</th>'
        '<th class="num">Friction / Load</th><th class="num">Errors / Sess</th>'
        '<th class="num">Redirects / Load</th><th class="num">Forced</th></tr></thead>'
        f'<tbody>{"".join(rows)}</tbody></table></div>{more_note}'
    )
    return f'{heading}{disclaimer}<div class="plot-scroll">{svg_html}</div>{zero_note}{table}'


def render_pareto_card(agg):
    """Render controlled-eval Pareto Front and/or Observational Cost vs. Friction Scatter HTML card."""
    pareto = agg.get("pareto")
    if not isinstance(pareto, dict):
        return ""
    p_fronts = pareto.get("portfolio_fronts") or []
    v_fronts = pareto.get("version_fronts") or []
    regs = pareto.get("head_regressions") or []
    obs_scatter = pareto.get("observational_scatter") or []
    if not p_fronts and not v_fronts and not obs_scatter:
        return ""

    has_controlled = bool(p_fronts or v_fronts)
    parts = []
    if has_controlled:
        parts.append(
            '<div class="card-hint" style="margin-bottom:10px">'
            'Plots controlled-eval skills across <strong>quality</strong>, <strong>context tokens burned</strong>, and <strong>friction</strong> (errors, redirects, nudges, or latency) with noise-band margins. '
            'The <strong>Pareto frontier</strong> (green line) marks your best trade-off skills — no peer matches them on every metric while beating them above noise on at least one. '
            'Red dots are outperformed by a peer and worth trimming or tuning; when a HEAD regression is flagged below, revert or fix that commit.'
            '</div>'
        )
    if regs:
        reg_li = "".join(
            f'<li><strong>{_e(r["skill"])} ({_e(r["harness"])})</strong>: latest commit <code>{_e(r["head_sha"])}</code> '
            f'performed no better on the metrics recorded for both commits — and worse on at least one — than earlier commit(s) <code>{_e(", ".join(r["dominated_by"]))}</code> — revert or fix before keeping this edit.</li>'
            for r in regs
        )
        parts.append(
            '<div class="notice notice-bad">'
            f'<strong>Pareto HEAD Regression Alert ({len(regs)}):</strong><ul>{reg_li}</ul></div>'
        )

    if p_fronts:
        primary = max(p_fronts, key=lambda f: f.get("skills_count", 0))
        svg_html = _render_portfolio_svg(primary)
        all_dom = []
        for f in p_fronts:
            for d in f.get("dominated") or []:
                all_dom.append((f, d))
        all_dom.sort(key=lambda t: (-t[1].get("loads", 0), -t[1].get("overhead_per_load", 0.0)))
        dom_rows = []
        for f, d in all_dom[:10]:
            peers = list(d.get("dominated_by") or [])
            shown = ", ".join(peers[:3]) + (f" (+{len(peers) - 3} more)" if len(peers) > 3 else "")
            dom_rows.append(
                f'<tr><td><strong>{_e(d["skill"])}</strong></td>'
                f'<td class="card-hint">{_e(_front_group_label(f))}</td>'
                f'<td class="num mono">{d["effectiveness"]:.2f}</td>'
                f'<td class="num mono">{_e(_fmt_ov_tick(d["overhead_per_load"]))}</td>'
                f'<td class="num mono">{d["friction_per_load"]:.2f}</td>'
                f'<td class="delta-down" title="{_e(", ".join(peers))}">{_e(shown)}</td></tr>'
            )
        more_note = (
            f'<div class="chart-foot">Showing top 10 of {len(all_dom)} outperformed skills by usage. Hover any dot or row for the full peer list.</div>'
            if len(all_dom) > 10 else ""
        )
        all_pts = list(primary.get("frontier") or []) + list(primary.get("dominated") or [])
        zero_ov_note = _zero_overhead_note(all_pts)
        dom_html = (
            '<div class="table-scroll"><table class="skill-table">'
            '<thead><tr><th>Skill to Tune</th><th>Group</th><th class="num">Effectiveness</th><th class="num">Overhead / Load</th><th class="num">Friction / Load</th><th>Outperformed By</th></tr></thead>'
            f'<tbody>{"".join(dom_rows)}</tbody></table></div>{more_note}'
        ) if dom_rows else '<div class="card-hint">Every evaluated skill in this group is on the frontier (none outperformed above noise by a peer).</div>'
        hv_txt = f"{primary['hypervolume']:.3f}" if primary.get("hypervolume") is not None else "n/a"
        parts.append(
            f'<div class="card-hint">'
            f'Group: <strong>{_e(_front_group_label(primary))}</strong> &middot; '
            f'Best balance: <strong>{_e(primary.get("knee_skill") or "n/a")}</strong> &middot; Coverage score: <code>{_e(hv_txt)}</code> '
            f'&nbsp;|&nbsp; <span class="legend-key is-front">&#9679; Top performer</span> &nbsp;<span class="legend-key is-knee">&#9733; Best balance</span> &nbsp;<span class="legend-key is-dominated">&#9679; Outperformed</span> '
            f'&nbsp;&middot;&nbsp; Dot size = usage &middot; Hover any dot for details</div>'
            '<details class="note"><summary>How to read</summary><p>'
            'Compares evaluated skills on controlled effectiveness (higher is better) vs. context tokens spent per load (lower is better). '
            '<strong>Top performers</strong> are not beaten above noise by any peer; <strong>Best balance</strong> (star) is the strongest overall trade-off; '
            '<strong>Outperformed</strong> skills are no better on effectiveness, overhead, or friction — and worse beyond noise margins on at least one — than another skill in the same eval group.'
            '</p></details>'
            f'<div class="plot-scroll">{svg_html}</div>{zero_ov_note}'
            f'<div>{dom_html}</div>'
        )

    if v_fronts:
        v_rows = []
        for vf in v_fronts:
            f_shas = ", ".join(f"{x['sha']}{'*' if x.get('is_knee') else ''}" for x in vf["frontier"])
            d_shas = ", ".join(x["sha"] for x in vf["dominated"]) or "none"
            st = '<span class="delta-down">HEAD REGRESSED</span>' if vf["head_regressed"] else '<span class="delta-up">HEAD ON FRONTIER</span>'
            hv_s = f"{vf['hypervolume']:.3f}" if vf.get("hypervolume") is not None else "n/a"
            v_rows.append(
                f'<tr><td><strong>{_e(vf["skill"])}</strong> ({_e(vf["harness"])})</td>'
                f'<td>{st}</td><td><code>{_e(f_shas)}</code></td><td><code>{_e(d_shas)}</code></td><td class="mono">{_e(hv_s)}</td></tr>'
            )
        parts.append(
            '<h4>Per-Skill Git Version History (* = Best Balance)</h4>'
            '<div class="card-hint" style="margin-bottom:6px">Compares your latest skill commit (<code>HEAD</code>) against earlier commits on quality, token cost, error friction, and latency.</div>'
            '<table class="skill-table">'
            '<thead><tr><th>Skill (Harness)</th><th>Latest Commit (HEAD)</th><th>Best Commits</th><th>Outperformed Commits</th><th>Score (HV)</th></tr></thead>'
            f'<tbody>{"".join(v_rows)}</tbody></table>'
        )

    if obs_scatter:
        parts.append(_render_observational_section(obs_scatter, standalone=not has_controlled))

    title = (
        "Multi-Objective Pareto Front (Quality vs. Overhead vs. Friction)"
        if has_controlled
        else "Observational Cost vs. Friction Scatter"
    )
    return (
        '<div class="chart-card" id="section-pareto">'
        f'<div class="chart-title">{title}</div>'
        + "".join(parts)
        + "</div>"
    )
