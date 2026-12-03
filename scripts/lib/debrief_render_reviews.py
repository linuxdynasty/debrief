#!/usr/bin/env python3
"""Post-Push PR Review Catches & Escape Rate HTML card for /debrief."""
import json
import os
import sys
from collections import Counter

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from debrief_common import safe_int  # noqa: E402
from debrief_format import fmt_pct as _fmt_pct_val, html_escape as _e  # noqa: E402


def _safe_js_json(obj):
    raw = json.dumps(obj, sort_keys=True)
    return raw.replace("&", "\\u0026").replace("<", "\\u003c").replace(">", "\\u003e")


def _pr_badges_html(row):
    refs = [str(r).strip() for r in (row.get("pr_refs") or []) if str(r or "").strip()]
    if not refs:
        refs = [f"#{n}" for n in (row.get("prs") or [])]
    if not refs:
        return "—"
    return " ".join(f'<span class="pr-badge">{_e(ref)}</span>' for ref in refs[:5])


def _slice_from_rev(rev):
    """Build a normalized backend slice for __all__ or a single repo."""
    k = rev.get("kpis") if isinstance(rev.get("kpis"), dict) else rev
    return {
        "prs_reviewed": safe_int(k.get("prs_reviewed"), 0),
        "prs_with_real_escapes": safe_int(k.get("prs_with_real_escapes"), 0),
        "escape_rate_str": _fmt_pct_val(k.get("escape_rate_pct")),
        "prs_multi_round": safe_int(k.get("prs_multi_round"), 0),
        "prs_with_repeat_p1": safe_int(k.get("prs_with_repeat_p1"), 0),
        "repeat_p1_rate_str": _fmt_pct_val(k.get("repeat_p1_rate_pct")),
        "real_p0": safe_int(k.get("real_p0"), 0),
        "real_p1": safe_int(k.get("real_p1"), 0),
        "real_p2": safe_int(k.get("real_p2"), 0),
        "timing_noise_p1": safe_int(k.get("timing_noise_p1"), 0),
        "threads_total": safe_int(k.get("threads_total"), 0),
        "threads_unanswered": safe_int(k.get("threads_unanswered"), 0),
        "unanswered_str": _fmt_pct_val(k.get("unanswered_pct")),
        "threads_unresolved_on_merged": safe_int(k.get("threads_unresolved_on_merged"), 0),
        "joined_prs": safe_int(k.get("joined_prs"), 0),
        "by_reviewer_source": dict(rev.get("by_reviewer_source") or {}),
        "by_category": [
            {
                "category": str(row.get("category") or ""),
                "p0": safe_int(row.get("p0"), 0),
                "p1": safe_int(row.get("p1"), 0),
                "p2": safe_int(row.get("p2"), 0),
                "repeat": safe_int(row.get("repeat"), 0),
                "pr_refs": (
                    [str(r).strip() for r in (row.get("pr_refs") or []) if str(r or "").strip()][:5]
                    or [f"#{n}" for n in (row.get("prs") or [])[:5]]
                ),
                "hint": str(row.get("hint") or ""),
            }
            for row in (rev.get("by_category") or [])[:10]
            if isinstance(row, dict)
        ],
        "per_skill": [
            {
                "skill": sk,
                "prs": safe_int(info.get("prs"), 0),
                "real_p0": safe_int(info.get("real_p0"), 0),
                "real_p1": safe_int(info.get("real_p1"), 0),
                "real_p2": safe_int(info.get("real_p2"), 0),
                "top_categories": ", ".join(
                    f"{ck} ({cv})" for ck, cv in (info.get("top_categories") or {}).items()
                ) or "—",
            }
            for sk, info in sorted(
                (rev.get("per_skill") or {}).items(),
                key=lambda kv: (
                    -(
                        safe_int(kv[1].get("real_p0"), 0) * 5
                        + safe_int(kv[1].get("real_p1"), 0) * 3
                        + safe_int(kv[1].get("real_p2"), 0)
                    ),
                    kv[0],
                ),
            )[:8]
            if isinstance(info, dict)
            and (
                safe_int(info.get("real_p0"), 0)
                + safe_int(info.get("real_p1"), 0)
                + safe_int(info.get("real_p2"), 0)
                > 0
            )
        ],
    }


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

    raw_by_repo = rev.get("by_repo") if isinstance(rev.get("by_repo"), dict) else {}
    by_repo_items = sorted(
        (
            (slug, rdata)
            for slug, rdata in raw_by_repo.items()
            if isinstance(rdata, dict) and safe_int((rdata.get("kpis") or {}).get("prs_reviewed"), 0) > 0
        ),
        key=lambda kv: (-safe_int((kv[1].get("kpis") or {}).get("prs_reviewed"), 0), kv[0].lower()),
    )

    pills_html = ""
    breakdown_tbl = ""
    slices_script = ""
    if len(by_repo_items) > 1:
        short_counts = Counter(
            (str(rdata.get("short_name") or slug.split("/")[-1]).strip().lower())
            for slug, rdata in by_repo_items
        )
        pill_btns = [
            f'<button type="button" class="repo-pill is-active" data-repo-filter="__all__" aria-pressed="true">'
            f'All repos ({len(by_repo_items)})</button>'
        ]
        bd_rows = []
        slices_payload = {"__all__": _slice_from_rev(rev)}
        for slug, rdata in by_repo_items:
            rk = rdata.get("kpis") or {}
            short_nm = str(rdata.get("short_name") or slug.split("/")[-1]).strip() or slug
            pill_lbl = slug if short_counts[short_nm.lower()] > 1 else short_nm
            r_prs = safe_int(rk.get("prs_reviewed"), 0)
            r_esc = safe_int(rk.get("prs_with_real_escapes"), 0)
            r_esc_pct = _fmt_pct_val(rk.get("escape_rate_pct"))
            r_p0 = safe_int(rk.get("real_p0"), 0)
            r_p1 = safe_int(rk.get("real_p1"), 0)
            r_p2 = safe_int(rk.get("real_p2"), 0)
            r_bugs = f"{r_p0} / {r_p1} / {r_p2}" if r_p0 > 0 else f"0 / {r_p1} / {r_p2}"
            r_noise = safe_int(rk.get("timing_noise_p1"), 0)
            r_unans = _fmt_pct_val(rk.get("unanswered_pct"))
            r_joined = safe_int(rk.get("joined_prs"), 0)
            pill_btns.append(
                f'<button type="button" class="repo-pill" data-repo-filter="{_e(slug)}" '
                f'title="{_e(slug)}" aria-pressed="false">{_e(pill_lbl)} ({r_prs})</button>'
            )
            bd_rows.append(
                f'<tr><td><code title="{_e(slug)}">{_e(pill_lbl)}</code></td>'
                f'<td class="num">{r_prs:,}</td>'
                f'<td class="num">{r_esc:,}</td>'
                f'<td class="num">{_e(r_esc_pct)}</td>'
                f'<td class="num mono">{_e(r_bugs)}</td>'
                f'<td class="num">{r_noise:,}</td>'
                f'<td class="num">{_e(r_unans)}</td>'
                f'<td class="num">{r_joined:,}/{r_prs:,}</td></tr>'
            )
            slices_payload[slug] = _slice_from_rev(rdata)

        pills_html = (
            '<div class="repo-filter-bar" role="group" aria-label="Filter PR review catches by repository">'
            + "".join(pill_btns)
            + "</div>"
        )
        breakdown_tbl = (
            '<div class="review-subhead">Breakdown by Repository</div>'
            '<div class="table-scroll"><table class="review-repo-table"><thead><tr>'
            '<th>Repository</th><th class="num">PRs Reviewed</th><th class="num">With Bugs</th>'
            '<th class="num">Escape Rate</th><th class="num">P0 / P1 / P2</th>'
            '<th class="num">CI-Timing Noise</th><th class="num">Unanswered</th><th class="num">Joined</th>'
            '</tr></thead>'
            f'<tbody>{"".join(bd_rows)}</tbody></table></div>'
        )
        slices_script = f'<script type="application/json" id="debrief-review-slices">{_safe_js_json(slices_payload)}</script>'

    cats_slice = (rev.get("by_category") or [])[:10]
    has_cat_p0 = any(safe_int(row.get("p0"), 0) > 0 for row in cats_slice)
    cat_rows = []
    for row in cats_slice:
        p0_td = f'<td class="num">{safe_int(row.get("p0"), 0)}</td>' if has_cat_p0 else ""
        cat_rows.append(
            f'<tr><td><code>{_e(row.get("category"))}</code></td>'
            f'{p0_td}'
            f'<td class="num">{safe_int(row.get("p1"), 0)}</td>'
            f'<td class="num">{safe_int(row.get("p2"), 0)}</td>'
            f'<td class="num">{safe_int(row.get("repeat"), 0)}</td>'
            f'<td class="pr-badges-cell">{_pr_badges_html(row)}</td>'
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
            '<div class="review-subhead">'
            f'Loaded Skills in Escaped PR Sessions ({joined} PRs joined to local sessions)</div>'
            '<div class="table-scroll"><table><thead><tr><th>Skill Loaded</th><th class="num">Joined PRs</th>'
            f'{sk_p0_th}<th class="num">Escaped P1</th><th class="num">Escaped P2</th>'
            '<th>Top Escaped Classes</th></tr></thead>'
            f'<tbody>{"".join(sk_rows)}</tbody></table></div>'
        )

    cov = rev.get("coverage") if isinstance(rev.get("coverage"), dict) else None
    if not isinstance(cov, dict) and isinstance(agg.get("meta"), dict):
        cov = agg["meta"].get("github_coverage")
    cov_line = ""
    if isinstance(cov, dict) and safe_int(cov.get("active_count"), 0) > 0:
        synced_n = safe_int(cov.get("synced_count"), 0)
        active_n = safe_int(cov.get("active_count"), 0)
        missing = [str(m).strip() for m in (cov.get("missing_github_repos") or []) if str(m).strip()]
        if missing:
            cov_line = f' &middot; Coverage: {synced_n} of {active_n} active GitHub repos synced; missing: {_e(", ".join(missing))}.'
        else:
            cov_line = f' &middot; Coverage: {synced_n} of {active_n} active GitHub repos synced.'

    cov_span = f'<span data-review-foot-cov>{cov_line}</span>' if cov_line else ""
    meta_note = (
        f'<div class="chart-foot" data-review-foot>'
        f'<span data-review-foot-main>'
        f'Reviewers observed: {_e(src_chips or "none")} &middot; '
        f'Joined to local sessions: {joined}/{prs_rev} PRs (by branch or commit SHA). '
        f'CI-pending / offline-sandbox P1s are separated from real escaped defects so skill fixes target real misses.'
        f'</span>'
        f'{cov_span}</div>'
    )
    rev_repos = [str(r).strip() for r in (rev.get("repos") or []) if str(r).strip()]
    meta_proj = (agg.get("meta") or {}).get("project") if isinstance(agg.get("meta"), dict) else None
    rev_scope_lbl = ""
    rev_title_attr = ""
    if rev_repos and not meta_proj:
        if len(rev_repos) == 1:
            rev_scope_lbl = f" ({rev_repos[0]})"
        else:
            rev_scope_lbl = f" ({len(rev_repos)} repos)"
            rev_title_attr = f' title="{_e(", ".join(rev_repos))}"'
    return (
        '<div class="chart-card" id="section-review-escapes" style="overflow-x:auto">'
        f'<div class="chart-title"{rev_title_attr}>Post-Push PR Review Catches &amp; Escape Rate{_e(rev_scope_lbl)}</div>'
        f'{pills_html}'
        f'<div class="stats-row" data-review-kpis style="margin-bottom:12px">{tiles_html}</div>'
        f'{breakdown_tbl}'
        f'<div data-review-cats>{cat_tbl}</div>'
        f'<div data-review-skills>{sk_tbl}</div>'
        f'{meta_note}{slices_script}</div>'
    )
