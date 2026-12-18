#!/usr/bin/env python3
"""Structured, content-free workflow-optimization brief for downstream agents and humans."""
from debrief_briefing import resolve_briefing
from debrief_common import safe_float, safe_int
from debrief_format import extract_cache_pct, html_escape as _e
from debrief_hook_health import SLOW_MIN
from debrief_hook_report import hook_explanations


def _clean_text(val):
    if isinstance(val, list):
        return " ".join(
            str(x).strip()
            for x in val
            if isinstance(x, (str, int, float)) and not isinstance(x, bool) and str(x).strip()
        )
    if isinstance(val, (str, int, float)) and not isinstance(val, bool):
        return str(val).strip()
    return ""


def _fmt_top_repos(repos, limit=2):
    """Format top count-ordered repos with (+N more) when additional repos exist."""
    items = [str(r).strip() for r in (repos or []) if str(r).strip()]
    if not items:
        return ""
    if len(items) <= limit:
        return ", ".join(items)
    return f"{', '.join(items[:limit])} (+{len(items) - limit} more)"


def _format_failure_proof(items, limit=2):
    """Format up to `limit` top failure signatures as concise plain text."""
    if not isinstance(items, list):
        return ""
    parts = []
    for f in items[:limit]:
        if not isinstance(f, dict):
            continue
        cmd = str(f.get("command") or f.get("tool") or "").strip()
        rsn = str(f.get("reason") or "").strip()
        cnt = safe_int(f.get("count"), 0)
        rec_n = safe_int(f.get("recovered"), 0)
        if not cmd or cnt <= 0:
            continue
        if rsn:
            parts.append(f"{cmd}: {rsn} ({cnt}x, {rec_n} recovered)")
        else:
            parts.append(f"{cmd} ({cnt}x, {rec_n} recovered)")
    return "; ".join(parts)


def build_agent_brief(agg, syn=None):
    """Build a deterministic, content-free optimization payload for downstream agents."""
    agg = agg if isinstance(agg, dict) else {}
    syn = syn if isinstance(syn, dict) else {}
    meta = agg.get("meta") or {}
    by_h = agg.get("by_harness") or {}
    diff = agg.get("diff_from_prev") if isinstance(agg.get("diff_from_prev"), dict) else {}
    hh = agg.get("hook_health") if isinstance(agg.get("hook_health"), dict) else {}
    rev = agg.get("review_escapes") if isinstance(agg.get("review_escapes"), dict) else {}
    pareto = agg.get("pareto") if isinstance(agg.get("pareto"), dict) else {}
    radar = (agg.get("radar_profile") or {}).get("axes") or {}
    rdiff = (diff.get("radar_diff") or {}).get("axes") or {}

    total_sessions = max(0, safe_int(meta.get("total_sessions"), 0))
    top_sessions = max(0, safe_int(meta.get("top_level_sessions"), total_sessions))
    total_errors = sum(safe_int(v.get("errors"), 0) for v in by_h.values() if isinstance(v, dict))
    total_tools = sum(safe_int(v.get("tool_calls"), 0) for v in by_h.values() if isinstance(v, dict))
    total_prompts = sum(safe_int(v.get("prompts"), 0) for v in by_h.values() if isinstance(v, dict))

    radar_out = {}
    for key, entry in radar.items():
        if not isinstance(entry, dict) or entry.get("score") is None:
            continue
        item = {
            "score": round(safe_float(entry.get("score"), 0.0), 4),
            "raw": entry.get("raw") or "",
        }
        d_entry = rdiff.get(key)
        if isinstance(d_entry, dict) and d_entry.get("delta") is not None:
            item["delta"] = round(safe_float(d_entry.get("delta"), 0.0), 4)
        radar_out[key] = item

    # Build unified, deduplicated priority actions for an optimization agent.
    priority_actions = []
    seen = set()

    known_repos = {
        str(r.get("repo") or "").strip().lower(): str(r.get("repo") or "").strip()
        for r in (agg.get("repositories") or [])
        if isinstance(r, dict) and str(r.get("repo") or "").strip()
    }
    rev_repos = [str(r).strip() for r in (rev.get("repos") or []) if str(r).strip()]
    rev_repo_lbl = ", ".join(rev_repos) if (rev_repos and len(rev_repos) <= 2) else (f"{len(rev_repos)} repos" if rev_repos else "")
    unans_repos = [str(r).strip() for r in (rev.get("unanswered_repos") or []) if str(r).strip()]
    unans_repo_lbl = _fmt_top_repos(unans_repos, limit=2) or rev_repo_lbl

    def _infer_guard_repo(text):
        low = str(text or "").lower()
        hits = [orig for lk, orig in known_repos.items() if len(lk) >= 3 and (f"{lk}-" in low or f"/{lk}" in low)]
        return hits[0] if len(set(hits)) == 1 else ""

    _KIND_RUNG = {
        "flow_add_verification": 1,
        "flow_false_green": 1,
        "flow_promote_to_check": 1,
        "model_routing_add_check": 1,
        "review_escape_guard": 1,
        "pareto_regression": 1,
        "flow_script_it": 2,
        "flow_shrink_to_code": 2,
        "hook_repair": 3,
        "guard_upstream_fix": 3,
        "skill_create_hook": 3,
        "rule_addition": 4,
        "agent_coaching": 4,
        "skill_modify": 4,
        "skill_create": 4,
        "skill_remove": 4,
        "model_routing_escalate": 5,
        "model_routing_investigate": 5,
        "model_routing_downgrade": 5,
    }
    _RUNG_LABEL = {
        1: "L1 Check/Gate",
        2: "L2 Script/Make",
        3: "L3 Hook Guard",
        4: "L4 Skill/Rules",
        5: "L5 Model Escalation",
    }

    def _add_action(priority, kind, target, evidence, action, repo="", rung=None):
        tgt, act = str(target or "").strip(), str(action or "").strip()
        if not tgt or not act:
            return
        dedupe_key = (kind, tgt.lower(), act[:80].lower())
        if dedupe_key in seen:
            return
        seen.add(dedupe_key)
        eff_rung = safe_int(rung, _KIND_RUNG.get(kind, 4)) if rung is not None else _KIND_RUNG.get(kind, 4)
        item = {
            "priority": priority,
            "kind": kind,
            "determinism_rung": eff_rung,
            "determinism_rung_label": _RUNG_LABEL.get(eff_rung, "L4 Skill/Rules"),
            "target": tgt,
            "evidence": str(evidence or "").strip(),
            "action": act,
        }
        if str(repo or "").strip():
            item["repo"] = str(repo).strip()
        priority_actions.append(item)

    # Flow Determinism actions (Layer 1-2: checks, scripts, hook/failure promotions, skill shrinking, false-green).
    # PR-category checks are emitted below by review_escape_guard (Layer 1, with per-category repo + PR refs).
    fd = agg.get("flow_determinism") if isinstance(agg.get("flow_determinism"), dict) else {}
    fd_recs = [r for r in (fd.get("recommendations") or []) if isinstance(r, dict)]
    promoted_hooks = set()
    shrunk_skills = set()
    for frec in fd_recs:
        fact = str(frec.get("action") or "").strip().lower()
        if not fact:
            continue
        if fact == "promote_to_check" and frec.get("review_category") and safe_int(rev.get("prs_reviewed"), 0) > 0:
            continue
        fkind = f"flow_{fact}"
        if fact == "promote_to_check" and frec.get("hook_name"):
            promoted_hooks.add(str(frec.get("hook_name")).strip())
        if fact == "shrink_to_code" and frec.get("skill"):
            shrunk_skills.add(str(frec.get("skill")).strip())
        _add_action(
            str(frec.get("priority") or "P2"),
            fkind,
            frec.get("target") or frec.get("repo") or "workflow",
            frec.get("reason") or "",
            frec.get("suggestion") or "",
            repo=str(frec.get("repo") or ""),
            rung=frec.get("rung"),
        )

    # P0: Pareto HEAD regressions + hooks still actively failing now.
    for reg in pareto.get("head_regressions") or []:
        if isinstance(reg, dict):
            dom = ", ".join(reg.get("dominated_by") or [])
            _add_action("P0", "pareto_regression", f"{reg.get('skill', '')} ({reg.get('harness', '')})", f"HEAD {reg.get('head_sha', '')} strictly dominated by {dom}.", "Revert or fix the regressed skill version and re-run replay evals.")

    hooks_rows = [h for h in hh.get("hooks") if isinstance(h, dict)] if isinstance(hh.get("hooks"), list) else []
    for h in hooks_rows:
        if h.get("failing"):
            _add_action("P0", "hook_repair", h.get("hook"), f"Failed {safe_int(h.get('failed'), 0):,} times (last {h.get('last_failed') or 'recent'}; {h.get('top_reason') or 'error'}).", "Repair or remove the failing hook script so it stops failing silently on every matching tool call.")

    # P1: Concrete AGENTS.md / role-brief / hook additions synthesized from evidence.
    for rule in syn.get("agents_md_additions") or []:
        if isinstance(rule, dict):
            _add_action("P1", "rule_addition", rule.get("target") or "AGENTS.md", rule.get("why") or "", rule.get("snippet") or rule.get("code") or "")

    # P1: Guard-cause upstream fixes (top 3 busiest guards) + slow/looping hooks.
    explained = (
        hook_explanations(hh)
        if isinstance(hh.get("explanations"), list)
        else hook_explanations(hh, rows=hooks_rows)
    )
    explained_hooks = set(promoted_hooks)
    for ex in explained[:3]:
        sugs = [str(s).strip() for s in (ex.get("suggestions") or []) if str(s).strip()]
        if sugs:
            hook_name = str(ex.get("hook") or "").strip()
            if hook_name and hook_name in promoted_hooks:
                continue
            if hook_name:
                explained_hooks.add(hook_name)
            g_repo = _infer_guard_repo(f"{ex.get('because') or ''} {' '.join(sugs[:2])}")
            _add_action("P1", "guard_upstream_fix", ex.get("hook"), ex.get("because") or "", " ".join(sugs[:2]), repo=g_repo)

    # P1/P2: Model routing safety checks (unchecked irreversible side effects).
    mr = agg.get("model_routing") if isinstance(agg.get("model_routing"), dict) else {}
    mr_recs = [r for r in mr.get("recommendations") if isinstance(r, dict)] if isinstance(mr.get("recommendations"), list) else []
    for rec in mr_recs:
        act = str(rec.get("action") or "").strip().lower()
        if act == "add_check":
            ev_txt = str(rec.get("reason") or "").strip()
            ev_pkt = rec.get("evidence_packet") if isinstance(rec.get("evidence_packet"), dict) else {}
            proof = _format_failure_proof(ev_pkt.get("top_failures"), limit=2)
            if proof:
                ev_txt = f"{ev_txt} Top failures: {proof}." if ev_txt else f"Top failures: {proof}."
            is_single_heur = (
                str(rec.get("tier_source") or "").lower() == "heuristic"
                and safe_int(rec.get("sessions"), 1) <= 1
                and total_sessions >= 50
                and safe_int(ev_pkt.get("check_failures"), 0) == 0
                and safe_int(ev_pkt.get("review_escapes"), 0) == 0
            )
            _add_action(
                "P2" if is_single_heur else "P1",
                "model_routing_add_check",
                rec.get("target") or f"{rec.get('harness', '')}:{rec.get('model', '')}",
                ev_txt,
                rec.get("suggestion") or "",
                repo=str(rec.get("repo") or ""),
            )

    # P0/P1/P2: Actionable PR review escape defect classes (skip non-actionable 'general' catch-all).
    emitted_escape_targets = set()
    if safe_int(rev.get("prs_reviewed"), 0) > 0:
        esc_added = 0
        for crow in (rev.get("by_category") or []):
            if esc_added >= 3:
                break
            cat = str(crow.get("category") or "general").strip() or "general"
            if cat.lower() == "general":
                continue
            p0, p1, p2 = safe_int(crow.get("p0"), 0), safe_int(crow.get("p1"), 0), safe_int(crow.get("p2"), 0)
            if p0 > 0 or p1 > 0 or p2 >= 2:
                emitted_escape_targets.add(f"pre-push guard ({cat})")
                pr_refs = [str(r).strip() for r in (crow.get("pr_refs") or []) if str(r).strip()]
                prs = ", ".join(pr_refs[:4]) if pr_refs else ", ".join(f"#{n}" for n in (crow.get("prs") or [])[:4])
                sev_lbl = f"{p0} P0 / {p1} P1 / {p2} P2" if p0 > 0 else f"{p1} P1 / {p2} P2"
                cat_repos = [str(r).strip() for r in (crow.get("repos") or []) if str(r).strip()]
                cat_repo_lbl = _fmt_top_repos(cat_repos, limit=2) or rev_repo_lbl
                _add_action(
                    "P0" if p0 > 0 else ("P1" if p1 > 0 else "P2"),
                    "review_escape_guard",
                    f"pre-push check ({cat})",
                    f"{sev_lbl} real post-push catches across {prs or 'recent PRs'}.",
                    crow.get("hint") or "Add a pre-push check targeting this defect class.",
                    repo=cat_repo_lbl,
                )
                esc_added += 1

    # P2: Coaching playbook agent-side fixes + top skill recommendations.
    pb = agg.get("coaching_playbook") if isinstance(agg.get("coaching_playbook"), dict) else {}
    skip_guard_titles = {f"Make {h} fire less" for h in explained_hooks} | {
        f"Highest-leverage skill fix: {t}" for t in emitted_escape_targets
    }
    added_coaching = 0
    for card in (pb.get("for_agents") if isinstance(pb.get("for_agents"), list) else []):
        if added_coaching >= 4:
            break
        if isinstance(card, dict):
            title = str(card.get("title") or "").strip()
            if title in skip_guard_titles:
                continue
            _add_action("P2", "agent_coaching", title or "workflow", card.get("evidence") or "", card.get("action") or "")
            added_coaching += 1

    for rec in mr_recs:
        act = str(rec.get("action") or "").strip().lower()
        if act in ("escalate", "investigate", "downgrade"):
            ev_txt = str(rec.get("reason") or "").strip()
            ev_pkt = rec.get("evidence_packet") if isinstance(rec.get("evidence_packet"), dict) else {}
            esc_cats = ev_pkt.get("escaped_pr_categories") if isinstance(ev_pkt.get("escaped_pr_categories"), dict) else {}
            if esc_cats:
                ec_s = ", ".join(f"{k} ({v})" for k, v in list(esc_cats.items())[:3])
                ev_txt = f"{ev_txt} Escaped PR classes: {ec_s}." if ev_txt else f"Escaped PR classes: {ec_s}."
            proof = _format_failure_proof(ev_pkt.get("top_failures"), limit=2)
            if proof:
                ev_txt = f"{ev_txt} Top failures: {proof}." if ev_txt else f"Top failures: {proof}."
            tgt = rec.get("target") or f"{rec.get('harness', '')}:{rec.get('model', '')}"
            _add_action("P2", f"model_routing_{act}", tgt, ev_txt, rec.get("suggestion") or "")

    for rec in (agg.get("skill_recommendations") if isinstance(agg.get("skill_recommendations"), list) else [])[:6]:
        if isinstance(rec, dict):
            tgt = str(rec.get("target") or "")
            if tgt in emitted_escape_targets or tgt == "pre-push guard (general)":
                continue
            if str(rec.get("action") or "modify").lower() == "modify" and tgt in shrunk_skills:
                continue
            ev_txt = str(rec.get("reason") or "").strip()
            proof = _format_failure_proof(rec.get("evidence_failures"), limit=2)
            if proof:
                ev_txt = f"{ev_txt} Top failures: {proof}." if ev_txt else f"Top failures: {proof}."
            rec_repo = str(rec.get("repo") or "").strip() or (
                unans_repo_lbl
                if tgt == "pre-push unanswered-thread guard"
                else (
                    rev_repo_lbl
                    if tgt.startswith("pre-push ")
                    else (tgt[:-len(" workflow skill")] if tgt.endswith(" workflow skill") else "")
                )
            )
            _add_action("P2", f"skill_{str(rec.get('action') or 'modify').lower()}", tgt, ev_txt, rec.get("suggestion") or "", repo=rec_repo)

    briefing = resolve_briefing(agg, syn)
    aag_raw = briefing.get("at_a_glance") if isinstance(briefing.get("at_a_glance"), dict) else {}
    aag = {k: _clean_text(aag_raw.get(k)) for k in ("working", "hindering", "quick_wins", "ambitious") if _clean_text(aag_raw.get(k))}

    friction_rems = [
        {"title": str(f.get("title") or "").strip(), "description": str(f.get("description") or "").strip(), "remediation": str(f.get("remediation") or "").strip()}
        for f in (syn.get("friction_categories") or [])[:6]
        if isinstance(f, dict) and (f.get("title") or f.get("remediation"))
    ]

    hook_brief = None
    hh_sum = hh.get("summary") if isinstance(hh.get("summary"), list) else []
    hh_comp = hh.get("compaction") if isinstance(hh.get("compaction"), dict) else {}
    comp_fail = hh_comp.get("failing_hooks") if isinstance(hh_comp.get("failing_hooks"), list) else []
    if hh_sum or hooks_rows:
        def _is_resolved_row(h):
            return bool(h.get("resolved_historical") or h.get("verdict") == "resolved_historical")

        stopped_hooks = {
            str(h.get("hook") or "").strip() for h in hooks_rows
            if isinstance(h, dict) and (h.get("failing") is False or _is_resolved_row(h))
        }
        slow_rows = sorted(
            (r for r in hooks_rows if isinstance(r, dict) and safe_int(r.get("timed_out"), 0) >= SLOW_MIN and not _is_resolved_row(r)),
            key=lambda r: (-safe_int(r.get("timed_out"), 0), str(r.get("hook") or "")),
        )
        hook_brief = {
            "summary": list(hh_sum),
            "failing_now": [h["hook"] for h in hooks_rows if isinstance(h, dict) and h.get("failing") and not _is_resolved_row(h)],
            "retry_loops": [
                {"hook": h["hook"], "loops": safe_int(h.get("retry_loops"), 0), "blocks": safe_int(h.get("blocked"), 0)}
                for h in hooks_rows if isinstance(h, dict) and safe_int(h.get("retry_loops"), 0) > 0
            ],
            "top_slow": [{"hook": h["hook"], "timed_out": safe_int(h.get("timed_out"), 0)} for h in slow_rows[:3]],
            "compaction_failing_hooks": [
                str(x).strip() for x in comp_fail
                if isinstance(x, (str, int, float)) and not isinstance(x, bool) and str(x).strip() and str(x).strip() not in stopped_hooks
            ],
        }

    review_brief = None
    if safe_int(rev.get("prs_reviewed"), 0) > 0:
        review_brief = {
            "repos": [str(r).strip() for r in (rev.get("repos") or []) if str(r).strip()],
            "prs_reviewed": safe_int(rev.get("prs_reviewed"), 0),
            "prs_with_real_escapes": safe_int(rev.get("prs_with_real_escapes"), 0),
            "escape_rate_pct": rev.get("escape_rate_pct"),
            "real_p0": safe_int(rev.get("real_p0"), 0),
            "real_p1": safe_int(rev.get("real_p1"), 0),
            "real_p2": safe_int(rev.get("real_p2"), 0),
            "timing_noise_p1": safe_int(rev.get("timing_noise_p1"), 0),
            "unanswered_pct": rev.get("unanswered_pct"),
            "threads_unresolved_on_merged": safe_int(rev.get("threads_unresolved_on_merged"), 0),
            "top_classes": [
                {"category": c.get("category"), "p0": safe_int(c.get("p0"), 0), "p1": safe_int(c.get("p1"), 0), "p2": safe_int(c.get("p2"), 0), "hint": c.get("hint") or ""}
                for c in (rev.get("by_category") or [])[:5]
            ],
        }

    routing_brief = None
    if safe_int(mr.get("sessions_analyzed"), 0) > 0 or mr_recs:
        esc = mr.get("escalations") if isinstance(mr.get("escalations"), dict) else {}
        by_sh = [r for r in (mr.get("by_shape_model") or []) if isinstance(r, dict)]
        tot_cf = sum(safe_int(r.get("check_failures"), 0) for r in by_sh)
        tot_cl = sum(safe_int(r.get("check_retry_loops"), 0) for r in by_sh)
        unck_list = mr.get("unchecked_side_effects") if isinstance(mr.get("unchecked_side_effects"), list) else []
        has_fast_ov = any(
            isinstance(e, dict) and str(e.get("tier_source") or "").strip().lower() == "override"
            for e in unck_list
        ) or any(
            str(r.get("action") or "").upper() == "ADD_CHECK"
            and str(r.get("tier_source") or "").strip().lower() == "override"
            for r in mr_recs
        )
        routing_brief = {
            "sessions_analyzed": safe_int(mr.get("sessions_analyzed"), 0),
            "escalation_rate_pct": safe_float(esc.get("escalation_rate_pct"), 0.0),
            "overrouted_frontier_pct": safe_float(mr.get("overrouted_frontier_pct"), 0.0),
            "unchecked_side_effects_count": safe_int(mr.get("unchecked_side_effects_count"), 0),
            "unchecked_fast_override": has_fast_ov,
            "check_failures": tot_cf,
            "check_retry_loops": tot_cl,
            "recommendations_count": len(mr_recs),
        }
        sh_aud = mr.get("shadow_audit") if isinstance(mr.get("shadow_audit"), dict) else None
        if sh_aud and safe_int(sh_aud.get("total_sampled"), 0) > 0:
            routing_brief["shadow_audit"] = {
                "total_sampled": safe_int(sh_aud.get("total_sampled"), 0),
                "silent_misses": safe_int(sh_aud.get("silent_misses"), 0),
                "silent_miss_rate_pct": safe_float(sh_aud.get("silent_miss_rate_pct"), 0.0),
            }

    flow_brief = None
    fd_kpis = fd.get("summary_kpis") if isinstance(fd.get("summary_kpis"), dict) else {}
    fd_ver = fd.get("verification") if isinstance(fd.get("verification"), dict) else {}
    fd_ec = fd_ver.get("escape_correlation") if isinstance(fd_ver.get("escape_correlation"), dict) else {}
    if safe_int(fd_kpis.get("code_editing_sessions"), 0) > 0 or fd_recs or safe_int(fd_kpis.get("oversized_or_violated_skills_count"), 0) > 0:
        flow_brief = {
            "verification_rate_pct": fd_kpis.get("verification_rate_pct"),
            "code_editing_sessions": safe_int(fd_kpis.get("code_editing_sessions"), 0),
            "verified_after_last_edit": safe_int(fd_kpis.get("verified_after_last_edit"), 0),
            "unverified_finishes": safe_int(fd_kpis.get("unverified_finishes"), 0),
            "unverified_pr_escape_rate_pct": fd_ec.get("unverified_escape_rate_pct"),
            "verified_pr_escape_rate_pct": fd_ec.get("verified_escape_rate_pct"),
            "repeated_chains_count": safe_int(fd_kpis.get("repeated_chains_count"), 0),
            "oversized_skills_count": safe_int(fd_kpis.get("oversized_skills_count"), 0),
            "false_green_sessions": safe_int(fd_kpis.get("false_green_sessions"), 0),
            "false_green_rate_pct": fd_kpis.get("false_green_rate_pct"),
            "unverified_false_greens": safe_int(fd_kpis.get("unverified_false_greens"), 0),
            "weak_check_false_greens": safe_int(fd_kpis.get("weak_check_false_greens"), 0),
        }

    priority_actions.sort(
        key=lambda a: (
            {"P0": 0, "P1": 1, "P2": 2}.get(a.get("priority"), 9),
            safe_int(a.get("determinism_rung"), 4),
        )
    )
    raw_harnesses = meta.get("harnesses") if isinstance(meta.get("harnesses"), list) and meta.get("harnesses") else sorted(by_h.keys())
    out = {
        "schema_version": 1,
        "determinism_hierarchy": [
            "code_check_ci_gate", "script_make_target", "hook_guard", "skill_or_agents_prose", "model_escalation"
        ],
        "window": {
            "from": meta.get("from"),
            "to": meta.get("to"),
            "days_active": max(0, safe_int(meta.get("days_active"), 0)),
            "project": meta.get("project"),
            "harnesses": [
                str(x).strip()
                for x in raw_harnesses
                if isinstance(x, (str, int, float)) and not isinstance(x, bool) and str(x).strip()
            ],
        },
        "coverage": {
            "total_sessions": total_sessions,
            "top_level_sessions": top_sessions,
            "facets_analyzed": max(0, safe_int(meta.get("facets_analyzed"), 0)),
            "prompts": total_prompts,
            "tool_calls": total_tools,
            "errors": total_errors,
            "errors_per_session": round(total_errors / float(total_sessions), 3) if total_sessions else 0.0,
            "cache_hit_pct": extract_cache_pct(agg, as_percent=True, decimals=1),
        },
        "scope_warnings": list(diff.get("scope_warnings")) if isinstance(diff.get("scope_warnings"), list) else [],
        "radar": radar_out,
        "key_insight": _clean_text(briefing.get("key_insight")),
        "at_a_glance": aag,
        "priority_actions": priority_actions[:12],
        "hook_health": hook_brief,
        "review_escapes": review_brief,
        "friction_remediations": friction_rems,
        "not_tracked": list(agg.get("not_tracked") or []),
    }
    if flow_brief is not None:
        out["flow_determinism"] = flow_brief
    if routing_brief is not None:
        out["model_routing"] = routing_brief
    return out


def format_agent_brief_markdown(agg, syn=None):
    """Render a crisp, structured Markdown brief ready to feed to a workflow-optimization agent."""
    b = build_agent_brief(agg, syn)
    w = b["window"]
    cov = b["coverage"]
    span = f"{w.get('from') or '?'} to {w.get('to') or '?'}"
    proj = w.get("project") or "All projects"
    harnesses = ", ".join(w.get("harnesses") or []) or "unknown"
    cache_s = f"{cov['cache_hit_pct']}%" if cov.get("cache_hit_pct") is not None else "n/a"

    lines = [
        f"# Debrief Workflow-Optimization Brief ({span})",
        "",
        f"- **Scope:** {proj} | Harnesses: {harnesses} | {w.get('days_active', 0)} active days",
        (
            f"- **Coverage:** {cov['total_sessions']:,} sessions ({cov['top_level_sessions']:,} main) | "
            f"{cov['facets_analyzed']:,} reviewed | {cov['prompts']:,} prompts | "
            f"{cov['tool_calls']:,} tool calls | {cov['errors']:,} errors ({cov['errors_per_session']:.2f}/sess) | "
            f"cache hit {cache_s}"
        ),
        "- **Determinism Order:** Fix at the lowest layer first — Check/CI Gate > Script/Make Target > Hook Guard > Skill/Rules (<15 KB) > Model Escalation.",
    ]

    if b["scope_warnings"]:
        lines.append(f"- **Diff scope warning:** {'; '.join(b['scope_warnings'])} (treat prev-vs-curr deltas as non-comparable)")

    if b["radar"]:
        axes_s = " | ".join(
            f"{k}: {round(v['score'] * 100)}%" + (f" ({round(v['delta'] * 100):+d}pp)" if "delta" in v else "")
            for k, v in b["radar"].items()
        )
        lines.append(f"- **Trajectory Radar:** {axes_s}")

    if b["key_insight"]:
        lines.extend(["", "## Key Insight", b["key_insight"]])

    if b["priority_actions"]:
        lines.extend(["", "## Prioritized Workflow Changes"])
        for a in b["priority_actions"]:
            ev = f" — *Evidence:* {a['evidence']}" if a["evidence"] else ""
            r_tag = f" [repo: {a['repo']}]" if (a.get("repo") and not w.get("project")) else ""
            rung_tag = f" ({a['determinism_rung_label']})" if a.get("determinism_rung_label") else ""
            lines.append(f"- [ ] **[{a['priority']} · {a['kind']}]{r_tag} `{a['target']}`**{rung_tag}: {a['action']}{ev}")

    fb = b.get("flow_determinism")
    if fb:
        vr_s = f"{fb['verification_rate_pct']:.1f}%" if fb.get("verification_rate_pct") is not None else "n/a"
        fg_s = f"{fb['false_green_sessions']} ({fb['false_green_rate_pct']:.1f}%)" if fb.get("false_green_rate_pct") is not None else "n/a"
        lines.extend([
            "",
            "## Flow Determinism",
            (
                f"- **Checks After Last Edit:** {vr_s} ({fb['verified_after_last_edit']}/{fb['code_editing_sessions']} code chats, "
                f"{fb['unverified_finishes']} unverified) | **Repeated Chains:** {fb['repeated_chains_count']} | "
                f"**Oversized Skills (>15 KB):** {fb['oversized_skills_count']} | **False-Green Chats:** {fg_s}"
            ),
        ])

    hh = b.get("hook_health")
    if hh and hh.get("summary"):
        lines.extend(["", "## Hook Health"])
        for s in hh["summary"]:
            lines.append(f"- {s}")
        if hh.get("compaction_failing_hooks"):
            lines.append(f"- Failing compaction hooks: {', '.join(hh['compaction_failing_hooks'])}")

    rev = b.get("review_escapes")
    if rev:
        rp0 = safe_int(rev.get("real_p0"), 0)
        sev_s = (
            f"{rp0} real P0, {rev['real_p1']} real P1, {rev['real_p2']} real P2"
            if rp0 > 0 else
            f"{rev['real_p1']} real P1, {rev['real_p2']} real P2"
        )
        rev_repos = [str(r).strip() for r in (rev.get("repos") or []) if str(r).strip()]
        rev_scope = (f" ({', '.join(rev_repos)})" if len(rev_repos) <= 2 else f" ({len(rev_repos)} repos)") if (rev_repos and not w.get("project")) else ""
        lines.extend([
            "",
            f"## Post-Push PR Review Escapes{rev_scope}",
            (
                f"- **Escape rate:** {rev.get('escape_rate_pct')}% ({rev['prs_with_real_escapes']}/{rev['prs_reviewed']} PRs) | "
                f"{sev_s} | "
                f"{rev['timing_noise_p1']} CI-timing noise P1 | "
                f"Unanswered threads: {rev.get('unanswered_pct')}% ({rev['threads_unresolved_on_merged']} open at merge)"
            ),
        ])
        for c in rev.get("top_classes") or []:
            cp0 = safe_int(c.get("p0"), 0)
            c_sev = f"{cp0} P0 / {c['p1']} P1 / {c['p2']} P2" if cp0 > 0 else f"{c['p1']} P1 / {c['p2']} P2"
            lines.append(f"- `{c['category']}` ({c_sev}): {c['hint']}")

    mr_b = b.get("model_routing")
    if mr_b:
        cf_s = (
            f" | check failures: {mr_b['check_failures']}"
            + (f" ({mr_b['check_retry_loops']} retry loops)" if mr_b.get("check_retry_loops", 0) > 0 else "")
            if mr_b.get("check_failures", 0) > 0 else ""
        )
        unck_lbl = "unchecked fast-tier side effects" if mr_b.get("unchecked_fast_override") else "unchecked side effects"
        lines.extend([
            "",
            "## Model Routing",
            (
                f"- **Routing summary:** {mr_b['sessions_analyzed']:,} sessions | "
                f"escalation rate {mr_b['escalation_rate_pct']:.1f}% | "
                f"over-routed frontier {mr_b['overrouted_frontier_pct']:.1f}% | "
                f"{unck_lbl}: {mr_b['unchecked_side_effects_count']}{cf_s}"
            ),
        ])
        sh_b = mr_b.get("shadow_audit")
        if isinstance(sh_b, dict) and safe_int(sh_b.get("total_sampled"), 0) > 0:
            lines.append(
                f"- **Shadow rerun audit:** {sh_b['silent_misses']}/{sh_b['total_sampled']} silent misses "
                f"({sh_b['silent_miss_rate_pct']:.1f}%)"
            )

    if b["friction_remediations"]:
        lines.extend(["", "## Recurring Friction Remediations"])
        for f in b["friction_remediations"]:
            rem = f" -> **Fix:** {f['remediation']}" if f["remediation"] else ""
            lines.append(f"- **{f['title']}**: {f['description']}{rem}")

    if b["not_tracked"]:
        lines.extend(["", "## Evidence Caveats (Do Not Over-Claim)"])
        for c in b["not_tracked"]:
            lines.append(f"- {c}")

    return "\n".join(lines) + "\n"


def render_agent_brief_panel(agg, syn=None):
    """Render a compact, collapsible copy-ready Agent Optimization Brief card inside Summary."""
    md = format_agent_brief_markdown(agg, syn)
    brief = build_agent_brief(agg, syn)
    n_actions = len(brief.get("priority_actions") or [])
    count_lbl = f"{n_actions} prioritized action{'' if n_actions == 1 else 's'}"
    return (
        '<details class="agent-brief-card" id="section-agent-brief">'
        '<summary>'
        '<span class="agent-brief-title">Agent Optimization Brief</span>'
        f'<span class="agent-brief-meta">{_e(count_lbl)} &middot; Markdown + embedded JSON</span>'
        '</summary>'
        '<div class="agent-brief-body">'
        '<div class="agent-brief-toolbar">'
        '<p class="agent-brief-hint">Structured summary designed to hand directly to another coding agent to tune your skills, hooks, and <code>AGENTS.md</code>. Also embedded as <code>&lt;script id="debrief-agent-brief"&gt;</code> JSON.</p>'
        '<button class="copy-all-btn" type="button" onclick="copyAgentBrief(this)">Copy Markdown Brief</button>'
        '</div>'
        f'<pre class="agent-brief-pre" id="agent-brief-markdown">{_e(md)}</pre>'
        '</div>'
        '</details>'
    )
