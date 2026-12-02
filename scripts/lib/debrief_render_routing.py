#!/usr/bin/env python3
"""HTML renderer for the Model Routing Scorecard (task_shape x model) card."""
import html
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from debrief_common import safe_float, safe_int  # noqa: E402

_SHAPE_LABELS = {
    "irreversible_side_effect": "Irreversible Side Effect",
    "debugging": "Debugging",
    "multi_file_impl": "Multi-File Impl",
    "single_file_impl": "Single-File Impl",
    "small_edit_or_format": "Small Edit / Format",
    "planning_or_review": "Planning / Review",
    "lookup_read_only": "Lookup (Read-Only)",
    "conversation_only": "Conversation Only",
}

_TIER_BADGE = {
    "frontier": "status-warn",
    "standard": "status-neutral",
    "fast": "status-good",
    "unknown": "status-neutral",
}

_ACTION_BADGE = {
    "ADD_CHECK": "status-bad",
    "ESCALATE": "status-warn",
    "DOWNGRADE": "status-good",
}


def _e(val):
    return html.escape(str(val if val is not None else ""), quote=True)


def _fmt_tokens(val):
    n = safe_float(val, 0.0)
    if n >= 1_000_000_000:
        return f"{n / 1_000_000_000:.1f}B"
    if n >= 1_000_000:
        return f"{n / 1_000_000:.1f}M"
    if n >= 1_000:
        return f"{n / 1_000:.1f}k"
    return f"{int(round(n)):,}"


def _fmt_pct(val):
    if val is None:
        return "—"
    return f"{safe_float(val, 0.0):.1f}%"


def _fmt_review_escapes(row):
    cov = str(row.get("pr_join_coverage") or "").strip().lower()
    if (
        cov == "unavailable"
        or ("escaped_p1" in row and row.get("escaped_p1") is None)
        or ("review_escapes" in row and row.get("review_escapes") is None)
    ):
        return '<span class="muted" title="No joinable branch, commit, or PR ref signals for this harness">n/a</span>'
    esc_prs = safe_int(row.get("review_escapes"), 0)
    p0 = safe_int(row.get("escaped_p0"), 0)
    p1 = safe_int(row.get("escaped_p1"), 0)
    if esc_prs == 0 and p0 == 0 and p1 == 0:
        return "0"
    if p0 > 0 and p1 > 0:
        return _e(f"{esc_prs:,} ({p0:,} P0, {p1:,} P1)")
    if p0 > 0:
        return _e(f"{esc_prs:,} ({p0:,} P0)")
    if p1 > 0 and p1 != esc_prs:
        return _e(f"{esc_prs:,} ({p1:,} P1)")
    return _e(f"{esc_prs:,}")


def _shape_label(shape):
    return _SHAPE_LABELS.get(str(shape or ""), str(shape or "unknown").replace("_", " ").title())


def render_model_routing_card(agg):
    """Render Model Routing Scorecard HTML card inside 02 Health.

    Returns ``""`` when ``agg.get("model_routing")`` has no analyzed sessions so
    older aggregates and fixtures remain clean and backward-compatible.
    """
    mr = agg.get("model_routing") if isinstance(agg, dict) else None
    if not isinstance(mr, dict):
        return ""
    sessions_n = safe_int(mr.get("sessions_analyzed"), 0)
    by_shape = mr.get("by_shape_model") or []
    if sessions_n <= 0 and not by_shape:
        return ""

    esc = mr.get("escalations") if isinstance(mr.get("escalations"), dict) else {}
    esc_rate = safe_float(esc.get("escalation_rate_pct"), 0.0)
    esc_sess = safe_int(esc.get("sessions_with_escalation"), 0)
    esc_up = safe_int(esc.get("up_count"), 0)
    esc_down = safe_int(esc.get("down_count"), 0)
    over_pct = safe_float(mr.get("overrouted_frontier_pct"), 0.0)
    unck_list = mr.get("unchecked_side_effects") or []
    unck_cnt = safe_int(mr.get("unchecked_side_effects_count"), len(unck_list))

    tiles = [
        (f"{sessions_n:,}", "Sessions Routed"),
        (f"{esc_rate:.1f}%", f"Mid-Session Escalations ({esc_sess} sess; {esc_up} up / {esc_down} down)"),
        (f"{over_pct:.1f}%", "Simple Tasks on Frontier Tier"),
        (f"{unck_cnt:,}", "Unchecked Fast-Tier Side Effects"),
    ]
    tiles_html = "".join(
        f'<div class="stat"><div class="stat-value">{_e(v)}</div>'
        f'<div class="stat-label">{_e(lbl)}</div></div>'
        for v, lbl in tiles
    )

    alert_html = ""
    if unck_cnt > 0:
        sample_items = []
        for entry in unck_list[:4]:
            if not isinstance(entry, dict):
                continue
            cmds = ", ".join(
                sorted({str(se.get("command") or se.get("kind") or "") for se in (entry.get("side_effects") or []) if isinstance(se, dict)})
            )
            sample_items.append(
                f'<li><code>{_e(entry.get("harness"))}</code> / <code>{_e(entry.get("model"))}</code> '
                f'(session <code>{_e(str(entry.get("session_id") or "")[:16])}</code>): {_e(cmds or "irreversible action")}</li>'
            )
        extra = f"<li>+{unck_cnt - len(sample_items)} more session(s)</li>" if unck_cnt > len(sample_items) else ""
        alert_html = (
            '<div class="notice notice-bad" style="margin-bottom:12px">'
            f'<strong>Safety check:</strong> {unck_cnt} fast-tier session(s) ran irreversible side effects without stronger-tier verification.'
            + (f'<ul>{"".join(sample_items)}{extra}</ul>' if sample_items else "")
            + "</div>"
        )

    recs = mr.get("recommendations") or []
    recs_html = ""
    if recs:
        rec_rows = []
        for rec in recs[:8]:
            if not isinstance(rec, dict):
                continue
            act = str(rec.get("action") or "CHECK").upper()
            cls = _ACTION_BADGE.get(act, "status-neutral")
            reason_raw = str(rec.get("reason") or "")
            reason_html = _e(reason_raw)
            if act == "ADD_CHECK":
                extras = []
                ac = rec.get("action_counts")
                if isinstance(ac, dict) and ac and "×" not in reason_raw:
                    parts = [
                        f"{_e(k)} &times;{safe_int(v, 0)}"
                        for k, v in sorted(ac.items(), key=lambda kv: (-safe_int(kv[1], 0), str(kv[0])))[:4]
                        if str(k or "").strip() and safe_int(v, 0) > 0
                    ]
                    if parts:
                        extras.append(", ".join(parts))
                ss = rec.get("sample_sessions")
                if isinstance(ss, list) and ss and "sessions:" not in reason_raw:
                    s_parts = [f"<code>{_e(str(s)[:16])}</code>" for s in ss[:3] if str(s or "").strip()]
                    if s_parts:
                        extras.append("sessions: " + ", ".join(s_parts))
                if extras:
                    reason_html += f' <span class="muted">({"; ".join(extras)})</span>'
            rec_rows.append(
                f'<tr>'
                f'<td><span class="status-badge {cls}">{_e(act)}</span></td>'
                f'<td><code>{_e(rec.get("harness"))}</code></td>'
                f'<td>{_e(_shape_label(rec.get("task_shape")))}</td>'
                f'<td><code>{_e(rec.get("model"))}</code></td>'
                f'<td class="num">{safe_int(rec.get("sessions"), 0)}</td>'
                f'<td>{reason_html}</td>'
                f'<td>{_e(rec.get("suggestion"))}</td>'
                f'</tr>'
            )
        if rec_rows:
            recs_html = (
                '<div style="font-size:13px;font-weight:600;margin:14px 0 6px">'
                'Within-Harness Routing Recommendations</div>'
                '<div class="table-scroll"><table><thead><tr>'
                '<th>Action</th><th>Harness</th><th>Task Shape</th><th>Model</th>'
                '<th class="num">Sessions</th><th>Evidence</th><th>Suggested Routing Change</th>'
                f'</tr></thead><tbody>{"".join(rec_rows)}</tbody></table></div>'
            )

    shape_rows = []
    for row in by_shape[:20]:
        if not isinstance(row, dict):
            continue
        tier = str(row.get("model_tier") or "unknown")
        tcls = _TIER_BADGE.get(tier, "status-neutral")
        err_rate_pct = round(safe_float(row.get("error_rate"), 0.0) * 100.0, 1)
        c_fails = safe_int(row.get("check_failures"), 0)
        c_loops = safe_int(row.get("check_retry_loops"), 0)
        c_runs = safe_int(row.get("check_runs"), 0)
        if c_fails > 0 and c_loops > 0:
            cf_txt = f"{c_fails:,} ({c_loops:,} loop{'s' if c_loops != 1 else ''})"
        elif c_fails > 0 and c_runs > 0:
            cf_txt = f"{c_fails:,}/{c_runs:,}"
        elif c_fails > 0:
            cf_txt = f"{c_fails:,}"
        elif c_runs > 0:
            cf_txt = f"0/{c_runs:,}"
        else:
            cf_txt = "0"
        shape_key = str(row.get("task_shape") or "")
        se_sess = safe_int(row.get("side_effect_sessions"), 0)
        se_badge = ""
        if (row.get("has_side_effects") or se_sess > 0) and shape_key != "irreversible_side_effect":
            se_title = f"{se_sess} session(s) executed irreversible side effects" if se_sess > 0 else "Includes irreversible side effects"
            se_badge = f' <span class="status-badge status-neutral" title="{_e(se_title)}">side effects</span>'
        shape_rows.append(
            f'<tr>'
            f'<td>{_e(_shape_label(shape_key))}{se_badge}</td>'
            f'<td><code>{_e(row.get("harness"))}</code></td>'
            f'<td><code>{_e(row.get("model"))}</code></td>'
            f'<td><span class="status-badge {tcls}">{_e(tier)}</span></td>'
            f'<td class="num">{safe_int(row.get("sessions"), 0):,}</td>'
            f'<td class="num">{_e(_fmt_tokens(row.get("avg_tokens")))}</td>'
            f'<td class="num">{err_rate_pct:.1f}%</td>'
            f'<td class="num">{_e(cf_txt)}</td>'
            f'<td class="num">{safe_int(row.get("escalations"), 0):,}</td>'
            f'<td class="num">{_fmt_review_escapes(row)}</td>'
            f'<td class="num">{_e(_fmt_pct(row.get("success_rate")))}</td>'
            f'</tr>'
        )
    shape_tbl = ""
    if shape_rows:
        shape_tbl = (
            '<div style="font-size:13px;font-weight:600;margin:14px 0 6px">'
            'Task Shape &times; Model Breakdown</div>'
            '<div class="table-scroll"><table><thead><tr>'
            '<th>Task Shape</th><th>Harness</th><th>Model</th><th>Tier</th>'
            '<th class="num">Sessions</th><th class="num">Avg Tokens</th>'
            '<th class="num">Tool Error Rate</th><th class="num">Check Failures</th>'
            '<th class="num">Escalations</th>'
            '<th class="num">Review Escapes</th><th class="num">Success</th>'
            f'</tr></thead><tbody>{"".join(shape_rows)}</tbody></table></div>'
        )

    role_rows = []
    for row in (mr.get("by_role_model") or [])[:12]:
        if not isinstance(row, dict):
            continue
        tier = str(row.get("model_tier") or "unknown")
        tcls = _TIER_BADGE.get(tier, "status-neutral")
        role_rows.append(
            f'<tr>'
            f'<td><code>{_e(row.get("role"))}</code></td>'
            f'<td><code>{_e(row.get("harness"))}</code></td>'
            f'<td><code>{_e(row.get("model"))}</code></td>'
            f'<td><span class="status-badge {tcls}">{_e(tier)}</span></td>'
            f'<td class="num">{safe_int(row.get("sessions"), 0):,}</td>'
            f'<td class="num">{_e(_fmt_tokens(row.get("avg_tokens")))}</td>'
            f'<td class="num">{safe_int(row.get("tool_errors"), 0):,}</td>'
            f'<td class="num">{safe_int(row.get("escalations"), 0):,}</td>'
            f'</tr>'
        )
    role_tbl = ""
    if len(role_rows) > 1 or any(
        isinstance(r, dict) and r.get("role") != "main"
        for r in (mr.get("by_role_model") or [])
    ):
        role_tbl = (
            '<div style="font-size:13px;font-weight:600;margin:14px 0 6px">'
            'Main vs Subagent Role Routing</div>'
            '<div class="table-scroll"><table><thead><tr>'
            '<th>Role</th><th>Harness</th><th>Model</th><th>Tier</th>'
            '<th class="num">Sessions</th><th class="num">Avg Tokens</th>'
            '<th class="num">Tool Errors</th><th class="num">Escalations</th>'
            f'</tr></thead><tbody>{"".join(role_rows)}</tbody></table></div>'
        )

    pair_rows = []
    for pair in (esc.get("pairs") or [])[:8]:
        if not isinstance(pair, dict):
            continue
        d = str(pair.get("direction") or "lateral")
        dcls = "status-warn" if d == "up" else ("status-good" if d == "down" else "status-neutral")
        pair_rows.append(
            f'<tr>'
            f'<td><code>{_e(pair.get("harness"))}</code></td>'
            f'<td><code>{_e(pair.get("from"))}</code> &rarr; <code>{_e(pair.get("to"))}</code></td>'
            f'<td><span class="status-badge {dcls}">{_e(d)}</span></td>'
            f'<td class="num">{safe_int(pair.get("count"), 0):,}</td>'
            f'<td class="num">{safe_float(pair.get("avg_preceding_errors"), 0.0):.1f}</td>'
            f'</tr>'
        )
    pair_tbl = ""
    if pair_rows:
        pair_tbl = (
            '<div style="font-size:13px;font-weight:600;margin:14px 0 6px">'
            'Mid-Session Model Transitions</div>'
            '<div class="table-scroll"><table><thead><tr>'
            '<th>Harness</th><th>Transition</th><th>Direction</th>'
            '<th class="num">Count</th><th class="num">Avg Preceding Errors</th>'
            f'</tr></thead><tbody>{"".join(pair_rows)}</tbody></table></div>'
        )

    shadow = mr.get("shadow_audit") if isinstance(mr.get("shadow_audit"), dict) else None
    shadow_tbl = ""
    if shadow and safe_int(shadow.get("total_sampled"), 0) > 0:
        sh_rows = []
        for srow in (shadow.get("by_shape_model") or [])[:12]:
            if not isinstance(srow, dict):
                continue
            mr_pct = safe_float(srow.get("miss_rate_pct"), 0.0)
            mcls = "status-bad" if mr_pct >= 20.0 else ("status-warn" if mr_pct >= 10.0 else "status-good")
            sh_rows.append(
                f'<tr>'
                f'<td>{_e(_shape_label(srow.get("task_shape")))}</td>'
                f'<td><code>{_e(srow.get("harness"))}</code></td>'
                f'<td><code>{_e(srow.get("model"))}</code></td>'
                f'<td class="num">{safe_int(srow.get("sampled"), 0):,}</td>'
                f'<td class="num">{safe_int(srow.get("misses"), 0):,}</td>'
                f'<td class="num"><span class="status-badge {mcls}">{mr_pct:.1f}%</span></td>'
                f'</tr>'
            )
        if sh_rows:
            tot_s = safe_int(shadow.get("total_sampled"), 0)
            tot_m = safe_int(shadow.get("silent_misses"), 0)
            tot_pct = safe_float(shadow.get("silent_miss_rate_pct"), 0.0)
            shadow_tbl = (
                '<div style="font-size:13px;font-weight:600;margin:14px 0 6px">'
                f'Shadow Rerun Audit (Silent Miss Rate: {_e(f"{tot_pct:.1f}%")} &middot; '
                f'{tot_m:,}/{tot_s:,} missed)</div>'
                '<div class="table-scroll"><table><thead><tr>'
                '<th>Task Shape</th><th>Harness</th><th>Model</th>'
                '<th class="num">Sampled</th><th class="num">Silent Misses</th>'
                '<th class="num">Miss Rate</th>'
                f'</tr></thead><tbody>{"".join(sh_rows)}</tbody></table></div>'
            )

    note = (
        '<details class="note"><summary>How to read</summary><p>'
        'Compares task complexity against model tier within each harness. '
        '<strong>ESCALATE</strong> flags fast/standard models struggling on a shape (n&ge;3: low success with &ge;5 facets and Wilson 95% upper bound &lt;75%, '
        'concrete check failures/retry loops, PR review escapes, shadow-rerun silent misses, or high non-path errors); '
        '<strong>DOWNGRADE</strong> flags frontier models succeeding cleanly on simple read-only, formatting, or Q&amp;A tasks (&ge;5 outcome facets with Wilson 95% lower bound &ge;50%); '
        '<strong>ADD_CHECK</strong> flags fast-tier remote/non-temp irreversible side effects (pushes, merges, publishes, deploys, migrations, destructive deletes) '
        'without a causally gating or post-action stronger-tier check. Recommendations never cross harnesses. '
        'Review Escapes shows <code>n/a</code> when a harness has no joinable branch, commit, or PR ref signals in the window.'
        '</p></details>'
    )
    return (
        '<div class="chart-card" id="section-model-routing" style="overflow-x:auto">'
        '<div class="chart-title">Model Routing Scorecard (Task Shape &times; Model)</div>'
        f'<div class="stats-row" style="margin-bottom:12px">{tiles_html}</div>'
        f'{alert_html}{recs_html}{shape_tbl}{shadow_tbl}{role_tbl}{pair_tbl}{note}</div>'
    )
