#!/usr/bin/env python3
"""Deterministic plain-English 01 Summary briefing fallbacks from aggregate.json."""
import re

from debrief_common import safe_float, safe_int
from debrief_format import extract_cache_pct as _extract_cache_pct

_GLANCE_KEYS = ("working", "hindering", "quick_wins", "ambitious")
_FACETS_PLURAL_RE = re.compile(r"\bfacets\b", re.IGNORECASE)
_FACET_SINGULAR_RE = re.compile(r"\bfacet\b", re.IGNORECASE)

_FRICTION_LABELS = {
    "hook_or_env_retry": "Hook or environment retries",
    "tool_failure": "Tool or shell command failures",
    "buggy_code": "Code regressions or failing edits",
    "wrong_approach": "Wrong initial approach",
    "misunderstood_request": "Misunderstood request or scope",
    "missing_path_probe": "Missing file or path guesses",
    "user_rejected_action": "User-rejected actions",
    "context_loss": "Context loss across turns or compaction",
    "stale_status": "Stale status or branch checks",
    "excessive_changes": "Excessive or out-of-scope edits",
    "Command Failed": "Shell commands exiting non-zero",
    "Hook Failed": "Hooks failing to run",
    "Hook Timeout": "Hooks timing out",
    "File Not Found": "File-not-found reads",
    "Edit Failed": "Patch or edit target mismatches",
    "Timeout": "Command or tool timeouts",
    "Permission/Sandbox": "Sandbox or permission denials",
    "MCP/API Error": "MCP or API errors",
    "Hook Blocked": "Guard hook blocks",
    "User Rejected": "User-rejected actions",
}

_TASK_SHAPE_LABELS = (
    ("irreversible_side_effect", "irreversible action"),
    ("multi_file_impl", "multi-file implementation"),
    ("single_file_impl", "single-file implementation"),
    ("small_edit_or_format", "small edit"),
    ("planning_or_review", "planning and review"),
    ("lookup_read_only", "read-only lookup"),
    ("conversation_only", "conversational"),
)


def _as_dict(val):
    return val if isinstance(val, dict) else {}


def _as_list(val):
    return val if isinstance(val, list) else []


def _is_briefing_scalar(x):
    return isinstance(x, (str, int, float)) and not isinstance(x, bool) and bool(str(x).strip())


def _plural(n, singular, plural=None):
    return singular if n == 1 else (plural or f"{singular}s")


def _clip_bullet(text, limit=220):
    s = " ".join(str(text or "").split())
    if len(s) <= limit:
        return s
    return s[: limit - 1].rstrip(" ,;:-") + "…"


def _humanize_shapes(text):
    s = str(text or "")
    for raw, plain in _TASK_SHAPE_LABELS:
        if raw in s:
            s = s.replace(raw, plain)
    s = _FACETS_PLURAL_RE.sub("reviewed sessions", s)
    s = _FACET_SINGULAR_RE.sub("reviewed session", s)
    return s


def _plain_friction_label(key):
    s = str(key or "").strip()
    if s in _FRICTION_LABELS:
        return _FRICTION_LABELS[s]
    cleaned = s.replace("_", " ").strip()
    return (cleaned[:1].upper() + cleaned[1:]) if cleaned else "Recurring errors"


def briefing_text(val):
    """Render a scalar or list briefing field as plain text without raw Python list syntax."""
    if isinstance(val, list):
        return "; ".join(str(x).strip() for x in val if _is_briefing_scalar(x))
    return str(val).strip() if _is_briefing_scalar(val) else ""


def _is_nonempty_briefing(val):
    if isinstance(val, list):
        return any(_is_briefing_scalar(x) for x in val)
    return _is_briefing_scalar(val)


def _hook_names(rows):
    names = ", ".join(str(h.get("hook") or "unnamed hook") for h in rows[:2])
    return names + (f" (+{len(rows) - 2} more)" if len(rows) > 2 else "")


def _is_resolved_hook(row):
    return bool(row.get("resolved_historical") or row.get("verdict") == "resolved_historical")


def _working_bullets(agg, meta, charts, by_h, diff, hh, cp, has_data):
    working = []
    outcomes = _as_dict(charts.get("outcomes"))
    out_total = sum(max(0, safe_int(v, 0)) for v in outcomes.values())
    total_s = max(0, safe_int(meta.get("total_sessions"), 0))
    top_s = max(0, safe_int(meta.get("top_level_sessions"), total_s))
    reviewed = max(0, safe_int(meta.get("facets_analyzed"), 0))
    days = max(0, safe_int(meta.get("days_active"), 0))

    ach = max(0, safe_int(outcomes.get("fully_achieved"), 0)) + max(0, safe_int(outcomes.get("mostly_achieved"), 0))
    pct = round(100.0 * ach / float(out_total)) if out_total > 0 else 0
    if out_total > 0 and ach > 0 and pct >= 50:
        working.append(
            f"{pct}% of {out_total:,} reviewed {_plural(out_total, 'session')} ({ach:,}) "
            "fully or mostly achieved their goal."
        )
    elif has_data:
        raw_harnesses = _as_list(meta.get("harnesses")) or sorted(by_h)
        harnesses = [str(h).strip() for h in raw_harnesses if _is_briefing_scalar(h)]
        n_s = top_s or total_s or reviewed or out_total
        sess_txt = (
            f"{top_s:,} main {_plural(top_s, 'session')} ({total_s:,} total)"
            if total_s > top_s > 0
            else f"{n_s:,} {_plural(n_s, 'session')}"
        )
        h_txt = f" across {len(harnesses)} {_plural(len(harnesses), 'harness', 'harnesses')}" if harnesses else ""
        d_txt = f" over {days} active {_plural(days, 'day')}" if days > 0 else ""
        working.append(f"Tracked {sess_txt}{h_txt}{d_txt}.")

    cache_pct = _extract_cache_pct(agg)
    radar_phrase = ""
    if not _as_list(diff.get("scope_warnings")):
        rd = _as_dict(diff.get("radar_diff"))
        raw_delta = rd.get("score_delta_pct")
        if raw_delta is None:
            raw_delta = rd.get("area_delta_pct")
        score_d = safe_float(raw_delta, 0.0) if raw_delta is not None else 0.0
        pos_axes = sorted(
            (
                (safe_float(v.get("delta"), 0.0), str(v.get("label") or k))
                for k, v in _as_dict(rd.get("axes")).items()
                if isinstance(v, dict) and v.get("delta") is not None
            ),
            key=lambda kv: (-kv[0], kv[1]),
        )
        best_d, best_lbl = pos_axes[0] if pos_axes else (0.0, "")
        if score_d > 0.0:
            lead = f" (led by {best_lbl} +{round(best_d * 100)}pp)" if best_d >= 0.01 else ""
            radar_phrase = f"overall trajectory rose +{score_d:.1f}% vs. the previous report{lead}"
        elif best_d >= 0.01:
            radar_phrase = f"{best_lbl} improved +{round(best_d * 100)}pp vs. the previous report"
    if cache_pct is not None and cache_pct > 0 and radar_phrase:
        working.append(f"Prompt cache reuse averaged {cache_pct * 100.0:.1f}%, and {radar_phrase}.")
    elif cache_pct is not None and cache_pct > 0:
        working.append(f"Prompt cache reuse averaged {cache_pct * 100.0:.1f}% across token-bearing sessions.")
    elif radar_phrase:
        working.append(radar_phrase[:1].upper() + radar_phrase[1:] + ".")

    hooks_rows = [h for h in _as_list(hh.get("hooks")) if isinstance(h, dict)]
    guarding = [h for h in hooks_rows if h.get("verdict") == "guarding" and safe_int(h.get("blocked"), 0) > 0]
    hooks_cp = _as_dict(cp.get("hooks"))
    cp_hooks_ok = hooks_cp.get("verdict") == "improved"
    if guarding:
        blocks = sum(max(0, safe_int(h.get("blocked"), 0)) for h in guarding)
        suffix = ", and recent hook edits improved reliability." if cp_hooks_ok else "."
        working.append(
            f"{len(guarding)} guard {_plural(len(guarding), 'hook')} working as intended "
            f"({blocks:,} {_plural(blocks, 'block')} with agent compliance){suffix}"
        )
    elif cp_hooks_ok:
        pre_p = _as_dict(hooks_cp.get("pre")).get("hook_problems_per_session")
        post_p = _as_dict(hooks_cp.get("post")).get("hook_problems_per_session")
        pre_v = safe_float(pre_p, -1.0)
        post_v = safe_float(post_p, -1.0)
        if pre_v >= 0.0 and post_v >= 0.0:
            working.append(
                f"Recent hook edits reduced hook issues from {pre_v:.2f} "
                f"to {post_v:.2f} per session."
            )
        else:
            working.append("Recent hook edits improved post-edit hook reliability.")
    return working


def _hindering_bullets(charts, by_h, hh, mr, rev, has_data, project=None, fd=None):
    ranked = []
    fd = _as_dict(fd)
    fd_kpis = _as_dict(fd.get("summary_kpis"))
    unv_fin = max(0, safe_int(fd_kpis.get("unverified_finishes"), 0))
    code_s = max(0, safe_int(fd_kpis.get("code_editing_sessions"), 0))
    ver_r = fd_kpis.get("verification_rate_pct")
    if unv_fin >= 3 and code_s >= 3 and isinstance(ver_r, (int, float)) and ver_r < 70.0:
        ranked.append((
            2,
            f"{unv_fin:,} of {code_s:,} code-editing chats ended without a passing check after the last edit ({ver_r:.0f}% verified).",
        ))
    fg_n = max(0, safe_int(fd_kpis.get("false_green_sessions"), 0))
    fg_r = fd_kpis.get("false_green_rate_pct")
    if fg_n >= 1 and isinstance(fg_r, (int, float)):
        ranked.append((
            2,
            f"{fg_n:,} reviewed 'achieved' {_plural(fg_n, 'chat')} ({fg_r:.0f}%) still shipped real P0/P1 PR bugs.",
        ))

    # 1. Active failing / ongoing hook issues (priority 1)
    hooks_rows = [h for h in _as_list(hh.get("hooks")) if isinstance(h, dict)]
    prob_hooks = [
        h for h in hooks_rows
        if h.get("verdict") in ("broken", "slow", "friction") and not _is_resolved_hook(h)
    ]
    active_hooks = [h for h in prob_hooks if h.get("failing") is True or h.get("ongoing") is True]
    if active_hooks:
        tot_f = sum(max(0, safe_int(h.get("failed"), 0)) for h in active_hooks)
        tot_l = sum(max(0, safe_int(h.get("retry_loops"), 0)) for h in active_hooks)
        tot_t = sum(max(0, safe_int(h.get("timed_out"), 0)) for h in active_hooks)
        parts = [
            s for s in (
                f"{tot_f:,} {_plural(tot_f, 'failure')}" if tot_f > 0 else "",
                f"{tot_l:,} retry {_plural(tot_l, 'loop')}" if tot_l > 0 else "",
                f"{tot_t:,} {_plural(tot_t, 'timeout')}" if tot_t > 0 else "",
            ) if s
        ]
        det = f" ({', '.join(parts)})" if parts else ""
        ranked.append((
            1,
            f"{len(active_hooks)} active hook {_plural(len(active_hooks), 'issue')}: "
            f"{_hook_names(active_hooks)}{det}.",
        ))

    # 2 / 6. Unchecked irreversible side effects (priority 2 if high-impact or explicit override, else 6)
    unck_n = max(0, safe_int(mr.get("unchecked_side_effects_count"), 0))
    if unck_n > 0:
        add_check_recs = [
            r for r in _as_list(mr.get("recommendations"))
            if isinstance(r, dict) and str(r.get("action") or "").strip().upper() == "ADD_CHECK"
        ]
        if add_check_recs:
            has_override = any(
                str(r.get("tier_source") or _as_dict(r.get("evidence_packet")).get("tier_source") or "").strip().lower() == "override"
                for r in add_check_recs
            )
        else:
            has_override = any(
                isinstance(u, dict) and str(u.get("tier_source") or "").strip().lower() == "override"
                for u in _as_list(mr.get("unchecked_side_effects"))
            )
        tier_lbl = "fast-tier " if has_override else ""
        prio = 2 if (unck_n >= 3 or has_override) else 6
        ranked.append((
            prio,
            f"{unck_n:,} {tier_lbl}{_plural(unck_n, 'session')} ran irreversible side effects "
            "without passing verification checks or a stronger-tier gate.",
        ))

    # 3 / 5. Real post-push PR review escapes (priority 3 if P0/P1 catches, else 5)
    esc_prs = max(0, safe_int(rev.get("prs_with_real_escapes"), 0))
    if esc_prs > 0:
        rev_prs = max(0, safe_int(rev.get("prs_reviewed"), 0))
        p0 = max(0, safe_int(rev.get("real_p0"), 0))
        p1 = max(0, safe_int(rev.get("real_p1"), 0))
        p2 = max(0, safe_int(rev.get("real_p2"), 0))
        total_catches = p0 + p1 + p2
        sev = [
            s for s in (
                f"{p0:,} P0" if p0 > 0 else "",
                f"{p1:,} P1" if p1 > 0 else "",
                f"{p2:,} P2" if p2 > 0 else "",
            ) if s
        ]
        sev_txt = f" ({', '.join(sev)} {_plural(total_catches, 'catch', 'catches')})" if sev else ""
        span = f"{esc_prs:,} of {rev_prs:,} {_plural(rev_prs, 'PR')}" if rev_prs > 0 else f"{esc_prs:,} {_plural(esc_prs, 'PR')}"
        rev_repos = [str(r).strip() for r in _as_list(rev.get("repos")) if str(r).strip()]
        in_repo = (
            f" in {', '.join(rev_repos[:2])}" if (rev_repos and not project and len(rev_repos) <= 2)
            else (f" across {len(rev_repos)} repos" if (rev_repos and not project) else "")
        )
        ranked.append((
            3 if (p0 + p1) > 0 else 5,
            f"Post-push PR review{in_repo} caught real issues on {span}{sev_txt}.",
        ))

    # 4 / 7. Top recurring friction pattern or tool error (priority 4 if cnt >= 10, else 7)
    pft_top = sorted(
        ((k, safe_int(v, 0)) for k, v in _as_dict(charts.get("primary_friction_types")).items() if safe_int(v, 0) > 0),
        key=lambda kv: (-kv[1], str(kv[0])),
    )
    tec_top = sorted(
        (
            (k, safe_int(v, 0))
            for k, v in _as_dict(charts.get("tool_error_categories")).items()
            if safe_int(v, 0) > 0 and str(k) != "Hook Blocked"
        ),
        key=lambda kv: (-kv[1], str(kv[0])),
    )
    if pft_top:
        k, cnt = pft_top[0]
        ranked.append((4 if cnt >= 10 else 7, f"Top friction pattern: {_plain_friction_label(k)} ({cnt:,} {_plural(cnt, 'occurrence')})."))
    elif tec_top:
        k, cnt = tec_top[0]
        ranked.append((4 if cnt >= 10 else 7, f"Top tool error: {_plain_friction_label(k)} ({cnt:,} {_plural(cnt, 'occurrence')})."))

    # 8. Historical (stopped) hook issues (priority 8)
    if not active_hooks and prob_hooks:
        ranked.append((
            8,
            f"Earlier in the window, {len(prob_hooks)} {_plural(len(prob_hooks), 'hook')} hit failures, "
            f"timeouts, or retry loops ({_hook_names(prob_hooks)}).",
        ))

    ranked.sort(key=lambda item: item[0])
    hindering = [msg for _, msg in ranked]

    if not hindering and has_data:
        tot_errs = sum(max(0, safe_int(v.get("errors"), 0)) for v in by_h.values() if isinstance(v, dict))
        if tot_errs > 0:
            hindering.append(
                f"{tot_errs:,} tool {_plural(tot_errs, 'error')} recorded across this window "
                "with no single dominant failure category."
            )
        else:
            hindering.append(
                "No recurring friction patterns, active hook failures, or unchecked irreversible "
                "side effects detected in this window."
            )
    return hindering


def _quick_win_bullets(agg, mr, has_data):
    quick_wins = []
    # Lead with deterministic code/script upgrades before prose or model-routing changes.
    fd_recs = [r for r in _as_list(_as_dict(agg.get("flow_determinism")).get("recommendations")) if isinstance(r, dict)]
    for frec in fd_recs[:2]:
        sug = _humanize_shapes(str(frec.get("suggestion") or frec.get("reason") or "").strip())
        if sug:
            quick_wins.append(sug)
    # Never treat observational INVESTIGATE items as model-routing escalations in quick_wins.
    mr_recs = [
        r for r in _as_list(mr.get("recommendations"))
        if isinstance(r, dict) and str(r.get("action") or "").upper() in ("ADD_CHECK", "ESCALATE", "DOWNGRADE")
    ]
    raw_sk_recs = [r for r in _as_list(agg.get("skill_recommendations")) if isinstance(r, dict)]
    sk_recs = sorted(
        raw_sk_recs,
        key=lambda r: (0 if str(r.get("action") or "").strip().lower() == "create_hook" else 1),
    )
    for rec in mr_recs[:2]:
        sug = _humanize_shapes(str(rec.get("suggestion") or rec.get("reason") or "").strip())
        if not sug and rec.get("target"):
            sug = f"{str(rec.get('action') or 'CHECK').upper()}: {_humanize_shapes(rec.get('target'))}."
        if sug:
            quick_wins.append(sug)
    for rec in sk_recs[:2]:
        raw_act = str(rec.get("action") or "update").strip().lower()
        act = "Create hook for" if raw_act == "create_hook" else raw_act.capitalize()
        tgt = str(rec.get("target") or "").strip()
        sug = _humanize_shapes(str(rec.get("suggestion") or rec.get("reason") or "").strip())
        if tgt and sug:
            quick_wins.append(f"{act} {tgt}: {sug}")
        elif sug:
            quick_wins.append(sug)
    if not quick_wins and has_data:
        for card in _as_list(_as_dict(agg.get("coaching_playbook")).get("for_agents"))[:2]:
            if isinstance(card, dict) and (card.get("title") or card.get("action")):
                t = _humanize_shapes(str(card.get("title") or "").strip())
                a = _humanize_shapes(str(card.get("action") or "").strip())
                quick_wins.append(f"{t}: {a}" if t and a else (a or t))
        if not quick_wins:
            quick_wins.append(
                "Review the Coaching Playbook and Top Skills scorecard below for targeted rules "
                "to add to AGENTS.md."
            )
    return quick_wins


def _ambitious_bullets(diff, hh, mr, pf, has_data):
    ambitious = []
    sh_aud = _as_dict(mr.get("shadow_audit"))
    if max(0, safe_int(mr.get("sessions_analyzed"), 0)) > 0 and max(0, safe_int(sh_aud.get("total_sampled"), 0)) == 0:
        ambitious.append(
            "Audit fast/standard-tier silent misses by running debrief sample-routing and "
            "feeding results back via --routing-evals."
        )
    pf_sum = _as_dict(pf.get("summary"))
    obs_n = max(0, safe_int(pf_sum.get("observational_skills_count"), 0)) or len(_as_list(pf.get("observational_scatter")))
    strata_n = max(0, safe_int(pf_sum.get("portfolio_strata"), 0)) or len(_as_list(pf.get("portfolio_fronts")))
    if obs_n > 0 and strata_n == 0:
        ambitious.append(
            f"Run controlled A/B skill evals (--evals) on your {obs_n:,} observational "
            f"{_plural(obs_n, 'skill')} to unlock Pareto dominance rankings."
        )
    if not diff.get("short_interval"):
        not_done = max(0, safe_int(_as_dict(diff.get("accountability_counts")).get("not_done"), 0)) or sum(
            1 for a in _as_list(diff.get("accountability")) if isinstance(a, dict) and a.get("status") == "not_done"
        )
        if not_done > 0:
            ambitious.append(
                f"Close out {not_done:,} carried-over prior {_plural(not_done, 'recommendation')} "
                "still unaddressed since the last report."
            )
    stopped_hooks = {
        str(h.get("hook") or "").strip()
        for h in _as_list(hh.get("hooks"))
        if isinstance(h, dict) and (h.get("failing") is False or _is_resolved_hook(h))
    }
    failing_comp = [
        str(x).strip()
        for x in _as_list(_as_dict(hh.get("compaction")).get("failing_hooks"))
        if _is_briefing_scalar(x) and str(x).strip() not in stopped_hooks
    ]
    if failing_comp:
        c_names = ", ".join(failing_comp[:2]) + (f" (+{len(failing_comp) - 2} more)" if len(failing_comp) > 2 else "")
        ambitious.append(
            f"Repair failing compaction {_plural(len(failing_comp), 'hook')} ({c_names}) so "
            "loaded skills and goals survive long sessions."
        )
    if not ambitious and has_data:
        ambitious.append(
            "Keep tracking changes with --compare-prev and add replay evals (--evals) for your highest-traffic skills."
            if diff else
            "Run debrief aggregate --compare-prev on your next window to verify whether workflow edits move the six-axis radar."
        )
    return ambitious


def build_fallback_at_a_glance(agg):
    """Build deterministic plain-English 01 Summary fallback bullets from aggregate.json."""
    agg = _as_dict(agg)
    meta, charts, by_h = _as_dict(agg.get("meta")), _as_dict(agg.get("charts")), _as_dict(agg.get("by_harness"))
    diff, hh, mr = _as_dict(agg.get("diff_from_prev")), _as_dict(agg.get("hook_health")), _as_dict(agg.get("model_routing"))
    rev, cp, pf = _as_dict(agg.get("review_escapes")), _as_dict(agg.get("changepoints")), _as_dict(agg.get("pareto"))

    total_s = max(0, safe_int(meta.get("total_sessions"), 0))
    top_s = max(0, safe_int(meta.get("top_level_sessions"), total_s))
    reviewed = max(0, safe_int(meta.get("facets_analyzed"), 0))
    out_total = sum(max(0, safe_int(v, 0)) for v in _as_dict(charts.get("outcomes")).values())
    has_data = bool(total_s > 0 or top_s > 0 or reviewed > 0 or out_total > 0)

    cards = {
        "working": _working_bullets(agg, meta, charts, by_h, diff, hh, cp, has_data),
        "hindering": _hindering_bullets(charts, by_h, hh, mr, rev, has_data, project=meta.get("project"), fd=agg.get("flow_determinism")),
        "quick_wins": _quick_win_bullets(agg, mr, has_data),
        "ambitious": _ambitious_bullets(diff, hh, mr, pf, has_data),
    }
    return {k: [_clip_bullet(b) for b in vals[:3]] for k, vals in cards.items()}


def build_fallback_key_insight(agg, fallback_glance=None):
    """Build a concise 1-2 sentence factual takeaway from aggregate.json, or '' when empty."""
    agg = _as_dict(agg)
    meta = _as_dict(agg.get("meta"))
    outcomes = _as_dict(_as_dict(agg.get("charts")).get("outcomes"))
    total_s = max(0, safe_int(meta.get("total_sessions"), 0))
    top_s = max(0, safe_int(meta.get("top_level_sessions"), total_s))
    reviewed = max(0, safe_int(meta.get("facets_analyzed"), 0))
    out_total = sum(max(0, safe_int(v, 0)) for v in outcomes.values())
    if total_s <= 0 and top_s <= 0 and reviewed <= 0 and out_total <= 0:
        return ""

    if out_total > 0:
        ach = max(0, safe_int(outcomes.get("fully_achieved"), 0)) + max(0, safe_int(outcomes.get("mostly_achieved"), 0))
        pct = round(100.0 * ach / float(out_total))
        n_s = top_s or total_s
        if n_s > 0:
            s1 = (
                f"Across {n_s:,} {'main ' if top_s > 0 else ''}{_plural(n_s, 'session')} "
                f"({out_total:,} reviewed), {pct}% fully or mostly achieved their goal."
            )
        else:
            s1 = f"{pct}% of {out_total:,} reviewed {_plural(out_total, 'session')} fully or mostly achieved their goal."
    else:
        n_s = top_s or total_s or reviewed
        days = max(0, safe_int(meta.get("days_active"), 0))
        d_txt = f" over {days} active {_plural(days, 'day')}" if days > 0 else ""
        s1 = f"Tracked {n_s:,} {_plural(n_s, 'session')}{d_txt}."

    gl = fallback_glance if isinstance(fallback_glance, dict) else build_fallback_at_a_glance(agg)
    hind = [str(x).strip() for x in _as_list(gl.get("hindering")) if _is_briefing_scalar(x)]
    qw = [str(x).strip() for x in _as_list(gl.get("quick_wins")) if _is_briefing_scalar(x)]
    s2 = ""
    if hind and not hind[0].startswith("No recurring friction"):
        s2 = f"Top priority: {hind[0]}"
    elif qw and not qw[0].startswith("Review the Coaching"):
        s2 = f"Next win: {qw[0]}"
    return _clip_bullet(f"{s1} {s2}" if s2 else s1, limit=300)


def resolve_briefing(agg, syn=None):
    """Merge synthesis briefing with deterministic aggregate fallbacks, preserving non-empty syn verbatim."""
    agg, syn = _as_dict(agg), _as_dict(syn)
    syn_glance = _as_dict(syn.get("at_a_glance"))
    raw_ki = syn.get("key_insight")
    has_ki = _is_nonempty_briefing(raw_ki)
    missing = [k for k in _GLANCE_KEYS if not _is_nonempty_briefing(syn_glance.get(k))]
    fb = build_fallback_at_a_glance(agg) if (missing or not has_ki) else None
    key_insight = (
        (raw_ki if isinstance(raw_ki, str) else briefing_text(raw_ki))
        if has_ki
        else build_fallback_key_insight(agg, fallback_glance=fb)
    )
    glance = {k: (list((fb or {}).get(k) or []) if k in missing else syn_glance[k]) for k in _GLANCE_KEYS}
    return {"key_insight": key_insight, "at_a_glance": glance}
