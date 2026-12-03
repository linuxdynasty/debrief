#!/usr/bin/env python3
"""Post-Push PR Review Catches & Escape Rate HTML card for /debrief."""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from debrief_common import safe_int  # noqa: E402
from debrief_format import fmt_pct as _fmt_pct_val, html_escape as _e  # noqa: E402


def render_review_escapes_card(agg):
    """Render PR review escape card; returns '' when no PR review data is loaded."""
    rev = agg.get("review_escapes")
    if not isinstance(rev, dict) or safe_int(rev.get("prs_reviewed"), 0) == 0:
        return ""

    prs_rev = safe_int(rev.get("prs_reviewed"), 0)
    prs_esc = safe_int(rev.get("prs_with_real_escapes"), 0)
    esc_pct = _fmt_pct_val(rev.get("escape_rate_pct"))
    rep_prs = safe_int(rev.get("prs_with_repeat_p1"), 0)
    multi = safe_int(rev.get("prs_multi_round"), 0)
    rep_pct = _fmt_pct_val(rev.get("repeat_p1_rate_pct"))
    real_p0 = safe_int(rev.get("real_p0"), 0)
    real_p1 = safe_int(rev.get("real_p1"), 0)
    real_p2 = safe_int(rev.get("real_p2"), 0)
    timing_p1 = safe_int(rev.get("timing_noise_p1"), 0)
    unans = safe_int(rev.get("threads_unanswered"), 0)
    th_tot = safe_int(rev.get("threads_total"), 0)
    unans_pct = _fmt_pct_val(rev.get("unanswered_pct"))
    unres_m = safe_int(rev.get("threads_unresolved_on_merged"), 0)
    joined = safe_int(rev.get("joined_prs"), 0)

    bugs_tile = f"{real_p0} P0 / {real_p1} P1 / {real_p2} P2" if real_p0 > 0 else f"{real_p1} P1 / {real_p2} P2"
    tiles = [
        (f"{esc_pct}", f"PRs With Missed Bugs ({prs_esc}/{prs_rev})"),
        (bugs_tile, "Bugs Caught After Push"),
        (f"{timing_p1}", "CI-Timing False Alarms"),
        (f"{rep_pct}", f"Repeat-Blocker Rate ({rep_prs}/{multi} multi-round)"),
        (f"{unans_pct}", f"Unanswered Comments ({unans}/{th_tot}; {unres_m} open at merge)"),
    ]
    tiles_html = "".join(
        f'<div class="stat"><div class="stat-value">{_e(v)}</div><div class="stat-label">{_e(lbl)}</div></div>'
        for v, lbl in tiles
    )

    src_chips = ", ".join(f"{k}: {v}" for k, v in (rev.get("by_reviewer_source") or {}).items())

    cats_slice = (rev.get("by_category") or [])[:10]
    has_cat_p0 = any(safe_int(row.get("p0"), 0) > 0 for row in cats_slice)
    cat_rows = []
    for row in cats_slice:
        prs_str = ", ".join(f"#{n}" for n in (row.get("prs") or [])[:5])
        p0_td = f'<td class="num">{safe_int(row.get("p0"), 0)}</td>' if has_cat_p0 else ""
        cat_rows.append(
            f'<tr><td><code>{_e(row.get("category"))}</code></td>'
            f'{p0_td}'
            f'<td class="num">{safe_int(row.get("p1"), 0)}</td>'
            f'<td class="num">{safe_int(row.get("p2"), 0)}</td>'
            f'<td class="num">{safe_int(row.get("repeat"), 0)}</td>'
            f'<td>{_e(prs_str or "—")}</td>'
            f'<td>{_e(row.get("hint"))}</td></tr>'
        )

    cat_tbl = ""
    if cat_rows:
        p0_th = '<th class="num">Critical (P0)</th>' if has_cat_p0 else ""
        cat_tbl = (
            '<div class="table-scroll"><table><thead><tr><th>Missed Bug Category</th>'
            f'{p0_th}<th class="num">Blocker (P1)</th><th class="num">Minor (P2)</th><th class="num">Repeats</th>'
            '<th>PRs</th><th>Suggested Skill / Hook Fix</th></tr></thead>'
            f'<tbody>{"".join(cat_rows)}</tbody></table></div>'
        )

    sk_items = sorted(
        (rev.get("per_skill") or {}).items(),
        key=lambda kv: (-(safe_int(kv[1].get("real_p0"), 0) * 5 + safe_int(kv[1].get("real_p1"), 0) * 3 + safe_int(kv[1].get("real_p2"), 0)), kv[0]),
    )[:8]
    has_sk_p0 = any(safe_int(info.get("real_p0"), 0) > 0 for _, info in sk_items)
    sk_rows = []
    for sk, info in sk_items:
        sk_p0 = safe_int(info.get("real_p0"), 0)
        sk_p1 = safe_int(info.get("real_p1"), 0)
        sk_p2 = safe_int(info.get("real_p2"), 0)
        if sk_p0 + sk_p1 + sk_p2 == 0:
            continue
        top_c = ", ".join(f"{k} ({v})" for k, v in (info.get("top_categories") or {}).items())
        sk_p0_td = f'<td class="num">{sk_p0}</td>' if has_sk_p0 else ""
        sk_rows.append(
            f'<tr><td><code>{_e(sk)}</code></td>'
            f'<td class="num">{safe_int(info.get("prs"), 0)}</td>'
            f'{sk_p0_td}'
            f'<td class="num">{sk_p1}</td>'
            f'<td class="num">{sk_p2}</td>'
            f'<td>{_e(top_c or "—")}</td></tr>'
        )
    sk_tbl = ""
    if sk_rows:
        sk_p0_th = '<th class="num">Escaped P0</th>' if has_sk_p0 else ""
        sk_tbl = (
            '<div style="font-size:13px;font-weight:600;margin:14px 0 6px">'
            f'Loaded Skills in Escaped PR Sessions ({joined} PRs joined to local sessions)</div>'
            '<table><thead><tr><th>Skill Loaded</th><th class="num">Joined PRs</th>'
            f'{sk_p0_th}<th class="num">Escaped P1</th><th class="num">Escaped P2</th>'
            '<th>Top Escaped Classes</th></tr></thead>'
            f'<tbody>{"".join(sk_rows)}</tbody></table>'
        )

    meta_note = (
        f'<div class="chart-foot">'
        f'Reviewers observed: {_e(src_chips or "none")} &middot; '
        f'Joined to local sessions: {joined}/{prs_rev} PRs (by branch or commit SHA). '
        f'CI-pending / offline-sandbox P1s are separated from real escaped defects so skill fixes target real misses.</div>'
    )
    rev_repos = [str(r).strip() for r in (rev.get("repos") or []) if str(r).strip()]
    meta_proj = (agg.get("meta") or {}).get("project") if isinstance(agg.get("meta"), dict) else None
    rev_scope_lbl = ""
    if rev_repos and not meta_proj:
        rev_scope_lbl = f" ({', '.join(rev_repos[:2])})" if len(rev_repos) <= 2 else f" ({len(rev_repos)} repos)"
    return (
        '<div class="chart-card" id="section-review-escapes" style="overflow-x:auto">'
        f'<div class="chart-title">Post-Push PR Review Catches &amp; Escape Rate{_e(rev_scope_lbl)}</div>'
        f'<div class="stats-row" style="margin-bottom:12px">{tiles_html}</div>'
        f'{cat_tbl}{sk_tbl}{meta_note}</div>'
    )
