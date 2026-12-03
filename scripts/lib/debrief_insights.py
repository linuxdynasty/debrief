#!/usr/bin/env python3
"""Repository breakdown, interjection intent analysis, and Create/Modify/Remove skill actions."""
import os
import re
from collections import Counter, defaultdict

from debrief_common import VALID_HARNESSES, canon_skill, safe_float, safe_int
from debrief_format import fmt_tokens as _fmt_tok, html_escape as _e
from debrief_repos import SYNTHETIC_REPOS as _SYNTHETIC_REPOS, normalize_repo_name, resolve_session_repo

INTERJECTION_LABELS = {
    "redirect_goal": "Redirecting / Re-following Goal",
    "debugging": "Debugging / Fixing an Error",
    "thought_process": "Thinking / Design / Q&A",
    "new_scope": "Adding Scope / Next Task",
    "approval": "Approving / Confirming",
    "clarification": "Clarifying / Giving Context",
}

_REVIEW_DIAGNOSTIC_SKILLS = frozenset({"code-review", "diagnostic-rigor", "resolve-review-threads"}) | {
    canon_skill(x) for x in (os.environ.get("DEBRIEF_REVIEW_SKILLS") or "").split(",") if canon_skill(x)
}


def repo_stats(metas, children, resolved_repos=None):
    """Aggregate session, prompt, tool, error, token, skill, and interjection stats per repository.

    When ``resolved_repos`` contains >=2 distinct canonical repos sharing a short
    name (e.g. ``org-a/api`` and ``org-b/api``), sessions belonging to those
    colliding names are disambiguated by their canonical GitHub slug or ID.
    """
    short_to_cids = defaultdict(set)
    for rr in (resolved_repos or ()):
        if not isinstance(rr, dict):
            continue
        cid = str(rr.get("canonical_id") or rr.get("github_slug") or rr.get("path") or "").strip().lower()
        if not cid:
            continue
        for s in (rr.get("name"), str(rr.get("github_slug") or "").split("/")[-1]):
            sl = str(s or "").strip().lower()
            if sl:
                short_to_cids[sl].add(cid)
    ambiguous_shorts = {s for s, cids in short_to_cids.items() if len(cids) > 1}

    acc = defaultdict(lambda: {
        "main_sessions": 0,
        "total_sessions": 0,
        "prompts": 0,
        "tool_calls": 0,
        "errors": 0,
        "tokens_total": 0,
        "unattributed_sessions": 0,
        "unattributed_main_sessions": 0,
        "unattributed_errors": 0,
        "unattributed_main_errors": 0,
        "unattributed_redirects": 0,
        "unattributed_debugging": 0,
        "interjections": 0,
        "reasons": Counter(),
        "skills": Counter(),
        "canonical_id": "",
        "github_slug": "",
    })
    by_key = {
        (str(m.get("harness") or ""), str(m.get("id"))): m
        for m in metas.values()
        if m.get("id")
    }
    for k, m in metas.items():
        repo_meta = m
        repo = normalize_repo_name(m.get("project") or "")
        pid = m.get("parent_session")
        if repo in ("(subagent sandbox)", "(no repo recorded)") and pid:
            parent = by_key.get((str(m.get("harness") or ""), str(pid)))
            if parent:
                parent_repo = normalize_repo_name(parent.get("project") or "")
                if parent_repo not in _SYNTHETIC_REPOS:
                    repo = parent_repo
                    repo_meta = parent
        row_cid = ""
        row_slug = ""
        if ambiguous_shorts and repo.strip().lower() in ambiguous_shorts:
            ginfo = resolve_session_repo(repo_meta, allow_excluded=True)
            if ginfo:
                row_cid = str(ginfo.get("canonical_id") or "").strip()
                row_slug = str(ginfo.get("github_slug") or "").strip()
                if row_slug:
                    repo = row_slug
                elif row_cid:
                    repo = row_cid
        row = acc[repo]
        if row_cid and not row["canonical_id"]:
            row["canonical_id"] = row_cid
        if row_slug and not row["github_slug"]:
            row["github_slug"] = row_slug
        is_main = k not in children
        row["total_sessions"] += 1
        if is_main:
            row["main_sessions"] += 1
        p = safe_int(m.get("prompts"), 0)
        row["prompts"] += p
        row["tool_calls"] += safe_int(m.get("tool_calls"), 0)
        sess_errs = sum(safe_int(v, 0) for v in (m.get("errors") or {}).values())
        row["errors"] += sess_errs
        row["tokens_total"] += safe_int(m.get("tokens_in"), 0) + safe_int(m.get("tokens_out"), 0)
        if is_main and p > 1:
            row["interjections"] += p - 1
        skills = {canon_skill(s) for s in (m.get("skill_loads") or []) if canon_skill(s)}
        ij_map = m.get("interjection_reasons") or {}
        if not skills:
            row["unattributed_sessions"] += 1
            row["unattributed_errors"] += sess_errs
            if is_main:
                row["unattributed_main_sessions"] += 1
                row["unattributed_main_errors"] += sess_errs
                row["unattributed_redirects"] += safe_int(ij_map.get("redirect_goal"), 0)
                row["unattributed_debugging"] += safe_int(ij_map.get("debugging"), 0)
        for sk in skills:
            row["skills"][sk] += 1
        if is_main:
            for rk, rv in ij_map.items():
                cnt = safe_int(rv, 0)
                if cnt > 0:
                    row["reasons"][rk] += cnt

    out = []
    for repo, r in acc.items():
        top_reason = r["reasons"].most_common(1)[0][0] if r["reasons"] else None
        item = {
            "repo": repo,
            "main_sessions": r["main_sessions"],
            "total_sessions": r["total_sessions"],
            "prompts": r["prompts"],
            "tool_calls": r["tool_calls"],
            "errors": r["errors"],
            "tokens_total": r["tokens_total"],
            "unattributed_sessions": r["unattributed_sessions"],
            "unattributed_main_sessions": r["unattributed_main_sessions"],
            "unattributed_errors": r["unattributed_errors"],
            "unattributed_main_errors": r["unattributed_main_errors"],
            "unattributed_redirects": r["unattributed_redirects"],
            "unattributed_debugging": r["unattributed_debugging"],
            "interjections": r["interjections"],
            "interjection_reasons": dict(r["reasons"]),
            "top_interjection_reason": top_reason,
            "top_skills": [sk for sk, _ in r["skills"].most_common(3)],
        }
        if r["canonical_id"]:
            item["canonical_id"] = r["canonical_id"]
        if r["github_slug"]:
            item["github_slug"] = r["github_slug"]
        out.append(item)
    out.sort(key=lambda x: (-x["total_sessions"], -x["prompts"], x["repo"]))
    return out


def interjection_reason_stats(top_metas, all_metas=None):
    """Aggregate why the user stepped in globally, per skill, and on unattributed sessions.

    Only top-level (user-facing) sessions have real human interjections; child subagent prompts
    are automated orchestrator dispatches and are excluded so per-skill + unattributed always
    conserve global_reasons.
    """
    global_reasons = Counter()
    per_skill = defaultdict(lambda: defaultdict(float))
    unattributed = defaultdict(float)
    for m in top_metas:
        reasons = {
            rk: safe_int(rv, 0)
            for rk, rv in (m.get("interjection_reasons") or {}).items()
            if safe_int(rv, 0) > 0
        }
        if not reasons:
            continue
        for rk, cnt in reasons.items():
            global_reasons[rk] += cnt
        by_sk = m.get("interjection_reasons_by_skill")
        if isinstance(by_sk, dict):
            # Post-load split attribution emitted by v12+ extractors.
            attributed_tot = defaultdict(float)
            for raw_sk, rmap in by_sk.items():
                sk = canon_skill(raw_sk)
                if not sk or not isinstance(rmap, dict):
                    continue
                for rk, rv in rmap.items():
                    share = safe_float(rv, 0.0)
                    if share > 0:
                        per_skill[sk][rk] += share
                        attributed_tot[rk] += share
            for rk, cnt in reasons.items():
                rem = float(cnt) - attributed_tot.get(rk, 0.0)
                if rem > 1e-3:
                    unattributed[rk] += rem
        else:
            # Legacy meta fallback: equal split across loaded skills (no 1.0 x N duplication).
            skills = {canon_skill(s) for s in (m.get("skill_loads") or []) if canon_skill(s)}
            if not skills:
                for rk, cnt in reasons.items():
                    unattributed[rk] += float(cnt)
            else:
                share_div = float(len(skills))
                for sk in skills:
                    for rk, cnt in reasons.items():
                        per_skill[sk][rk] += float(cnt) / share_div
    return (
        {k: global_reasons[k] for k in INTERJECTION_LABELS if global_reasons[k] > 0}
        | {k: v for k, v in global_reasons.items() if k not in INTERJECTION_LABELS and v > 0},
        {
            sk: {rk: round(val, 2) for rk, val in cnts.items() if round(val, 2) > 0}
            for sk, cnts in per_skill.items()
            if any(round(val, 2) > 0 for val in cnts.values())
        },
        {rk: round(val, 2) for rk, val in unattributed.items() if round(val, 2) > 0},
    )


def _is_harness_filtered(harness_filter):
    """Return True when aggregation is filtered to a strict subset of harnesses."""
    if not harness_filter:
        return False
    if isinstance(harness_filter, str):
        tokens = [t.strip().lower() for t in harness_filter.split(",") if t.strip()]
    elif isinstance(harness_filter, (list, tuple, set, frozenset)):
        tokens = [str(t).strip().lower() for t in harness_filter if str(t).strip()]
    else:
        return True
    if not tokens or "all" in tokens or set(tokens) >= set(VALID_HARNESSES):
        return False
    return True


_EXCLUDED_FAILURE_CATS = frozenset({"File Not Found", "Hook Blocked", "User Rejected"})
_ERROR_CATEGORY_SUGGESTIONS = {
    "Permission/Sandbox": "check sandbox/hook permissions or document allowed paths/commands in this skill",
    "Timeout": "run slow verification commands asynchronously or narrow test scope in this skill",
    "MCP/API Error": "check MCP/API query limits, pagination, and bounded retry rules in this skill",
    "Edit Failed": "add a read-before-edit step so target snippets stay fresh in this skill",
}
_DEFAULT_ERROR_SUGGESTION = "add explicit verification commands and recovery steps"


def _top_skill_failures(failure_evidence, sk, limit=2):
    """Return up to `limit` (or all when None) non-File-Not-Found failure signatures for a skill."""
    by_sk = (failure_evidence or {}).get("by_skill") if isinstance(failure_evidence, dict) else None
    if not isinstance(by_sk, dict) or not sk:
        return []
    out = []
    for row in (by_sk.get(sk) or ()):
        if not isinstance(row, dict):
            continue
        cat = str(row.get("category") or "Other").strip() or "Other"
        if cat in _EXCLUDED_FAILURE_CATS:
            continue
        cnt = max(0, safe_int(row.get("count"), 0))
        if cnt <= 0:
            continue
        out.append({
            "command": str(row.get("command") or row.get("tool") or "").strip(),
            "reason": str(row.get("reason") or "").strip(),
            "category": cat,
            "count": cnt,
            "recovered": min(cnt, max(0, safe_int(row.get("recovered"), 0))),
        })
        if limit is not None and len(out) >= limit:
            break
    return out


def _fmt_top_repos(repos, limit=2):
    """Format top count-ordered repos with (+N more) when additional repos exist."""
    items = [str(r).strip() for r in (repos or []) if str(r).strip()]
    if not items:
        return ""
    if len(items) <= limit:
        return ", ".join(items)
    return f"{', '.join(items[:limit])} (+{len(items) - limit} more)"


def _dominant_error_suggestion(ev_fails):
    """Pick an evidence-matched MODIFY suggestion from the dominant non-path failure category."""
    if not ev_fails:
        return _DEFAULT_ERROR_SUGGESTION
    unrec_by_cat = Counter()
    total_by_cat = Counter()
    for entry in ev_fails:
        cat = entry["category"]
        cnt = entry["count"]
        unrec = max(0, cnt - entry["recovered"])
        total_by_cat[cat] += cnt
        if unrec > 0:
            unrec_by_cat[cat] += unrec
    if unrec_by_cat:
        dom_cat = min(unrec_by_cat, key=lambda c: (-unrec_by_cat[c], -total_by_cat[c], c))
    else:
        dom_cat = min(total_by_cat, key=lambda c: (-total_by_cat[c], c))
    return _ERROR_CATEGORY_SUGGESTIONS.get(dom_cat, _DEFAULT_ERROR_SUGGESTION)


def build_skill_recommendations(
    skill_table,
    repos,
    skill_sizes,
    unattributed_reasons,
    days_active=14,
    pareto=None,
    changepoints=None,
    review_escapes=None,
    active_skills=None,
    harness_filter=None,
    skill_inventory=None,
    failure_evidence=None,
    skill_locations=None,
):
    """Generate evidence-backed Create / Create Hook / Modify / Remove skill recommendations."""
    recs = []
    seen = set()
    skill_inv = skill_inventory if isinstance(skill_inventory, dict) else {}
    skill_locs = skill_locations if isinstance(skill_locations, dict) else {}

    def add(action, target, reason, suggestion, **extra):
        key = (action, target)
        if key in seen:
            return
        seen.add(key)
        item = {"action": action, "target": target, "reason": reason, "suggestion": suggestion}
        loc = skill_locs.get(target) if isinstance(skill_locs.get(target), dict) else None
        if loc:
            item.setdefault("scope", loc.get("scope"))
            item.setdefault("location", loc.get("label"))
            item.setdefault("location_path", loc.get("path"))
        for ek, ev in extra.items():
            if ev is not None:
                item[ek] = ev
        recs.append(item)

    # Global REMOVE recommendations require at least a 14-day observation window
    # and an unfiltered multi-harness scope: a skill unused in a short window or
    # on a single harness may be actively used on another harness.
    allow_remove = safe_int(days_active, 0) >= 14 and not _is_harness_filtered(harness_filter)

    cp_skills = (changepoints or {}).get("skills") or {} if isinstance(changepoints, dict) else {}
    pareto_dom_by_skill = {}
    regressed_skills = set()
    if isinstance(pareto, dict):
        for reg in pareto.get("head_regressions") or []:
            peers = ", ".join(reg.get("dominated_by") or [])
            reg_sk = reg.get("skill") or ""
            if reg_sk:
                regressed_skills.add(reg_sk)
            reg_fails = _top_skill_failures(failure_evidence, reg_sk, limit=2)
            add(
                "modify",
                reg_sk,
                f"Pareto HEAD regression on {reg.get('harness')}: current SHA {reg.get('head_sha')} is strictly dominated by prior version(s) {peers}.",
                f"Revert to {peers} or beat its quality/cost/friction frontier before keeping this edit.",
                evidence_failures=reg_fails or None,
            )
        for dom in pareto.get("portfolio_dominated") or []:
            if dom.get("quality_source") not in ("eval_win_rate", "trigger_f1"):
                continue
            dsk = dom.get("skill") or ""
            if dsk in cp_skills and cp_skills[dsk].get("verdict") in ("awaiting_data", "improved"):
                continue
            pareto_dom_by_skill[dsk] = dom

    # 1. CREATE_HOOK / MODIFY: existing skills with concrete trigger, overhead, error, redirect, or eval issues.
    # Seed used_skills from the untruncated active_skills list so skills ranked #26+
    # (outside the top-25 display skill_table) are never misclassified as 0-load REMOVE.
    used_skills = {str(sk) for sk in (active_skills or ()) if sk}
    seen_table_skills = set()
    for row in skill_table:
        sk = row.get("skill") or ""
        if not sk:
            continue
        seen_table_skills.add(sk)
        mined = safe_int(row.get("mined_loads"), 0)
        loads = mined + safe_int(row.get("hook_loads"), 0)
        if loads > 0:
            used_skills.add(sk)
        cp_info = cp_skills.get(sk)
        cp_note = ""
        suppress_operational = False
        if cp_info:
            if cp_info.get("verdict") == "awaiting_data":
                # Edited recently with <5 post-edit sessions: suppress stale pre-edit operational
                # nags, but still evaluate failing blind A/B evals and open papercuts.
                suppress_operational = True
            else:
                post = cp_info.get("post") or {}
                if safe_int(post.get("loads"), 0) >= 5:
                    mined = safe_int(post.get("loads"), 0)
                    sha_lbl = cp_info.get("edited_sha") or str(cp_info.get("edited_at") or "")[:10]
                    cp_note = f" (post-edit since {sha_lbl}, {mined} sess)"
                    row = dict(row)
                    if post.get("forced_pct") is not None:
                        row["forced_pct"] = post["forced_pct"]
                    if post.get("errors_per_session") is not None:
                        row["error_rate_per_session"] = post["errors_per_session"]
                        for dk in ("median_errors_per_session", "affected_error_sessions", "max_session_error_share_pct"):
                            if post.get(dk) is not None:
                                row[dk] = post[dk]
                            else:
                                row.pop(dk, None)
                    if post.get("redirects_per_session") is not None:
                        row["redirect_interjections"] = round(safe_float(post["redirects_per_session"], 0.0) * mined, 2)
                    if post.get("overhead_per_load") is not None:
                        row["estimated_context_tax_tokens"] = post["overhead_per_load"] * mined
        need = 5
        reasons = []
        suggestions = []
        attach_fm = False
        wants_create_hook = False
        ch_reason = ""
        ch_suggestion = ""
        ch_frontmatter = None
        inv = skill_inv.get(sk) if isinstance(skill_inv.get(sk), dict) else {}
        is_review_diag = sk in _REVIEW_DIAGNOSTIC_SKILLS
        if not suppress_operational:
            fp = row.get("forced_pct")
            high_nudge = fp is not None and safe_int(row.get("hook_loads"), 0) >= 3 and safe_float(fp, 0.0) >= 25.0
            demand_blocks = safe_int(inv.get("hook_demand_blocks"), 0)
            high_demand_no_guard = demand_blocks >= 3 and not inv.get("has_guard_hook")
            if high_nudge or high_demand_no_guard:
                fm_qual = str(inv.get("frontmatter_quality") or "").strip().lower()
                words = safe_int(inv.get("description_words"), 0)
                if fm_qual == "strong" and not inv.get("has_guard_hook"):
                    fm_desc = f"strong SKILL.md frontmatter ({words} words with trigger cues)" if words else "strong SKILL.md frontmatter"
                    wants_create_hook = True
                    ch_reason = (
                        f"{fp}% nudged loads{cp_note} despite {fm_desc}; no trigger/guard hook enforces it"
                        if high_nudge else
                        f"{demand_blocks} guard-hook demand(s){cp_note} despite {fm_desc}; no trigger/guard hook enforces it"
                    )
                    ch_suggestion = "Create a PreToolUse or UserPromptSubmit hook to trigger or enforce this skill instead of rewriting its frontmatter"
                    ch_frontmatter = dict(inv)
                elif fm_qual == "strong" and inv.get("has_guard_hook"):
                    guards = [str(g) for g in (inv.get("guard_hooks") or []) if str(g).strip()]
                    g_str = ", ".join(guards[:3])
                    fm_desc = f"strong SKILL.md frontmatter ({words} words with trigger cues)" if words else "strong SKILL.md frontmatter"
                    reasons.append(f"{fp}% nudged loads{cp_note} despite {fm_desc} and guard hook ({g_str or 'configured'})")
                    suggestions.append(
                        f"tune existing guard hook ({g_str}) or add this skill to subagent briefs instead of rewriting frontmatter"
                        if g_str else
                        "tune existing guard hook or add this skill to subagent briefs instead of rewriting frontmatter"
                    )
                    attach_fm = True
                else:
                    if fm_qual == "weak":
                        cues_txt = "with trigger cues" if inv.get("has_trigger_cues") else "no trigger cues"
                        fm_note = f" (SKILL.md frontmatter description is weak: {words} words, {cues_txt})"
                        attach_fm = True
                    elif fm_qual == "missing":
                        fm_note = " (SKILL.md frontmatter description is missing)"
                        attach_fm = True
                    else:
                        fm_note = ""
                    reasons.append(
                        f"{fp}% nudged loads{cp_note}{fm_note}"
                        if high_nudge else
                        f"{demand_blocks} guard-hook demand(s){cp_note}{fm_note}"
                    )
                    suggestions.append("tighten frontmatter description trigger keywords")
            tax = safe_float(row.get("estimated_context_tax_tokens"), 0.0)
            if tax >= 50_000_000:
                sz = safe_int((skill_sizes or {}).get(sk), 0)
                sz_note = f" (SKILL.md is {sz / 1024.0:.1f} KB)" if sz > 0 else ""
                reasons.append(f"{_fmt_tok(tax)} skill overhead tokens{sz_note}{cp_note}")
                suggestions.append("trim SKILL.md and move detailed tables/procedures into references/")
            err_rate = safe_float(row.get("error_rate_per_session"), 0.0)
            if not is_review_diag and mined >= need and err_rate >= 2.0:
                med_err = row.get("median_errors_per_session")
                max_share = row.get("max_session_error_share_pct")
                aff_n = row.get("affected_error_sessions")
                med_f = safe_float(med_err, 0.0) if med_err is not None else None
                is_outlier_driven = (
                    med_f is not None
                    and max_share is not None
                    and (
                        (med_f < 1.5 and ((aff_n is not None and safe_int(aff_n, 0) < 3) or safe_float(max_share, 0.0) >= 60.0))
                        or (med_f < 1.0 and aff_n is not None and (safe_int(aff_n, 0) / float(max(1, mined))) < 0.35)
                    )
                )
                all_ev_fails = _top_skill_failures(failure_evidence, sk, limit=None)
                by_sk_totals = failure_evidence.get("by_skill_totals") if isinstance(failure_evidence, dict) else None
                bt = by_sk_totals.get(sk) if isinstance(by_sk_totals, dict) else None
                if isinstance(bt, dict):
                    tot_ev = max(0, safe_int(bt.get("total"), 0))
                    rec_edit_ev = min(tot_ev, max(0, safe_int(bt.get("recovered_edit"), 0)))
                else:
                    tot_ev = sum(e["count"] for e in all_ev_fails)
                    rec_edit_ev = sum(e["recovered"] for e in all_ev_fails if e["category"] == "Edit Failed")
                is_recovered_edit_only = tot_ev > 0 and (rec_edit_ev / float(tot_ev)) >= 0.80
                top_ev_fails = all_ev_fails[:2]
                is_low_med_recovered_edit = (
                    med_f is not None
                    and med_f < 1.0
                    and bool(top_ev_fails)
                    and all(e["category"] == "Edit Failed" and e["recovered"] >= e["count"] for e in top_ev_fails)
                )
                if not is_outlier_driven and not is_recovered_edit_only:
                    med_note = f" (median {safe_float(med_err, 0.0):.1f})" if med_err is not None else ""
                    reasons.append(f"{err_rate:.2f} errors/session{med_note}{cp_note}")
                    sugg = _dominant_error_suggestion(all_ev_fails)
                    if is_low_med_recovered_edit and sugg == _ERROR_CATEGORY_SUGGESTIONS["Edit Failed"]:
                        sugg = _DEFAULT_ERROR_SUGGESTION
                    suggestions.append(sugg)
            redirs = safe_float(row.get("redirect_interjections"), 0.0)
            if not is_review_diag and mined >= need and redirs >= need and (redirs / float(mined)) >= 0.30:
                reasons.append(f"{redirs:g} goal-redirect interjections ({redirs / float(mined):.2f}/sess){cp_note}")
                suggestions.append("add a concise pre-flight checklist so the agent stays on goal")
        if safe_int(row.get("papercut_open"), 0) > 0:
            reasons.append(f"{safe_int(row.get('papercut_open'), 0)} open papercut issue(s)")
            suggestions.append("resolve open papercut issues tied to this skill")
        wr = row.get("eval_win_rate")
        nb = row.get("eval_noise_band")
        pr = row.get("eval_pass_rate")
        if wr is not None:
            wr_f = safe_float(wr, 0.0)
            nb_f = safe_float(nb, 0.0) if nb is not None else 0.0
            if wr_f < 0.4 and (wr_f + nb_f) < 0.5:
                if allow_remove and not suppress_operational:
                    add(
                        "remove",
                        sk,
                        f"Blind A/B eval win rate {round(wr_f * 100)}% (±{round(nb_f * 100)}% noise) underperformed stripped baseline.",
                        "Rewrite from scratch or retire this skill and re-run scripts/replay-eval.sh.",
                    )
                    continue
                reasons.append(
                    f"Blind A/B eval win rate {round(wr_f * 100)}% (±{round(nb_f * 100)}% noise) underperformed stripped baseline"
                )
                suggestions.append("rewrite from scratch or re-run scripts/replay-eval.sh across full scope")
            elif nb_f >= 0.5:
                pr_note = f"; deterministic pass rate {round(safe_float(pr, 0.0) * 100)}%" if pr is not None else ""
                reasons.append(f"A/B judge noise ±{round(nb_f * 100)}% is too high{pr_note}")
                suggestions.append("re-run replay-eval.sh judge with a stronger model (e.g., Sonnet/Opus)")
            elif wr_f <= 0.5 or wr_f <= nb_f:
                reasons.append(f"A/B win rate {round(wr_f * 100)}% (±{round(nb_f * 100)}% noise) inconclusive")
                suggestions.append("sharpen skill instructions or expand eval edge cases")
        dom = pareto_dom_by_skill.get(sk) if not suppress_operational else None
        if dom:
            peers = ", ".join(dom.get("dominated_by") or [])
            st = dom.get("stratum") or ""
            qs = dom.get("quality_source") or ""
            grp = f"{st} ({qs})" if (st and qs and st != qs) else (st or qs)
            reasons.append(
                f"Strictly Pareto-dominated in {grp} "
                f"by {peers} (eff={dom.get('effectiveness'):.2f}, ov={dom.get('overhead_per_load', 0)/1e6:.2f}M/load, "
                f"fric={dom.get('friction_per_load'):.2f})"
            )
            suggestions.append(f"trim overhead or reduce friction to reach the frontier defined by {peers}")
        if wants_create_hook and sk not in regressed_skills:
            ev_fails = _top_skill_failures(failure_evidence, sk, limit=2)
            all_reasons = [ch_reason] + reasons
            all_suggestions = list(dict.fromkeys([ch_suggestion] + suggestions))
            add(
                "create_hook",
                sk,
                "; ".join(all_reasons) + ".",
                "; ".join(all_suggestions) + ".",
                frontmatter=ch_frontmatter,
                evidence_failures=ev_fails or None,
            )
        elif reasons:
            ev_fails = _top_skill_failures(failure_evidence, sk, limit=2)
            s_joined = "; ".join(dict.fromkeys(suggestions))
            s_joined = (s_joined[:1].upper() + s_joined[1:]) if s_joined else ""
            add(
                "modify",
                sk,
                "; ".join(reasons) + ".",
                s_joined + ".",
                evidence_failures=ev_fails or None,
                frontmatter=dict(inv) if (attach_fm and inv) else None,
            )

    # 1a. Inventory-only skills with repeated guard-hook demands and no guard hook configured.
    for sk, inv in sorted(skill_inv.items()):
        if not sk or sk in seen_table_skills or sk in regressed_skills or not isinstance(inv, dict):
            continue
        cp_inv = cp_skills.get(sk)
        if isinstance(cp_inv, dict) and cp_inv.get("verdict") == "awaiting_data":
            continue
        demand_blocks = safe_int(inv.get("hook_demand_blocks"), 0)
        if demand_blocks < 3 or inv.get("has_guard_hook"):
            continue
        fm_qual = str(inv.get("frontmatter_quality") or "").strip().lower()
        words = safe_int(inv.get("description_words"), 0)
        ev_fails = _top_skill_failures(failure_evidence, sk, limit=2)
        if fm_qual == "strong":
            fm_desc = f"strong SKILL.md frontmatter ({words} words with trigger cues)" if words else "strong SKILL.md frontmatter"
            add(
                "create_hook",
                sk,
                f"{demand_blocks} guard-hook demand(s) despite {fm_desc}; no trigger/guard hook enforces it.",
                "Create a PreToolUse or UserPromptSubmit hook to trigger or enforce this skill instead of rewriting its frontmatter.",
                frontmatter=dict(inv),
                evidence_failures=ev_fails or None,
            )
        else:
            cues_txt = "with trigger cues" if inv.get("has_trigger_cues") else "no trigger cues"
            fm_note = (
                f" (SKILL.md frontmatter description is weak: {words} words, {cues_txt})"
                if fm_qual == "weak"
                else (" (SKILL.md frontmatter description is missing)" if fm_qual == "missing" else "")
            )
            add(
                "modify",
                sk,
                f"{demand_blocks} guard-hook demand(s){fm_note}.",
                "Tighten frontmatter description trigger keywords.",
                frontmatter=dict(inv),
                evidence_failures=ev_fails or None,
            )

    # 1b. POST-PUSH PR REVIEW ESCAPES: surface real post-push catches ahead of generic backlog items.
    if isinstance(review_escapes, dict) and safe_int(review_escapes.get("prs_reviewed"), 0) > 0:
        timing_p1 = safe_int(review_escapes.get("timing_noise_p1"), 0)
        rep_timing = safe_int(review_escapes.get("prs_with_repeat_p1_timing"), 0)
        if timing_p1 >= 3 or rep_timing >= 2:
            add(
                "modify",
                "PR reviewer / CI timing",
                f"{timing_p1} CI-pending/sandbox P1(s) ({rep_timing} repeat-P1 PRs) fired before live CI completed.",
                "Have your PR reviewer wait for required CI checks (or mark pending CI non-blocking) so real defects are not buried under timing noise.",
            )
        rev_repos = [str(r).strip() for r in (review_escapes.get("repos") or []) if str(r).strip()]
        emitted_cats = 0
        for crow in (review_escapes.get("by_category") or []):
            if emitted_cats >= 3:
                break
            cat = str(crow.get("category") or "general").strip() or "general"
            if cat.lower() == "general":
                continue
            p0 = safe_int(crow.get("p0"), 0)
            p1 = safe_int(crow.get("p1"), 0)
            p2 = safe_int(crow.get("p2"), 0)
            cnt = p0 + p1 + p2
            if cnt >= 2:
                pr_refs = [str(r).strip() for r in (crow.get("pr_refs") or []) if str(r).strip()]
                prs_lbl = ", ".join(pr_refs[:4]) if pr_refs else ", ".join(f"#{n}" for n in (crow.get("prs") or [])[:4])
                sev_lbl = f"{p0} P0, {p1} P1, {p2} P2" if p0 > 0 else f"{p1} P1, {p2} P2"
                cat_repos = [str(r).strip() for r in (crow.get("repos") or []) if str(r).strip()] or rev_repos
                repo_str = _fmt_top_repos(cat_repos, limit=2)
                files_list = [str(f).strip() for f in (crow.get("files") or [])[:3] if str(f).strip()]
                files_bit = f"; files: {', '.join(files_list)}" if files_list else ""
                repo_bit = f" in {repo_str}" if (repo_str and files_list) else ""
                hint_txt = str(crow.get("hint") or "Add a pre-push check targeting this defect class.").strip()
                if hint_txt:
                    hint_txt = hint_txt[0].upper() + hint_txt[1:]
                    if not hint_txt.endswith("."):
                        hint_txt += "."
                add(
                    "modify",
                    f"pre-push guard ({cat})",
                    f"{cnt} post-push review catch(es) in '{cat}'{repo_bit} ({sev_lbl}; PRs {prs_lbl}{files_bit}).",
                    hint_txt,
                    repo=repo_str or None,
                    location=(f"Repo: {repo_str}" if repo_str else None),
                    review_category=cat,
                )
                emitted_cats += 1
        unans_pct = review_escapes.get("unanswered_pct")
        unres_m = safe_int(review_escapes.get("threads_unresolved_on_merged"), 0)
        if (unans_pct is not None and safe_float(unans_pct, 0.0) >= 40.0 and safe_int(review_escapes.get("threads_total"), 0) >= 5) or unres_m >= 5:
            unans_repos = [str(r).strip() for r in (review_escapes.get("unanswered_repos") or []) if str(r).strip()] or rev_repos
            unans_repo_lbl = _fmt_top_repos(unans_repos, limit=2)
            repo_in = f" in {unans_repo_lbl}" if unans_repo_lbl else ""
            add(
                "create",
                "pre-push unanswered-thread guard",
                f"{unans_pct}% of inline PR review threads{repo_in} got zero replies ({unres_m} still open after merge).",
                "Reply to and resolve every open PR review thread before pushing or merging; optionally block a second git push via hook while P0/P1 threads remain unanswered.",
                repo=unans_repo_lbl or None,
                location=(f"Repo: {unans_repo_lbl}" if unans_repo_lbl else None),
            )

    # 2. CREATE: active repos with many skill-less MAIN sessions + unattributed friction (skip repos with established kits).
    for r in repos:
        repo = r["repo"]
        if repo in _SYNTHETIC_REPOS:
            continue
        has_main_unattr = "unattributed_main_sessions" in r
        unattr = safe_int(r.get("unattributed_main_sessions"), 0) if has_main_unattr else safe_int(r.get("unattributed_sessions"), 0)
        main_s = safe_int(r.get("main_sessions"), unattr)
        # Skip repos that already have an active skill kit covering >=65% of main sessions.
        if has_main_unattr and len(r.get("top_skills") or []) >= 3 and main_s > 0 and (float(unattr) / float(main_s)) < 0.35:
            continue
        has_unattr = any(k in r for k in ("unattributed_main_errors", "unattributed_errors", "unattributed_redirects", "unattributed_debugging"))
        if has_main_unattr and "unattributed_main_errors" in r:
            un_errs = safe_int(r.get("unattributed_main_errors"), 0)
            red = safe_int(r.get("unattributed_redirects"), 0)
            dbg = safe_int(r.get("unattributed_debugging"), 0)
        elif has_unattr:
            un_errs = safe_int(r.get("unattributed_errors"), 0)
            red = safe_int(r.get("unattributed_redirects"), 0)
            dbg = safe_int(r.get("unattributed_debugging"), 0)
        elif safe_int(r.get("total_sessions"), unattr) == unattr:
            un_errs = safe_int(r.get("errors"), 0)
            red = safe_int((r.get("interjection_reasons") or {}).get("redirect_goal"), 0)
            dbg = safe_int((r.get("interjection_reasons") or {}).get("debugging"), 0)
        else:
            un_errs, red, dbg = 0, 0, 0
        sess_lbl = "main sessions" if has_main_unattr else "sessions"
        if unattr >= 10 and ((un_errs >= 20 and (float(un_errs) / float(unattr)) >= 0.5) or (red + dbg) >= 5):
            add(
                "create",
                f"{repo} workflow skill",
                f"{unattr} {sess_lbl} in {repo} ran with no skill loaded ({un_errs:,} tool errors, {red} goal-redirects, {dbg} debugging follow-ups).",
                f"Create a concise workflow skill or repo overlay for {repo} covering its build/test commands and common pitfalls.",
            )
    un_red = safe_float(unattributed_reasons.get("redirect_goal"), 0.0)
    un_dbg = safe_float(unattributed_reasons.get("debugging"), 0.0)
    if un_red >= 10:
        add(
            "create",
            "guardrail rule / skill for unattributed goal-redirects",
            f"{un_red:g} goal-redirect follow-ups occurred without an active skill (in skill-free sessions or before any skill loaded).",
            "Review those steered sessions and codify the recurring checklist in AGENTS.md or a new skill.",
        )
    elif un_dbg >= 15:
        add(
            "create",
            "debugging playbook for unattributed sessions",
            f"{un_dbg:g} debugging follow-ups occurred without an active skill (in skill-free sessions or before any skill loaded).",
            "Ensure your debugging skill triggers automatically or add repo-specific troubleshooting commands to AGENTS.md.",
        )

    # 3. REMOVE / RETIRE: user/project skills with zero loads across a >=14-day unfiltered window.
    # Never recommend removing harness-managed .system / builtin skills.
    if allow_remove:
        unused = sorted(
            sk for sk in (skill_sizes or {})
            if sk not in used_skills and not (skill_locs.get(sk) or {}).get("is_system")
        )
        for sk in unused[:5]:
            sz = safe_int(skill_sizes.get(sk), 0)
            add(
                "remove",
                sk,
                f"0 loads across this {days_active}-day window ({sz:,} bytes on disk; description still consumes prompt tokens every turn).",
                "Confirm if this skill is seasonal/rare; otherwise retire or merge it to cut always-loaded description overhead.",
            )
    return recs[:12]


def render_repo_activity_section(agg):
    """Render the unified Activity by Repository card (sessions, errors, git churn, PR reviews, skills)."""
    repos = agg.get("repositories") or []
    if not repos:
        return ""
    top_bars = repos[:8]
    mx = max((r["total_sessions"] for r in top_bars), default=1) or 1
    bars = ['<div class="bar-head"><span>Repository</span><span>Sessions</span></div>']
    for r in top_bars:
        pct = (float(r["total_sessions"]) / float(mx)) * 100.0
        bars.append(
            f'<div class="bar-row">'
            f'<div class="bar-label" title="{_e(r["repo"])}">{_e(r["repo"])}</div>'
            f'<div class="bar-track"><div class="bar-fill" style="width:{pct:.1f}%;background:var(--evidence)"></div></div>'
            f'<div class="bar-value">{r["total_sessions"]:,}</div></div>'
        )

    meta = agg.get("meta") if isinstance(agg.get("meta"), dict) else {}

    def _entry_ident(d):
        return str(
            d.get("github_slug") or d.get("canonical_id") or d.get("path") or d.get("name") or ""
        ).strip().lower()

    git_by_exact = {}
    git_by_short = defaultdict(list)
    git_short_seen = defaultdict(set)
    short_to_slugs = defaultdict(set)
    for g in (meta.get("repos") or []):
        if not isinstance(g, dict) or g.get("unreadable"):
            continue
        g_slug = str(g.get("github_slug") or "").strip().lower()
        g_cid = str(g.get("canonical_id") or "").strip().lower()
        g_name = str(g.get("name") or "").strip().lower()
        if g_slug:
            git_by_exact.setdefault(g_slug, g)
            short_to_slugs[g_slug.split("/")[-1].strip()].add(g_slug)
        if g_cid and (g_cid != g_name or "/" in g_cid or ":" in g_cid):
            git_by_exact.setdefault(g_cid, g)
        if g_name:
            ident = _entry_ident(g)
            if ident not in git_short_seen[g_name]:
                git_short_seen[g_name].add(ident)
                git_by_short[g_name].append(g)

    resolved_by_exact = {}
    resolved_by_short = defaultdict(list)
    res_short_seen = defaultdict(set)
    for rr in (meta.get("resolved_repos") or []):
        if not isinstance(rr, dict):
            continue
        r_slug = str(rr.get("github_slug") or "").strip().lower()
        r_cid = str(rr.get("canonical_id") or "").strip().lower()
        r_name = str(rr.get("name") or "").strip().lower()
        if r_slug:
            resolved_by_exact.setdefault(r_slug, rr)
            short_to_slugs[r_slug.split("/")[-1].strip()].add(r_slug)
        if r_cid and (r_cid != r_name or "/" in r_cid or ":" in r_cid):
            resolved_by_exact.setdefault(r_cid, rr)
        if r_name:
            ident = _entry_ident(rr)
            if ident not in res_short_seen[r_name]:
                res_short_seen[r_name].add(ident)
                resolved_by_short[r_name].append(rr)

    rev = agg.get("review_escapes") if isinstance(agg.get("review_escapes"), dict) else {}
    by_repo_rev = rev.get("by_repo") if isinstance(rev.get("by_repo"), dict) else {}
    rev_by_slug = {str(k).strip().lower(): v for k, v in by_repo_rev.items() if isinstance(v, dict)}
    short_to_revs = defaultdict(list)
    for rslug, rv in by_repo_rev.items():
        if isinstance(rv, dict):
            rslug_low = str(rslug).strip().lower()
            sname = str(rv.get("short_name") or rslug_low.split("/")[-1]).strip().lower()
            if sname:
                short_to_revs[sname].append(rv)
                if rslug_low:
                    short_to_slugs[sname].add(rslug_low)

    cov = (
        rev.get("coverage")
        if isinstance(rev.get("coverage"), dict)
        else (meta.get("github_coverage") if isinstance(meta.get("github_coverage"), dict) else {})
    )
    synced_slugs = {str(s).strip().lower() for s in (cov.get("synced_github_repos") or []) if str(s or "").strip()}
    synced_slugs.update(str(s).strip().lower() for s in (rev.get("repos") or []) if str(s or "").strip())
    for raw_s in list(synced_slugs) + [
        str(x).strip().lower() for x in (cov.get("active_github_repos") or []) if str(x or "").strip()
    ]:
        sn = raw_s.split("/")[-1].strip()
        if sn:
            short_to_slugs[sn].add(raw_s)

    ambiguous_shorts = {
        sname
        for sname in (set(git_by_short) | set(resolved_by_short) | set(short_to_revs) | set(short_to_slugs))
        if (
            len(git_by_short.get(sname, ())) > 1
            or len(resolved_by_short.get(sname, ())) > 1
            or len(short_to_revs.get(sname, ())) > 1
            or len(short_to_slugs.get(sname, ())) > 1
        )
    }

    trows = []
    for r in repos[:12]:
        rname = str(r.get("repo") or "")
        rlow = rname.strip().lower()
        row_slug = str(r.get("github_slug") or "").strip().lower()
        row_cid = str(r.get("canonical_id") or "").strip().lower()
        is_ambiguous_short = rlow in ambiguous_shorts

        res_info = (
            (resolved_by_exact.get(row_slug) if row_slug else None)
            or (resolved_by_exact.get(row_cid) if row_cid else None)
            or resolved_by_exact.get(rlow)
        )
        if res_info is None and not is_ambiguous_short:
            res_cands = resolved_by_short.get(rlow) or []
            if len(res_cands) == 1:
                res_info = res_cands[0]

        gh_slug = str((res_info or {}).get("github_slug") or r.get("github_slug") or "").strip()
        res_cid = str((res_info or {}).get("canonical_id") or row_cid or "").strip().lower()

        git_info = (
            (git_by_exact.get(gh_slug.lower()) if gh_slug else None)
            or (git_by_exact.get(res_cid) if res_cid else None)
            or git_by_exact.get(rlow)
        )
        if git_info is None and not is_ambiguous_short:
            git_cands = git_by_short.get(rlow) or []
            if len(git_cands) == 1:
                git_info = git_cands[0]

        if git_info is not None:
            g_commits = safe_int(git_info.get("commits"), 0)
            g_add = safe_int(git_info.get("added"), 0)
            g_del = safe_int(git_info.get("deleted"), 0)
            churn_cell = f"{g_commits:,} (+{g_add:,}/-{g_del:,})"
        else:
            churn_cell = "—"

        rv_match = (rev_by_slug.get(gh_slug.lower()) if gh_slug else None) or rev_by_slug.get(rlow)
        if rv_match is None and rlow not in _SYNTHETIC_REPOS and not is_ambiguous_short:
            cands = short_to_revs.get(rlow) or []
            if len(cands) == 1:
                rv_match = cands[0]

        if isinstance(rv_match, dict):
            rk = rv_match.get("kpis") if isinstance(rv_match.get("kpis"), dict) else {}
            r_prs = safe_int(rk.get("prs_reviewed"), 0)
            r_esc = safe_int(rk.get("prs_with_real_escapes"), 0)
            r_pct = rk.get("escape_rate_pct")
            prs_rev_cell = f"{r_prs:,}"
            prs_bug_cell = f"{r_esc:,} ({r_pct:.1f}%)" if r_pct is not None else f"{r_esc:,}"
        elif gh_slug:
            if gh_slug.lower() in synced_slugs:
                prs_rev_cell = "0"
                prs_bug_cell = "0"
            else:
                prs_rev_cell = '<span class="meta-sub">not synced yet</span>'
                prs_bug_cell = "—"
        else:
            prs_rev_cell = "—"
            prs_bug_cell = "—"

        skills_str = ", ".join(r.get("top_skills") or []) if r.get("top_skills") else "none"
        repo_title = f' title="{_e(gh_slug)}"' if gh_slug else ""
        trows.append(
            f'<tr><td><code{repo_title}>{_e(rname)}</code></td>'
            f'<td class="num">{safe_int(r.get("main_sessions"), 0):,} / {safe_int(r.get("total_sessions"), 0):,}</td>'
            f'<td class="num">{safe_int(r.get("errors"), 0):,}</td>'
            f'<td class="num mono">{_e(churn_cell)}</td>'
            f'<td class="num">{prs_rev_cell}</td>'
            f'<td class="num">{_e(prs_bug_cell)}</td>'
            f'<td>{_e(skills_str)}</td></tr>'
        )
    return (
        '<div class="chart-card" id="section-repo-activity" style="overflow-x:auto">'
        '<div class="chart-title">Activity by Repository</div>'
        '<details class="note"><summary>How to read</summary><p>'
        'Unified per-repository view combining session volume, tool errors, git commits &amp; churn, '
        'post-push PR review catches, and top skills. Git worktrees and Claude worktree paths are grouped under their parent repo.'
        '</p></details>'
        + "\n".join(bars)
        + '<div class="table-scroll"><table style="margin-top:14px"><thead><tr>'
        '<th>Repository</th>'
        '<th class="num" title="Main user chats / total chats including subagents">Sessions (Main / Total)</th>'
        '<th class="num">Tool Errors</th>'
        '<th class="num">Commits &amp; Churn</th>'
        '<th class="num">PRs Reviewed</th>'
        '<th class="num">PRs With Bugs Caught</th>'
        '<th>Top Skills</th>'
        '</tr></thead><tbody>'
        + "".join(trows)
        + '</tbody></table></div></div>'
    )


def render_interjection_reasons_card(agg):
    """Render Why You Interjected (Follow-Up Intent) bar chart + reading guide."""
    reasons = (agg.get("charts") or {}).get("interjection_reasons") or {}
    if not reasons or not any(safe_int(v, 0) > 0 for v in reasons.values()):
        return (
            '<div class="chart-card">'
            '<div class="chart-title">Why You Interjected (Follow-Up Intent)</div>'
            '<div class="card-hint">No follow-up prompts classified in this window.</div></div>'
        )
    items = sorted(((k, safe_int(v, 0)) for k, v in reasons.items() if safe_int(v, 0) > 0), key=lambda kv: (-kv[1], kv[0]))
    total = sum(v for _, v in items) or 1
    mx = items[0][1] or 1
    rows = ['<div class="bar-head"><span>Why you stepped in</span><span>Follow-ups</span></div>']
    for k, v in items:
        lbl = INTERJECTION_LABELS.get(k, k.replace("_", " ").title())
        pct = (float(v) / float(mx)) * 100.0
        share = round(100.0 * v / total)
        rows.append(
            f'<div class="bar-row">'
            f'<div class="bar-label" style="width:205px" title="{_e(lbl)}">{_e(lbl)}</div>'
            f'<div class="bar-track"><div class="bar-fill" style="width:{pct:.1f}%;background:var(--direction)"></div></div>'
            f'<div class="bar-value" style="width:82px">{v:,} ({share}%)</div></div>'
        )
    return (
        '<div class="chart-card">'
        '<div class="chart-title">Why You Interjected (Follow-Up Intent)</div>'
        '<details class="note"><summary>How to read</summary><p>'
        'Every follow-up prompt (turn #2 and later) is classified locally, without storing raw prompt text. '
        'Redirecting goal means the agent drifted or skipped a step, the strongest signal to tighten a skill. '
        'Debugging means an error forced intervention. Thinking and Q&amp;A means deliberate design discussion. '
        'Adding scope means chaining new work. Approving means confirming next steps.'
        '</p></details>'
        + "\n".join(rows)
        + '</div>'
    )


def _render_skill_rec_proof(rec):
    """Render compact HTML-escaped failure/frontmatter proof strip for a skill recommendation."""
    parts = []
    for f in (rec.get("evidence_failures") or ())[:2]:
        if not isinstance(f, dict):
            continue
        cmd = str(f.get("command") or "").strip()
        rsn = str(f.get("reason") or "").strip()
        cnt = safe_int(f.get("count"), 0)
        rec_n = safe_int(f.get("recovered"), 0)
        if not cmd or cnt <= 0:
            continue
        if rsn:
            parts.append(f"<code>{_e(cmd)}</code>: {_e(rsn)} ({cnt}&times;, {rec_n} recovered)")
        else:
            parts.append(f"<code>{_e(cmd)}</code> ({cnt}&times;, {rec_n} recovered)")
    fm = rec.get("frontmatter") if isinstance(rec.get("frontmatter"), dict) else None
    if fm and fm.get("frontmatter_quality"):
        qual = str(fm.get("frontmatter_quality") or "unknown")
        words = safe_int(fm.get("description_words"), 0)
        cues = "trigger cues" if fm.get("has_trigger_cues") else "no trigger cues"
        guards = [str(g) for g in (fm.get("guard_hooks") or ()) if str(g).strip()]
        guard_txt = (
            f"guard: {', '.join(guards[:2])}"
            if guards
            else ("guard configured" if fm.get("has_guard_hook") else "no guard hook")
        )
        parts.append(f"frontmatter: {_e(qual)} ({words}w, {_e(cues)}; {_e(guard_txt)})")
    return f'<div class="rec-proof">{" &middot; ".join(parts)}</div>' if parts else ""


def render_skill_recommendations_card(agg):
    """Render Recommended Skill Actions (Create / Create Hook / Modify / Remove) card."""
    recs = agg.get("skill_recommendations") or []
    if not recs:
        return ""
    rows = []
    for r in recs:
        act = str(r.get("action") or "modify").lower()
        if act == "create_hook":
            cls = "act-create_hook rec-action-create_hook"
            label = "CREATE HOOK"
        elif act == "create":
            cls = "act-create"
            label = "CREATE"
        elif act == "remove":
            cls = "act-remove"
            label = "REMOVE"
        else:
            cls = "act-modify"
            label = act.upper()
        proof_html = _render_skill_rec_proof(r)
        loc_parts = []
        if r.get("location"):
            loc_parts.append(_e(r["location"]))
        if r.get("location_path"):
            loc_parts.append(f'<code>{_e(r["location_path"])}</code>')
        loc_html = f'<div class="card-hint">{" &middot; ".join(loc_parts)}</div>' if loc_parts else ""
        rows.append(
            f'<tr>'
            f'<td><span class="action-pill {cls}">{_e(label)}</span></td>'
            f'<td><code>{_e(r.get("target"))}</code>{loc_html}</td>'
            f'<td>{_e(r.get("reason"))}{proof_html}</td>'
            f'<td>{_e(r.get("suggestion"))}</td></tr>'
        )
    return (
        '<div class="chart-card" style="overflow-x:auto">'
        '<div class="chart-title">Recommended Skill Actions (Create / Modify / Remove)</div>'
        '<table><thead><tr>'
        '<th>Action</th><th>Skill / Repo Target</th><th>Why (Evidence)</th><th>Suggested Next Step</th>'
        '</tr></thead><tbody>'
        + "".join(rows)
        + '</tbody></table></div>'
    )
