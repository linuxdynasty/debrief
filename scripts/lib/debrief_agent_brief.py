#!/usr/bin/env python3
"""Structured, content-free workflow-optimization brief for downstream agents and humans."""
from debrief_briefing import resolve_briefing
from debrief_common import safe_float, safe_int
from debrief_format import extract_cache_pct, html_escape as _e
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

    def _add_action(priority, kind, target, evidence, action):
        tgt = str(target or "").strip()
        act = str(action or "").strip()
        if not tgt or not act:
            return
        dedupe_key = (kind, tgt.lower(), act[:80].lower())
        if dedupe_key in seen:
            return
        seen.add(dedupe_key)
        priority_actions.append({
            "priority": priority,
            "kind": kind,
            "target": tgt,
            "evidence": str(evidence or "").strip(),
            "action": act,
        })

    # P0: Pareto HEAD regressions + hooks still actively failing now.
    for reg in pareto.get("head_regressions") or []:
        if isinstance(reg, dict):
            _add_action(
                "P0",
                "pareto_regression",
                f"{reg.get('skill', '')} ({reg.get('harness', '')})",
                f"HEAD {reg.get('head_sha', '')} strictly dominated by {', '.join(reg.get('dominated_by') or [])}.",
                "Revert or fix the regressed skill version and re-run replay evals.",
            )

    hooks_rows = [h for h in hh.get("hooks") if isinstance(h, dict)] if isinstance(hh.get("hooks"), list) else []
    for h in hooks_rows:
        if h.get("failing"):
            _add_action(
                "P0",
                "hook_repair",
                h.get("hook"),
                f"Failed {safe_int(h.get('failed'), 0):,} times (last {h.get('last_failed') or 'recent'}; {h.get('top_reason') or 'error'}).",
                "Repair or remove the failing hook script so it stops failing silently on every matching tool call.",
            )

    # P1: Concrete AGENTS.md / role-brief / hook additions synthesized from evidence.
    for rule in syn.get("agents_md_additions") or []:
        if isinstance(rule, dict):
            _add_action(
                "P1",
                "rule_addition",
                rule.get("target") or "AGENTS.md",
                rule.get("why") or "",
                rule.get("snippet") or rule.get("code") or "",
            )

    # P1: Guard-cause upstream fixes (top 3 busiest guards) + slow/looping hooks.
    explained = (
        hook_explanations(hh)
        if isinstance(hh.get("explanations"), list)
        else hook_explanations(hh, rows=hooks_rows)
    )
    for ex in explained[:3]:
        sugs = [str(s).strip() for s in (ex.get("suggestions") or []) if str(s).strip()]
        if sugs:
            _add_action(
                "P1",
                "guard_upstream_fix",
                ex.get("hook"),
                ex.get("because") or "",
                " ".join(sugs[:2]),
            )

    # P1: Model routing safety checks (unchecked irreversible side effects).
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
            _add_action(
                "P1",
                "model_routing_add_check",
                rec.get("target") or f"{rec.get('harness', '')}:{rec.get('model', '')}",
                ev_txt,
                rec.get("suggestion") or "",
            )

    # P1: Real PR review escape defect classes when present.
    if safe_int(rev.get("prs_reviewed"), 0) > 0:
        for crow in (rev.get("by_category") or [])[:3]:
            p1 = safe_int(crow.get("p0"), 0) + safe_int(crow.get("p1"), 0)
            p2 = safe_int(crow.get("p2"), 0)
            if p1 > 0 or p2 >= 2:
                prs = ", ".join(f"#{n}" for n in (crow.get("prs") or [])[:4])
                _add_action(
                    "P1" if p1 > 0 else "P2",
                    "review_escape_guard",
                    f"pre-push check ({crow.get('category', 'general')})",
                    f"{p1} P1 / {p2} P2 real post-push catches across {prs or 'recent PRs'}.",
                    crow.get("hint") or "Add a pre-push check targeting this defect class.",
                )

    # P2: Coaching playbook agent-side fixes + top skill recommendations.
    pb = agg.get("coaching_playbook") if isinstance(agg.get("coaching_playbook"), dict) else {}
    for card in (pb.get("for_agents") if isinstance(pb.get("for_agents"), list) else [])[:4]:
        if isinstance(card, dict):
            _add_action(
                "P2",
                "agent_coaching",
                card.get("title") or "workflow",
                card.get("evidence") or "",
                card.get("action") or "",
            )

    for rec in mr_recs:
        act = str(rec.get("action") or "").strip().lower()
        if act in ("escalate", "investigate", "downgrade"):
            ev_txt = str(rec.get("reason") or "").strip()
            ev_pkt = rec.get("evidence_packet") if isinstance(rec.get("evidence_packet"), dict) else {}
            proof = _format_failure_proof(ev_pkt.get("top_failures"), limit=2)
            if proof:
                ev_txt = f"{ev_txt} Top failures: {proof}." if ev_txt else f"Top failures: {proof}."
            _add_action(
                "P2",
                f"model_routing_{act}",
                rec.get("target") or f"{rec.get('harness', '')}:{rec.get('model', '')}",
                ev_txt,
                rec.get("suggestion") or "",
            )

    for rec in (agg.get("skill_recommendations") if isinstance(agg.get("skill_recommendations"), list) else [])[:6]:
        if isinstance(rec, dict):
            ev_txt = str(rec.get("reason") or "").strip()
            proof = _format_failure_proof(rec.get("evidence_failures"), limit=2)
            if proof:
                ev_txt = f"{ev_txt} Top failures: {proof}." if ev_txt else f"Top failures: {proof}."
            _add_action(
                "P2",
                f"skill_{str(rec.get('action') or 'modify').lower()}",
                rec.get("target") or "",
                ev_txt,
                rec.get("suggestion") or "",
            )

    briefing = resolve_briefing(agg, syn)
    aag_raw = briefing.get("at_a_glance") if isinstance(briefing.get("at_a_glance"), dict) else {}
    aag = {k: _clean_text(aag_raw.get(k)) for k in ("working", "hindering", "quick_wins", "ambitious") if _clean_text(aag_raw.get(k))}

    friction_rems = []
    for f in (syn.get("friction_categories") or [])[:6]:
        if isinstance(f, dict) and (f.get("title") or f.get("remediation")):
            friction_rems.append({
                "title": str(f.get("title") or "").strip(),
                "description": str(f.get("description") or "").strip(),
                "remediation": str(f.get("remediation") or "").strip(),
            })

    hook_brief = None
    hh_sum = hh.get("summary") if isinstance(hh.get("summary"), list) else []
    hh_comp = hh.get("compaction") if isinstance(hh.get("compaction"), dict) else {}
    comp_fail = hh_comp.get("failing_hooks") if isinstance(hh_comp.get("failing_hooks"), list) else []
    if hh_sum or hooks_rows:
        hook_brief = {
            "summary": list(hh_sum),
            "failing_now": [h["hook"] for h in hooks_rows if isinstance(h, dict) and h.get("failing")],
            "retry_loops": [
                {"hook": h["hook"], "loops": safe_int(h.get("retry_loops"), 0), "blocks": safe_int(h.get("blocked"), 0)}
                for h in hooks_rows if isinstance(h, dict) and safe_int(h.get("retry_loops"), 0) > 0
            ],
            "top_slow": [
                {"hook": h["hook"], "timed_out": safe_int(h.get("timed_out"), 0)}
                for h in sorted(hooks_rows, key=lambda r: -safe_int(r.get("timed_out"), 0))[:3]
                if isinstance(h, dict) and safe_int(h.get("timed_out"), 0) > 0
            ],
            "compaction_failing_hooks": [
                str(x).strip()
                for x in comp_fail
                if isinstance(x, (str, int, float)) and not isinstance(x, bool) and str(x).strip()
            ],
        }

    review_brief = None
    if safe_int(rev.get("prs_reviewed"), 0) > 0:
        review_brief = {
            "prs_reviewed": safe_int(rev.get("prs_reviewed"), 0),
            "prs_with_real_escapes": safe_int(rev.get("prs_with_real_escapes"), 0),
            "escape_rate_pct": rev.get("escape_rate_pct"),
            "real_p1": safe_int(rev.get("real_p0"), 0) + safe_int(rev.get("real_p1"), 0),
            "real_p2": safe_int(rev.get("real_p2"), 0),
            "timing_noise_p1": safe_int(rev.get("timing_noise_p1"), 0),
            "unanswered_pct": rev.get("unanswered_pct"),
            "threads_unresolved_on_merged": safe_int(rev.get("threads_unresolved_on_merged"), 0),
            "top_classes": [
                {
                    "category": c.get("category"),
                    "p1": safe_int(c.get("p0"), 0) + safe_int(c.get("p1"), 0),
                    "p2": safe_int(c.get("p2"), 0),
                    "hint": c.get("hint") or "",
                }
                for c in (rev.get("by_category") or [])[:5]
            ],
        }

    routing_brief = None
    if safe_int(mr.get("sessions_analyzed"), 0) > 0 or mr_recs:
        esc = mr.get("escalations") if isinstance(mr.get("escalations"), dict) else {}
        by_sh = [r for r in (mr.get("by_shape_model") or []) if isinstance(r, dict)]
        tot_cf = sum(safe_int(r.get("check_failures"), 0) for r in by_sh)
        tot_cl = sum(safe_int(r.get("check_retry_loops"), 0) for r in by_sh)
        routing_brief = {
            "sessions_analyzed": safe_int(mr.get("sessions_analyzed"), 0),
            "escalation_rate_pct": safe_float(esc.get("escalation_rate_pct"), 0.0),
            "overrouted_frontier_pct": safe_float(mr.get("overrouted_frontier_pct"), 0.0),
            "unchecked_side_effects_count": safe_int(mr.get("unchecked_side_effects_count"), 0),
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

    raw_harnesses = meta.get("harnesses") if isinstance(meta.get("harnesses"), list) and meta.get("harnesses") else sorted(by_h.keys())
    out = {
        "schema_version": 1,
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
            lines.append(f"- [ ] **[{a['priority']} · {a['kind']}] `{a['target']}`**: {a['action']}{ev}")

    hh = b.get("hook_health")
    if hh and hh.get("summary"):
        lines.extend(["", "## Hook Health"])
        for s in hh["summary"]:
            lines.append(f"- {s}")
        if hh.get("compaction_failing_hooks"):
            lines.append(f"- Failing compaction hooks: {', '.join(hh['compaction_failing_hooks'])}")

    rev = b.get("review_escapes")
    if rev:
        lines.extend([
            "",
            "## Post-Push PR Review Escapes",
            (
                f"- **Escape rate:** {rev.get('escape_rate_pct')}% ({rev['prs_with_real_escapes']}/{rev['prs_reviewed']} PRs) | "
                f"{rev['real_p1']} real P1, {rev['real_p2']} real P2 | "
                f"{rev['timing_noise_p1']} CI-timing noise P1 | "
                f"Unanswered threads: {rev.get('unanswered_pct')}% ({rev['threads_unresolved_on_merged']} open at merge)"
            ),
        ])
        for c in rev.get("top_classes") or []:
            lines.append(f"- `{c['category']}` ({c['p1']} P1 / {c['p2']} P2): {c['hint']}")

    mr_b = b.get("model_routing")
    if mr_b:
        cf_s = (
            f" | check failures: {mr_b['check_failures']}"
            + (f" ({mr_b['check_retry_loops']} retry loops)" if mr_b.get("check_retry_loops", 0) > 0 else "")
            if mr_b.get("check_failures", 0) > 0 else ""
        )
        lines.extend([
            "",
            "## Model Routing",
            (
                f"- **Routing summary:** {mr_b['sessions_analyzed']:,} sessions | "
                f"escalation rate {mr_b['escalation_rate_pct']:.1f}% | "
                f"over-routed frontier {mr_b['overrouted_frontier_pct']:.1f}% | "
                f"unchecked fast-tier side effects: {mr_b['unchecked_side_effects_count']}{cf_s}"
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
