#!/usr/bin/env python3
"""Human-legible terminal summary formatter for /debrief reports."""
import argparse
import json
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from debrief_agent_brief import build_agent_brief, format_agent_brief_markdown
from debrief_briefing import (
    briefing_text as _briefing_text,
    build_fallback_at_a_glance,
    build_fallback_key_insight,
    resolve_briefing,
)
from debrief_common import read_json, safe_float, safe_int
from debrief_format import extract_cache_pct as _extract_cache_pct, fmt_pct

__all__ = [
    "AXIS_SPEC",
    "build_fallback_at_a_glance",
    "build_fallback_key_insight",
    "format_terminal_summary",
    "resolve_briefing",
]

AXIS_SPEC = (
    ("quality", "Outcome Quality"),
    ("trigger", "Trigger Precision"),
    ("reliability", "Reliability"),
    ("alignment", "Goal Alignment"),
    ("efficiency", "Token Efficiency"),
    ("cache", "Cache Efficiency"),
)


def _fmt_num(n):
    v = safe_float(n, 0.0)
    if abs(v) >= 1_000_000_000:
        return f"{v / 1_000_000_000:.2f}B"
    if abs(v) >= 1_000_000:
        return f"{v / 1_000_000:.1f}M"
    if abs(v) >= 10_000:
        return f"{v / 1_000:.1f}k"
    return f"{int(round(v)):,}"


def _axis_score(entry):
    if isinstance(entry, dict):
        return entry.get("score")
    if isinstance(entry, (int, float)):
        return float(entry)
    return None


def _fmt_pct(val):
    return fmt_pct(val, decimals=0, scale_ratio=True, none_str="n/a", width=3)


def _fmt_delta_pct(entry):
    if isinstance(entry, dict):
        val = entry.get("delta")
    elif isinstance(entry, (int, float)):
        val = float(entry)
    else:
        val = None
    if val is None:
        return ""
    pts = round(safe_float(val, 0.0) * 100)
    sign = "+" if pts > 0 else ""
    return f" ({sign}{pts}pp)"


def format_terminal_summary(
    agg, syn=None, report_path=None, latest_path=None, snapshot_path=None, snapshot_reused=False
):
    """Build a concise, scannable plain-text summary of a debrief report."""
    agg = agg if isinstance(agg, dict) else {}
    syn = syn if isinstance(syn, dict) else {}
    meta = agg.get("meta") or {}
    by_h = agg.get("by_harness") or {}
    diff = agg.get("diff_from_prev") or {}

    since = str(meta.get("since") or "all-time")
    gen = str(meta.get("generated_at") or "")[:10]
    scope = meta.get("scope") or {}
    scope_lbl = scope.get("label") or (f"since {since}" if since else "all-time")
    header_span = f"{since} -> {gen}" if since and gen and since != "all-time" else scope_lbl

    lines = [
        "=" * 72,
        f"DEBRIEF SUMMARY  ({header_span})",
        "=" * 72,
    ]
    if report_path:
        lines.append(f"  Report   : {report_path}")
    if latest_path and latest_path != report_path:
        lines.append(f"  Latest   : {latest_path}")
    if snapshot_path:
        suffix = " (unchanged; reused)" if snapshot_reused else ""
        lines.append(f"  Snapshot : {snapshot_path}{suffix}")

    total_s = safe_int(meta.get("total_sessions"), 0)
    top_s = safe_int(meta.get("top_level_sessions"), total_s)
    facets = safe_int(meta.get("facets_analyzed"), 0)
    days_active = safe_int(meta.get("days_active"), 0)
    prompts = sum(safe_int(v.get("prompts"), 0) for v in by_h.values() if isinstance(v, dict))
    tools = sum(safe_int(v.get("tool_calls"), 0) for v in by_h.values() if isinstance(v, dict))
    errs = sum(safe_int(v.get("errors"), 0) for v in by_h.values() if isinstance(v, dict))
    h_parts = [
        f"{h}={safe_int(v.get('sessions'), 0)}"
        for h, v in sorted(by_h.items(), key=lambda kv: -safe_int((kv[1] or {}).get("sessions"), 0))
        if isinstance(v, dict) and safe_int(v.get("sessions"), 0) > 0
    ]
    cache_pct = _extract_cache_pct(agg)
    cache_str = f" | cache hit {cache_pct * 100:.1f}%" if cache_pct is not None else ""

    lines.append("")
    lines.append("COVERAGE")
    lines.append(
        f"  Sessions : {total_s:,} total ({top_s:,} main) | {facets:,} reviewed | {days_active} active day(s)"
    )
    if h_parts:
        lines.append(f"  Harnesses: {', '.join(h_parts)}")
    lines.append(
        f"  Activity : {_fmt_num(prompts)} prompts | {_fmt_num(tools)} tool calls | {_fmt_num(errs)} errors{cache_str}"
    )

    radar = agg.get("radar_profile") or {}
    axes = radar.get("axes") if isinstance(radar.get("axes"), dict) else {}
    rd_obj = diff.get("radar_diff") or {}
    rdiff = rd_obj.get("axes") if isinstance(rd_obj.get("axes"), dict) else (rd_obj.get("deltas") or {})
    present_axes = [(k, lbl) for k, lbl in AXIS_SPEC if _axis_score(axes.get(k)) is not None]
    if present_axes:
        lines.append("")
        lines.append("TRAJECTORY RADAR (0-100%, higher = better)")
        for i in range(0, len(present_axes), 2):
            pair = present_axes[i:i + 2]
            cells = []
            for k, lbl in pair:
                val = _fmt_pct(_axis_score(axes.get(k)))
                d_str = _fmt_delta_pct(rdiff.get(k)) if k in rdiff else ""
                cells.append(f"{lbl:<18}: {val}{d_str:<9}")
            lines.append("  " + " | ".join(cells).rstrip())

    cp = agg.get("changepoints") or {}
    cp_sum = cp.get("summary") or {}
    edited_n = safe_int(cp_sum.get("skills_edited_in_window"), 0)
    hooks_cp = cp.get("hooks") or {}
    if edited_n > 0 or (hooks_cp and hooks_cp.get("verdict")):
        lines.append("")
        lines.append("POST-EDIT IMPACT (Git Change-Points)")
        if edited_n > 0:
            lines.append(
                f"  Skills   : {edited_n} edited in window "
                f"({safe_int(cp_sum.get('improved'), 0)} improved, "
                f"{safe_int(cp_sum.get('awaiting_data'), 0)} awaiting data, "
                f"{safe_int(cp_sum.get('insufficient_baseline'), 0)} insufficient baseline, "
                f"{safe_int(cp_sum.get('unchanged'), 0)} unchanged, "
                f"{safe_int(cp_sum.get('regressed'), 0)} regressed)"
            )
            for sk, info in sorted((cp.get("skills") or {}).items()):
                verdict = (info or {}).get("verdict")
                if verdict in ("improved", "regressed"):
                    pre_e = (info.get("pre") or {}).get("errors_per_session")
                    post_e = (info.get("post") or {}).get("errors_per_session")
                    sha = info.get("edited_sha") or ""
                    if pre_e is not None and post_e is not None:
                        lines.append(f"    - {sk} ({sha}) [{verdict}]: {pre_e:.2f} -> {post_e:.2f} errors/session")
                    else:
                        lines.append(f"    - {sk} ({sha}) [{verdict}]")
        if hooks_cp and hooks_cp.get("verdict"):
            lines.append(f"  Hooks    : {hooks_cp.get('edited_sha') or 'hooks/'} — {hooks_cp.get('verdict')}")

    pf = agg.get("pareto") or {}
    pf_sum = pf.get("summary") or {}
    acct_counts = diff.get("accountability_counts") or {}
    if pf_sum or acct_counts:
        lines.append("")
        lines.append("PARETO FRONT & DIFF ACCOUNTABILITY")
        if pf_sum:
            vhv = pf_sum.get("mean_version_hv")
            phv = pf_sum.get("mean_portfolio_hv")
            obs_n = safe_int(pf_sum.get("observational_skills_count"), 0)
            if vhv is not None:
                dhv = (diff.get("pareto_hv") or {}).get("delta")
                dhv_s = f" (Δ {dhv:+.4f})" if isinstance(dhv, (int, float)) else ""
                hv_s = f"vHV={safe_float(vhv, 0.0):.4f}{dhv_s}"
            elif phv is not None:
                dphv = (diff.get("pareto_portfolio_hv") or {}).get("delta")
                dphv_s = f" (Δ {dphv:+.4f})" if isinstance(dphv, (int, float)) else ""
                hv_s = f"pHV={safe_float(phv, 0.0):.4f}{dphv_s}"
            else:
                hv_s = "HV=n/a"
            obs_s = f" | {obs_n} observational" if obs_n > 0 else ""
            lines.append(
                f"  Pareto    : {safe_int(pf_sum.get('portfolio_strata'), 0)} eval strata | "
                f"{safe_int(pf_sum.get('portfolio_dominated_count'), 0)} dominated | "
                f"HEAD regressions: {safe_int(pf_sum.get('head_regressions_count'), 0)} | "
                f"{hv_s}{obs_s}"
            )
        if acct_counts:
            too_rec = safe_int(acct_counts.get("too_recent"), 0)
            dropped = safe_int(acct_counts.get("no_longer_flagged"), 0)
            extra_s = (f" | {too_rec} no change yet" if too_rec > 0 else "") + (
                f" | {dropped} no longer flagged" if dropped > 0 else ""
            )
            lines.append(
                f"  Prior Recs: {safe_int(acct_counts.get('implemented_verified'), 0)} verified | "
                f"{safe_int(acct_counts.get('implemented_ineffective'), 0)} ineffective | "
                f"{safe_int(acct_counts.get('implemented_pending_data'), 0)} pending data | "
                f"{safe_int(acct_counts.get('not_done'), 0)} not done{extra_s}"
            )
        scope_warns = diff.get("scope_warnings") or []
        if scope_warns:
            lines.append(f"  Scope Warn: {'; '.join(str(w) for w in scope_warns)}")

    fd = agg.get("flow_determinism") or {}
    fd_k = fd.get("summary_kpis") if isinstance(fd.get("summary_kpis"), dict) else {}
    fd_recs = [r for r in (fd.get("recommendations") or []) if isinstance(r, dict)]
    if isinstance(fd, dict) and (safe_int(fd_k.get("code_editing_sessions"), 0) > 0 or fd_recs or safe_int(fd_k.get("oversized_or_violated_skills_count"), 0) > 0):
        vr = fd_k.get("verification_rate_pct")
        vr_s = f"{vr:.1f}%" if isinstance(vr, (int, float)) else "n/a"
        fg_r = fd_k.get("false_green_rate_pct")
        fg_s = f"{safe_int(fd_k.get('false_green_sessions'), 0)} ({fg_r:.1f}%)" if isinstance(fg_r, (int, float)) else "n/a"
        lines.append("")
        lines.append("FLOW DETERMINISM (Check/Gate > Script > Hook > Skill <15 KB > Model)")
        lines.append(
            f"  Checks   : {vr_s} after last edit ({safe_int(fd_k.get('verified_after_last_edit'), 0)}/"
            f"{safe_int(fd_k.get('code_editing_sessions'), 0)} code chats) | "
            f"repeated chains: {safe_int(fd_k.get('repeated_chains_count'), 0)} | "
            f"skills >15 KB: {safe_int(fd_k.get('oversized_skills_count'), 0)} | "
            f"false-green: {fg_s}"
        )
        for rec in fd_recs[:3]:
            act = str(rec.get("action") or "CHECK").upper()
            tgt = str(rec.get("target") or "")
            sug = str(rec.get("suggestion") or rec.get("reason") or "").strip()
            if len(sug) > 130:
                sug = sug[:127].rstrip() + "..."
            lines.append(f"    - [{act}] {tgt} — {sug}")

    mr = agg.get("model_routing") or {}
    if isinstance(mr, dict) and safe_int(mr.get("sessions_analyzed"), 0) > 0:
        esc = mr.get("escalations") if isinstance(mr.get("escalations"), dict) else {}
        by_sh = [r for r in (mr.get("by_shape_model") or []) if isinstance(r, dict)]
        tot_cf = sum(safe_int(r.get("check_failures"), 0) for r in by_sh)
        tot_cl = sum(safe_int(r.get("check_retry_loops"), 0) for r in by_sh)
        cf_str = (
            f" | check failures: {tot_cf:,}" + (f" ({tot_cl:,} retry loops)" if tot_cl > 0 else "")
            if tot_cf > 0 else ""
        )
        lines.append("")
        lines.append("MODEL ROUTING")
        lines.append(
            f"  Routing  : {safe_int(mr.get('sessions_analyzed'), 0):,} sessions | "
            f"escalations {safe_float(esc.get('escalation_rate_pct'), 0.0):.1f}% "
            f"({safe_int(esc.get('up_count'), 0)} up / {safe_int(esc.get('down_count'), 0)} down) | "
            f"over-routed frontier {safe_float(mr.get('overrouted_frontier_pct'), 0.0):.1f}% | "
            f"unchecked fast side effects: {safe_int(mr.get('unchecked_side_effects_count'), 0)}{cf_str}"
        )
        sh_aud = mr.get("shadow_audit") if isinstance(mr.get("shadow_audit"), dict) else None
        if sh_aud and safe_int(sh_aud.get("total_sampled"), 0) > 0:
            lines.append(
                f"  Shadow   : {safe_int(sh_aud.get('silent_misses'), 0)}/{safe_int(sh_aud.get('total_sampled'), 0)} "
                f"silent misses ({safe_float(sh_aud.get('silent_miss_rate_pct'), 0.0):.1f}%) | "
                f"{safe_int(sh_aud.get('matches'), 0)} matched"
            )
        mr_recs = [r for r in (mr.get("recommendations") or []) if isinstance(r, dict)]
        for rec in mr_recs[:4]:
            act = str(rec.get("action") or "CHECK").upper()
            tgt = str(rec.get("target") or "")
            sug = str(rec.get("suggestion") or rec.get("reason") or "").strip()
            ev_pkt = rec.get("evidence_packet") if isinstance(rec.get("evidence_packet"), dict) else {}
            top_f = ev_pkt.get("top_failures") if isinstance(ev_pkt.get("top_failures"), list) else []
            if act == "INVESTIGATE" and top_f and isinstance(top_f[0], dict):
                f0 = top_f[0]
                cmd = str(f0.get("command") or f0.get("tool") or "").strip()
                rsn = str(f0.get("reason") or "").strip()
                cnt = safe_int(f0.get("count"), 0)
                rec_n = safe_int(f0.get("recovered"), 0)
                if cmd and cnt > 0:
                    proof = f"{cmd}: {rsn} ({cnt}x, {rec_n} recovered)" if rsn else f"{cmd} ({cnt}x, {rec_n} recovered)"
                    sug = f"Top failure: {proof}. {sug}"
            if len(sug) > 130:
                sug = sug[:127].rstrip() + "..."
            lines.append(f"    - [{act}] {tgt} — {sug}")

    hh = agg.get("hook_health") or {}
    hh_sum = hh.get("summary") or []
    if hh_sum:
        lines.append("")
        lines.append("HOOK HEALTH")
        for line in hh_sum:
            lines.append(f"  - {line}")

    rev = agg.get("review_escapes") or {}
    if isinstance(rev, dict) and safe_int(rev.get("prs_reviewed"), 0) > 0:
        esc_pct = rev.get("escape_rate_pct")
        rep_pct = rev.get("repeat_p1_rate_pct")
        unans_pct = rev.get("unanswered_pct")
        esc_s = f"{esc_pct:.1f}%" if esc_pct is not None else "n/a"
        rep_s = f"{rep_pct:.1f}%" if rep_pct is not None else "n/a"
        unans_s = f"{unans_pct:.1f}%" if unans_pct is not None else "n/a"
        real_p0 = safe_int(rev.get("real_p0"), 0)
        real_p1 = safe_int(rev.get("real_p1"), 0)
        real_p2 = safe_int(rev.get("real_p2"), 0)
        sev_str = (
            f"{real_p0} real P0, {real_p1} real P1, {real_p2} real P2"
            if real_p0 > 0 else
            f"{real_p1} real P1, {real_p2} real P2"
        )
        lines.append("")
        lines.append("POST-PUSH PR REVIEW CATCHES")
        lines.append(
            f"  Escapes  : {esc_s} ({safe_int(rev.get('prs_with_real_escapes'), 0)}/{safe_int(rev.get('prs_reviewed'), 0)} PRs) | "
            f"{sev_str} | "
            f"{safe_int(rev.get('timing_noise_p1'), 0)} CI-timing noise P1"
        )
        lines.append(
            f"  Threads  : Repeat-P1 {rep_s} ({safe_int(rev.get('prs_with_repeat_p1'), 0)}/{safe_int(rev.get('prs_multi_round'), 0)} multi-round) | "
            f"Unanswered {unans_s} | Open at merge: {safe_int(rev.get('threads_unresolved_on_merged'), 0)}"
        )
        top_cats = []
        for c in (rev.get("by_category") or [])[:4]:
            cp0 = safe_int(c.get("p0"), 0)
            cp1 = safe_int(c.get("p1"), 0)
            cp2 = safe_int(c.get("p2"), 0)
            c_sev = f"{cp0}P0/{cp1}P1/{cp2}P2" if cp0 > 0 else f"{cp1}P1/{cp2}P2"
            top_cats.append(f"{c['category']}({c_sev})")
        if top_cats:
            lines.append(f"  Top Catch: {', '.join(top_cats)}")

    briefing = resolve_briefing(agg, syn)
    key_insight = _briefing_text(briefing.get("key_insight"))
    if not key_insight:
        aag = briefing.get("at_a_glance") or {}
        if isinstance(aag, dict):
            key_insight = _briefing_text(aag.get("working"))
    if key_insight:
        lines.append("")
        lines.append("KEY INSIGHT")
        lines.append(f"  {key_insight}")

    recs = agg.get("skill_recommendations") or []
    if recs:
        lines.append("")
        lines.append(f"TOP RECOMMENDED ACTIONS ({min(5, len(recs))} of {len(recs)})")
        for idx, rec in enumerate(recs[:5], 1):
            raw_act = str(rec.get("action") or "action").strip().lower()
            act = "CREATE HOOK" if raw_act == "create_hook" else raw_act.upper()
            tgt = str(rec.get("target") or "")
            reason = str(rec.get("reason") or "").strip()
            if len(reason) > 120:
                reason = reason[:117].rstrip() + "..."
            lines.append(f"  {idx}. [{act}] {tgt} — {reason}")

    rules = syn.get("agents_md_additions") or []
    if rules:
        lines.append("")
        lines.append(f"RULES & WORKFLOW ADDITIONS ({len(rules)})")
        for idx, item in enumerate(rules[:4], 1):
            if not isinstance(item, dict):
                continue
            tgt = str(item.get("target") or "AGENTS.md")
            snip = str(item.get("snippet") or item.get("code") or "").strip()
            if len(snip) > 140:
                snip = snip[:137].rstrip() + "..."
            lines.append(f"  {idx}. [{tgt}] {snip}")

    lines.append("=" * 72)
    return "\n".join(lines) + "\n"


def main(argv=None):
    ap = argparse.ArgumentParser(prog="debrief-summary")
    ap.add_argument("--aggregate", required=True, help="Path to aggregate.json")
    ap.add_argument("--synthesis", default="", help="Optional path to synthesis.json")
    ap.add_argument("--report", default="", help="Optional path to rendered HTML report")
    ap.add_argument("--latest", default="", help="Optional path to report-latest.html")
    ap.add_argument("--snapshot", default="", help="Optional path to saved snapshot JSON")
    ap.add_argument(
        "--format",
        choices=("text", "markdown", "json"),
        default="text",
        help="Output format: terminal text (default), copyable Markdown agent brief, or structured JSON brief",
    )
    args = ap.parse_args(argv)
    agg = read_json(args.aggregate)
    if not isinstance(agg, dict):
        raise SystemExit(f"debrief-summary: invalid or missing aggregate JSON: {args.aggregate}")
    if args.synthesis:
        syn = read_json(args.synthesis)
        if not isinstance(syn, dict):
            raise SystemExit(f"debrief-summary: invalid or missing synthesis JSON: {args.synthesis}")
    else:
        syn = {}
    if args.format == "markdown":
        sys.stdout.write(format_agent_brief_markdown(agg, syn=syn))
    elif args.format == "json":
        sys.stdout.write(json.dumps(build_agent_brief(agg, syn=syn), indent=2, sort_keys=True) + "\n")
    else:
        sys.stdout.write(
            format_terminal_summary(
                agg,
                syn=syn,
                report_path=args.report or None,
                latest_path=args.latest or None,
                snapshot_path=args.snapshot or None,
            )
        )


if __name__ == "__main__":
    main()
