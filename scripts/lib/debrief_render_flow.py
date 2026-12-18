#!/usr/bin/env python3
"""HTML renderer for the Flow Determinism card in 02 Health (zero-jargon, theme-token only)."""
import re

from debrief_common import safe_float, safe_int
from debrief_format import html_escape as _e

_ACTION_BADGES = {
    "ADD_VERIFICATION": ("ADD CHECK", "det-badge-check"),
    "PROMOTE_TO_CHECK": ("PROMOTE TO CODE", "det-badge-check"),
    "SCRIPT_IT": ("SCRIPT IT", "det-badge-script"),
    "SHRINK_TO_CODE": ("SHRINK SKILL", "det-badge-shrink"),
    "FALSE_GREEN": ("FIX FALSE GREEN", "det-badge-false-green"),
}


def _chain_script_stub(repo, chain, wrapper_hint):
    steps = [s.strip() for s in str(chain or "").split(" -> ") if s.strip()]
    slug = re.sub(r"[^a-z0-9]+", "-", (steps[0] if steps else "verify").lower()).strip("-") or "verify"
    if "Makefile" in str(wrapper_hint or ""):
        body = "\n".join(f"\t{st}" for st in steps)
        return f".PHONY: verify-{slug}\nverify-{slug}:\n{body}\n"
    if "package.json" in str(wrapper_hint or ""):
        return f'"check:{slug}": "{" && ".join(steps)}"'
    body = "\n".join(steps)
    return f"#!/usr/bin/env bash\nset -euo pipefail\n# Deterministic flow for {repo}\n{body}\n"


def render_flow_determinism_card(agg):
    """Render the plain-English Flow Determinism card for 02 Health."""
    fd = agg.get("flow_determinism") if isinstance(agg, dict) else None
    if not isinstance(fd, dict):
        return ""
    kpis = fd.get("summary_kpis") if isinstance(fd.get("summary_kpis"), dict) else {}
    ver = fd.get("verification") if isinstance(fd.get("verification"), dict) else {}
    fg = fd.get("false_green") if isinstance(fd.get("false_green"), dict) else {}
    chains = [c for c in (fd.get("repeated_chains") or []) if isinstance(c, dict)]
    skills = [s for s in (fd.get("oversized_or_violated_skills") or []) if isinstance(s, dict)]
    recs = [r for r in (fd.get("recommendations") or []) if isinstance(r, dict)]

    code_n = safe_int(kpis.get("code_editing_sessions"), 0)
    ver_n = safe_int(kpis.get("verified_after_last_edit"), 0)
    unver_n = safe_int(kpis.get("unverified_finishes"), 0)
    ver_rate = kpis.get("verification_rate_pct")
    chains_n = safe_int(kpis.get("repeated_chains_count"), len(chains))
    over_n = safe_int(kpis.get("oversized_or_violated_skills_count"), len(skills))
    fg_n = safe_int(kpis.get("false_green_sessions"), 0)
    fg_rate = kpis.get("false_green_rate_pct")
    fg_status = str(fg.get("status") or "not_loaded")

    # Omit cleanly on empty/minimal legacy fixtures with zero determinism signal.
    if code_n == 0 and chains_n == 0 and over_n == 0 and not recs and fg_status != "available":
        return ""

    meta = agg.get("meta") if isinstance(agg.get("meta"), dict) else {}
    proj = str(meta.get("project") or "").strip()
    scope_suffix = f" ({_e(proj)})" if proj else ""

    ver_disp = f"{ver_rate:.0f}%" if isinstance(ver_rate, (int, float)) else "—"
    ver_attr = f"{safe_float(ver_rate, 0.0):.1f}" if isinstance(ver_rate, (int, float)) else ""
    ver_sub = f"Checks After Last Edit ({ver_n:,}/{code_n:,} code chats)" if code_n > 0 else "Checks After Last Edit (no code chats)"

    if fg_status == "available" and isinstance(fg_rate, (int, float)):
        fg_disp = f"{fg_n:,} ({fg_rate:.0f}%)"
        fg_attr = f"{safe_float(fg_rate, 0.0):.1f}"
        fg_sub = f"False-Green Chats ({safe_int(fg.get('joined_green_sessions'), 0):,} joined)"
    else:
        fg_disp = "—"
        fg_attr = ""
        fg_sub = "False-Green Chats (PR reviews not joined)"

    # Correlation banner when PR escapes show unverified lift or false-greens
    callout_html = ""
    ec = ver.get("escape_correlation") if isinstance(ver.get("escape_correlation"), dict) else {}
    if ec.get("status") == "available":
        uj = safe_int(ec.get("unverified_joined_sessions"), 0)
        ue = safe_int(ec.get("unverified_escaped_sessions"), 0)
        vj = safe_int(ec.get("verified_joined_sessions"), 0)
        ve = safe_int(ec.get("verified_escaped_sessions"), 0)
        ur = ec.get("unverified_escape_rate_pct")
        vr = ec.get("verified_escape_rate_pct")
        if uj > 0 and ue > 0 and isinstance(ur, (int, float)):
            vs_part = (
                f" vs <strong>{vr:.0f}%</strong> ({ve}/{vj}) when a check passed after the last edit"
                if (vj > 0 and isinstance(vr, (int, float))) else ""
            )
            callout_html = (
                '<div class="notice notice-warn">'
                f'<strong>Verification gap:</strong> Code-editing chats ending without a passing check had real P0/P1 PR bugs on '
                f'<strong>{ur:.0f}%</strong> of joined chats ({ue}/{uj}){vs_part}.'
                '</div>'
            )

    # Prioritized Determinism Actions table
    actions_html = ""
    if recs:
        rows = []
        for r in recs[:10]:
            act = str(r.get("action") or "")
            lbl, cls = _ACTION_BADGES.get(act, (act.replace("_", " "), "det-badge-check"))
            rung_lbl = str(r.get("rung_label") or f"L{safe_int(r.get('rung'), 1)}")
            prio = str(r.get("priority") or "P2")
            where = str(r.get("repo") or r.get("target") or "workspace")
            rows.append(
                "<tr>"
                f'<td><span class="det-badge {cls}">{_e(lbl)}</span> <span class="card-hint">{_e(prio)}</span></td>'
                f'<td class="card-hint">{_e(rung_lbl)}</td>'
                f'<td><code>{_e(where)}</code></td>'
                f'<td>{_e(r.get("reason") or "")}</td>'
                f'<td>{_e(r.get("suggestion") or "")}</td>'
                "</tr>"
            )
        actions_html = (
            '<div class="table-scroll" style="margin-top:12px">'
            '<table><thead><tr>'
            '<th>Fix Type</th><th>Layer</th><th>Where</th><th>What Happened</th><th>Deterministic Fix</th>'
            '</tr></thead><tbody>'
            + "".join(rows)
            + '</tbody></table></div>'
        )

    # Drawer 1: Verification Coverage by Repository
    repo_drawer = ""
    by_repo = [r for r in (ver.get("by_repo") or []) if isinstance(r, dict) and safe_int(r.get("observable"), 0) > 0]
    if by_repo:
        rrows = []
        for rb in by_repo[:8]:
            esc_cell = (
                f"{safe_int(rb.get('unverified_escaped'), 0)}/{safe_int(rb.get('unverified_joined'), 0)}"
                if safe_int(rb.get("unverified_joined"), 0) > 0 else "—"
            )
            rrows.append(
                "<tr>"
                f'<td><code>{_e(rb.get("repo") or "")}</code></td>'
                f'<td class="num">{safe_int(rb.get("observable"), 0):,}</td>'
                f'<td class="num">{safe_int(rb.get("verified"), 0):,} ({safe_float(rb.get("verified_rate_pct"), 0.0):.0f}%)</td>'
                f'<td class="num">{safe_int(rb.get("unverified"), 0):,}</td>'
                f'<td class="num">{_e(esc_cell)}</td>'
                "</tr>"
            )
        repo_drawer = (
            '<details class="note" style="margin-top:10px">'
            f'<summary>Verification coverage by repository ({len(by_repo)})</summary>'
            '<div class="table-scroll"><table><thead><tr>'
            '<th>Repository</th><th class="num">Code Chats</th><th class="num">Passed After Last Edit</th>'
            '<th class="num">Unverified</th><th class="num">Unverified PR Bugs</th>'
            '</tr></thead><tbody>'
            + "".join(rrows)
            + '</tbody></table></div></details>'
        )

    # Drawer 2: Repeated Command Chains with 1-click copy stub
    chains_drawer = ""
    if chains:
        crows = []
        for ch in chains[:6]:
            stub = _chain_script_stub(ch.get("repo") or "repo", ch.get("chain") or "", ch.get("suggested_wrapper") or "")
            crows.append(
                "<tr>"
                f'<td><code>{_e(ch.get("repo") or "")}</code></td>'
                f'<td><code>{_e(ch.get("chain") or "")}</code></td>'
                f'<td class="num">{safe_int(ch.get("sessions"), 0):,}</td>'
                f'<td class="num">{safe_int(ch.get("occurrences"), 0):,}</td>'
                f'<td><button type="button" class="copy-btn" data-copy="{_e(stub)}" onclick="copyText(this)">Copy stub</button></td>'
                "</tr>"
            )
        chains_drawer = (
            '<details class="note" style="margin-top:8px">'
            f'<summary>Repeated improvised command chains ({len(chains)})</summary>'
            '<div class="table-scroll"><table><thead><tr>'
            '<th>Repository</th><th>Sequence</th><th class="num">Chats</th><th class="num">Runs</th><th>Wrapper</th>'
            '</tr></thead><tbody>'
            + "".join(crows)
            + '</tbody></table></div></details>'
        )

    # Drawer 3: False-green examples
    fg_drawer = ""
    fg_ex = [x for x in (fg.get("examples") or []) if isinstance(x, dict)]
    if fg_ex:
        frows = []
        for ex in fg_ex:
            prs_s = ", ".join(str(p) for p in (ex.get("prs") or [])[:3]) or "—"
            cats_s = ", ".join(str(c) for c in (ex.get("categories") or [])[:3]) or "—"
            unv_lbl = "Yes" if ex.get("ended_unverified") else "No (checks passed)"
            frows.append(
                "<tr>"
                f'<td><code>{_e(ex.get("session_id") or "")}</code></td>'
                f'<td><code>{_e(ex.get("repo") or ex.get("harness") or "")}</code></td>'
                f'<td>{_e(str(ex.get("outcome") or "").replace("_", " "))}</td>'
                f'<td><code>{_e(prs_s)}</code></td>'
                f'<td class="num">{safe_int(ex.get("real_p0"), 0)} P0 / {safe_int(ex.get("real_p1"), 0)} P1</td>'
                f'<td>{_e(cats_s)}</td>'
                f'<td>{_e(unv_lbl)}</td>'
                "</tr>"
            )
        fg_drawer = (
            '<details class="note" style="margin-top:8px">'
            f'<summary>False-green calibration examples ({len(fg_ex)})</summary>'
            '<div class="table-scroll"><table><thead><tr>'
            '<th>Chat</th><th>Repo</th><th>Chat Verdict</th><th>PRs</th>'
            '<th class="num">Real Bugs</th><th>Classes</th><th>Ended Unverified?</th>'
            '</tr></thead><tbody>'
            + "".join(frows)
            + '</tbody></table></div></details>'
        )

    unobs_n = safe_int(kpis.get("unobservable_sessions"), 0)
    leg_n = safe_int(kpis.get("legacy_unextracted_sessions"), 0)
    obs_note = ""
    if unobs_n > 0 or leg_n > 0:
        parts = []
        if unobs_n > 0:
            parts.append(f"{unobs_n:,} chat(s) without recorded tool results")
        if leg_n > 0:
            parts.append(f"{leg_n:,} older cached chat(s)")
        obs_note = f" Excluded from the verification denominator: {', '.join(parts)}."

    return (
        f'<div class="chart-card" id="section-flow-determinism" style="overflow-x:auto">'
        f'<div class="chart-title">Flow Determinism &mdash; Push Repeat Work Into Code{scope_suffix}</div>'
        '<div class="determinism-ladder" aria-label="Determinism hierarchy">'
        '<span class="det-rung is-primary">1. Check / CI Gate</span> &rsaquo; '
        '<span class="det-rung is-primary">2. Script / Make Target</span> &rsaquo; '
        '<span class="det-rung">3. Hook Guard</span> &rsaquo; '
        '<span class="det-rung">4. Skill / Rules (&lt;15 KB)</span> &rsaquo; '
        '<span class="det-rung">5. Model Escalation</span>'
        '</div>'
        '<div class="stats-row" data-det-kpis>'
        f'<div class="stat" data-det-metric="verification-rate" data-det-value="{_e(ver_attr)}">'
        f'<div class="stat-value">{_e(ver_disp)}</div>'
        f'<div class="stat-label">{_e(ver_sub)}</div></div>'
        f'<div class="stat" data-det-metric="repeated-chains" data-det-value="{chains_n}">'
        f'<div class="stat-value">{chains_n:,}</div>'
        '<div class="stat-label">Repeated Command Chains (3+ chats)</div></div>'
        f'<div class="stat" data-det-metric="oversized-skills" data-det-value="{over_n}">'
        f'<div class="stat-value">{over_n:,}</div>'
        '<div class="stat-label">Oversized / Violated Skills (&gt;15 KB)</div></div>'
        f'<div class="stat" data-det-metric="false-green-rate" data-det-value="{_e(fg_attr)}">'
        f'<div class="stat-value">{_e(fg_disp)}</div>'
        f'<div class="stat-label">{_e(fg_sub)}</div></div>'
        '</div>'
        f'{callout_html}'
        f'{actions_html}'
        f'{repo_drawer}'
        f'{chains_drawer}'
        f'{fg_drawer}'
        '<details class="note"><summary>How to read</summary><p>'
        'Measures how much repeatable work is enforced by deterministic code instead of prompts or fragile hooks. '
        'Checks After Last Edit counts whether a test, lint, typecheck, or build command passed after the final code edit in a chat tree '
        '(pure doc edits are excluded). False-Green Chats cross-check reviewed achieved chats against real P0/P1 PR bugs '
        f'(excluding CI-timing false alarms).{obs_note}'
        '</p></details>'
        '</div>'
    )
