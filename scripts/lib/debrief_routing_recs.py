#!/usr/bin/env python3
"""Within-harness routing recommendations (ADD_CHECK, causal ESCALATE, INVESTIGATE, DOWNGRADE)."""
import math
from collections import Counter, defaultdict

from debrief_common import safe_int
from debrief_evidence import sanitize_error_reason
from debrief_routing import _SIMPLE_SHAPES

MIN_ROUTING_FACETS = 5
MIN_ESCALATE_SPREAD_SESSIONS = 3
MAX_SINGLE_SESSION_CHECK_SHARE_PCT = 60.0
_EXCLUDED_PROOF_CATEGORIES = frozenset({"File Not Found", "Hook Blocked", "User Rejected"})


def _wilson_ci(successes, n, z=1.96):
    """Return Wilson score confidence interval (low, high) in [0.0, 1.0]."""
    n_val = safe_int(n, 0)
    if n_val <= 0:
        return (0.0, 1.0)
    k = max(0, min(n_val, safe_int(successes, 0)))
    p = float(k) / float(n_val)
    zf = float(z)
    z2 = zf * zf
    denom = 1.0 + z2 / float(n_val)
    center = (p + z2 / (2.0 * float(n_val))) / denom
    half = (zf * math.sqrt((p * (1.0 - p) + z2 / (4.0 * float(n_val))) / float(n_val))) / denom
    return (max(0.0, center - half), min(1.0, center + half))


def _top_non_fnf_failures(failure_evidence, harness, shape, model, limit=3):
    """Return up to `limit` top non-File-Not-Found failure signatures for harness|shape|model."""
    by_sm = (failure_evidence or {}).get("by_shape_model") if isinstance(failure_evidence, dict) else None
    if not isinstance(by_sm, dict):
        return []
    raw = by_sm.get(f"{harness}|{shape}|{model}") or by_sm.get(f"{str(harness or '').lower()}|{shape}|{model}") or []
    out = []
    for row in raw:
        if not isinstance(row, dict):
            continue
        cat = str(row.get("category") or "Other").strip() or "Other"
        if cat in _EXCLUDED_PROOF_CATEGORIES:
            continue
        cnt = max(0, safe_int(row.get("count"), 0))
        if cnt <= 0:
            continue
        out.append({
            "tool": str(row.get("tool") or "").strip(),
            "category": cat,
            "command": str(row.get("command") or row.get("tool") or "").strip(),
            "reason": str(row.get("reason") or "").strip(),
            "count": cnt,
            "recovered": min(cnt, max(0, safe_int(row.get("recovered"), 0))),
        })
        if len(out) >= limit:
            break
    return out


def _merge_top_failures(failure_evidence, harness, shapes, model, limit=3):
    """Merge non-File-Not-Found failure signatures across one or more shapes for a (harness, model)."""
    acc = {}
    for sh in sorted({str(s or "") for s in shapes if str(s or "")}):
        for row in _top_non_fnf_failures(failure_evidence, harness, sh, model, limit=limit * 2):
            sig = (row["tool"], row["category"], row["command"], row["reason"])
            cur = acc.get(sig)
            if cur is None:
                acc[sig] = dict(row)
            else:
                cur["count"] += row["count"]
                cur["recovered"] = min(cur["count"], cur["recovered"] + row["recovered"])
    rows = sorted(acc.values(), key=lambda r: (-r["count"], r["category"], r["command"], r["reason"], r["tool"]))
    return rows[:limit]


def _top_failures_from_items(items, limit=3):
    """Aggregate non-File-Not-Found failure signatures strictly from flagged items' own failure_evidence."""
    acc = {}
    for it in items:
        for row in (it.get("failure_evidence") or ()):
            if not isinstance(row, dict):
                continue
            cat = str(row.get("category") or "Other").strip() or "Other"
            if cat in _EXCLUDED_PROOF_CATEGORIES:
                continue
            cnt = max(0, safe_int(row.get("count"), 0))
            if cnt <= 0:
                continue
            rec = min(cnt, max(0, safe_int(row.get("recovered"), 0)))
            tool = str(row.get("tool") or "").strip()
            cmd = str(row.get("command") or tool).strip()
            rsn = sanitize_error_reason(str(row.get("reason") or "").strip())
            sig = (tool, cat, cmd, rsn)
            cur = acc.get(sig)
            if cur is None:
                acc[sig] = {"tool": tool, "category": cat, "command": cmd, "reason": rsn, "count": cnt, "recovered": rec}
            else:
                cur["count"] += cnt
                cur["recovered"] = min(cur["count"], cur["recovered"] + rec)
    rows = sorted(acc.values(), key=lambda r: (-r["count"], r["category"], r["command"], r["reason"], r["tool"]))
    return rows[:limit]


def _same_harness_model_hint(models_by_harness_tier, harness, tier):
    ctr = models_by_harness_tier.get((harness, tier))
    if not ctr:
        return ""
    return min(ctr.items(), key=lambda kv: (-kv[1], kv[0]))[0]


def _build_routing_recommendations(
    by_shape_rows,
    unchecked,
    models_by_harness_tier,
    shadow_by_key=None,
    failure_evidence=None,
    sample_sessions_by_key=None,
):
    recs = []
    shadow_map = shadow_by_key if isinstance(shadow_by_key, dict) else {}
    ss_map = sample_sessions_by_key if isinstance(sample_sessions_by_key, dict) else {}

    # 1. ADD_CHECK (P1, n >= 1): cost-of-mistake gate for unverified irreversible side effects.
    unck_groups = defaultdict(list)
    for item in unchecked:
        unck_groups[(item["harness"], item["model"])].append(item)
    for (harness, model), items in sorted(unck_groups.items(), key=lambda kv: (-len(kv[1]), kv[0])):
        action_ctr = Counter()
        for it in items:
            for se in (it.get("side_effects") or []):
                if not isinstance(se, dict):
                    continue
                cmd = str(se.get("command") or se.get("kind") or "").strip()
                if cmd:
                    action_ctr[cmd] += 1
        ordered_actions = sorted(action_ctr.items(), key=lambda kv: (-kv[1], kv[0]))
        action_counts = {cmd: cnt for cmd, cnt in ordered_actions}
        cmd_str = ", ".join(cmd for cmd, _ in ordered_actions[:4]) or "irreversible action"
        counts_str = ", ".join(f"{cmd} ×{cnt}" for cmd, cnt in ordered_actions[:4]) or "irreversible action"
        sample_sessions = [
            s[:16]
            for s in sorted({
                str(it.get("session_id") or "").strip()
                for it in items
                if str(it.get("session_id") or "").strip()
            })[:3]
        ]
        sess_suffix = f"; sessions: {', '.join(sample_sessions)}" if sample_sessions else ""
        tier_src = (
            "override"
            if any(it.get("tier_source") == "override" for it in items)
            else next((str(it.get("tier_source")) for it in items if it.get("tier_source")), "heuristic")
        )
        grp_c_runs = sum(safe_int(it.get("check_runs"), 0) for it in items)
        grp_c_fails = sum(safe_int(it.get("check_failures"), 0) for it in items)
        grp_esc = sum(safe_int(it.get("review_escapes"), 0) for it in items)
        top_fails = _top_failures_from_items(items, limit=3)
        alt = (
            _same_harness_model_hint(models_by_harness_tier, harness, "frontier")
            or _same_harness_model_hint(models_by_harness_tier, harness, "standard")
        )
        if tier_src == "override":
            reason = (
                f"{len(items)} fast-tier {model} session(s) in {harness} ran remote/non-temp "
                f"irreversible side effects ({counts_str}{sess_suffix}) without stronger-tier verification."
            )
            suggestion = (
                f"Add a stronger-tier check (e.g. {alt}), pre-action check, verification command, or hook gate "
                f"within {harness} before {model} executes {cmd_str}."
                if alt else
                f"Add a pre-action check, verification command, or hook gate within {harness} before {model} executes {cmd_str}."
            )
        else:
            gap_parts = []
            if grp_c_fails > 0:
                gap_parts.append(f"{grp_c_fails} check failure(s)")
            if grp_esc > 0:
                gap_parts.append(f"{grp_esc} PR review escape(s)")
            if not gap_parts and grp_c_runs == 0:
                gap_parts.append("no verification checks recorded")
            gap_str = ", ".join(gap_parts) or "unverified execution"
            reason = (
                f"{len(items)} {model} session(s) in {harness} ran remote/non-temp "
                f"irreversible side effects ({counts_str}{sess_suffix}) with {gap_str} and no stronger-tier gate."
            )
            suggestion = f"Add a pre-action check, verification command, or hook gate within {harness} before {model} executes {cmd_str}."
        grp_repos = sorted({str(it.get("repo") or "").strip() for it in items if str(it.get("repo") or "").strip()})
        rec_repo = grp_repos[0] if len(grp_repos) == 1 else ""
        recs.append({
            "action": "ADD_CHECK",
            "priority": "P1",
            "harness": harness,
            "repo": rec_repo,
            "task_shape": "irreversible_side_effect",
            "model": model,
            "model_tier": "fast",
            "tier_source": tier_src,
            "suggested_tier": "standard_or_frontier_check",
            "sessions": len(items),
            "action_counts": action_counts,
            "sample_sessions": sample_sessions,
            "target": f"{harness}:{model} (irreversible_side_effect)",
            "reason": reason,
            "suggestion": suggestion,
            "evidence_packet": {
                "tier_source": tier_src,
                "check_runs": grp_c_runs,
                "check_failures": grp_c_fails,
                "review_escapes": grp_esc,
                "sample_sessions": sample_sessions,
                "top_failures": top_fails,
            },
        })

    # 2. Causal ESCALATE vs Observational INVESTIGATE, and DOWNGRADE (P2, n >= 3, strictly within-harness).
    for row in by_shape_rows:
        n = row["sessions"]
        if n < 3:
            continue
        harness = row["harness"]
        shape = row["task_shape"]
        model = row["model"]
        tier = row["model_tier"]
        sr = row["success_rate"]
        esc_rate = row["sessions_with_escalation"] / float(n)
        esc_unavail = (
            row.get("pr_join_coverage") == "unavailable"
            or row.get("review_escapes") is None
            or ("escaped_p1" in row and row.get("escaped_p1") is None)
        )
        rev_esc_cnt = 0 if esc_unavail else safe_int(row.get("review_escapes"), 0)
        escape_rate = rev_esc_cnt / float(n)
        cf = row["check_failures"]
        cf_per_sess = cf / float(n)
        c_loops = row["check_retry_loops"]
        c_runs = row["check_runs"]
        c_fail_rate = row["check_failure_rate"]
        np_rate = row["non_path_error_rate"]
        np_per_sess = row["non_path_errors_per_session"]
        srow = shadow_map.get((harness, shape, model))
        f_cnt = safe_int(row.get("facets_count"), 0)
        outcomes_map = row.get("outcomes") if isinstance(row.get("outcomes"), dict) else {}
        good_cnt = (
            safe_int(outcomes_map.get("fully_achieved"), 0)
            + safe_int(outcomes_map.get("mostly_achieved"), 0)
        )
        w_low, w_high = _wilson_ci(good_cnt, f_cnt) if f_cnt > 0 else (0.0, 1.0)

        if tier in ("fast", "standard"):
            next_tier = "frontier" if (tier == "standard" or shape in ("debugging", "irreversible_side_effect")) else "standard"
            alt = _same_harness_model_hint(models_by_harness_tier, harness, next_tier)
            if not alt and next_tier == "standard":
                alt = _same_harness_model_hint(models_by_harness_tier, harness, "frontier")
                if alt:
                    next_tier = "frontier"

            loop_rate = c_loops / float(n)
            cf_w_low, _ = _wilson_ci(cf, c_runs) if c_runs > 0 else (0.0, 1.0)
            raw_check_rate = c_runs >= 10 and cf >= 5 and c_fail_rate >= 0.25 and cf_w_low >= 0.15
            raw_check_loops = c_loops >= 3 and loop_rate >= 0.15

            sw_cf = row.get("sessions_with_check_failure")
            sw_cl = row.get("sessions_with_check_retry_loop")
            max_cf_share = row.get("max_session_check_failure_share_pct")
            max_cl_share = row.get("max_session_check_loop_share_pct")
            min_spread = min(n, MIN_ESCALATE_SPREAD_SESSIONS)
            cf_spread_ok = (
                sw_cf is None
                or (
                    safe_int(sw_cf, 0) >= min_spread
                    and (max_cf_share is None or float(max_cf_share) < MAX_SINGLE_SESSION_CHECK_SHARE_PCT)
                )
            )
            cl_spread_ok = (
                sw_cl is None
                or (
                    safe_int(sw_cl, 0) >= min_spread
                    and (max_cl_share is None or float(max_cl_share) < MAX_SINGLE_SESSION_CHECK_SHARE_PCT)
                )
            )
            causal_check_rate = raw_check_rate and cf_spread_ok
            causal_check_loops = raw_check_loops and cl_spread_ok
            outlier_concentrated = (raw_check_rate and not cf_spread_ok) or (raw_check_loops and not cl_spread_ok)

            causal_reasons = []
            if sr is not None and f_cnt >= MIN_ROUTING_FACETS and sr <= 60.0 and w_high < 0.75:
                causal_reasons.append(f"{sr:.0f}% success rate ({good_cnt}/{f_cnt} reviewed)")
            if esc_rate >= 0.30:
                causal_reasons.append(f"{row['sessions_with_escalation']}/{n} escalated mid-session")
            if causal_check_rate:
                loop_txt = f", {c_loops} retry loop(s) across {n} sess" if c_loops else ""
                causal_reasons.append(f"{cf}/{c_runs} check failures ({c_fail_rate * 100:.0f}% fail rate{loop_txt})")
            elif causal_check_loops:
                cf_txt = f", {cf}/{c_runs} check failures" if c_runs > 0 else (f", {cf} check failures" if cf > 0 else "")
                causal_reasons.append(f"{c_loops} check retry loop(s) across {n} sessions ({loop_rate * 100:.0f}%{cf_txt})")
            if srow and srow["sampled"] >= 3 and srow["miss_rate_pct"] >= 20.0:
                causal_reasons.append(f"{srow['misses']}/{srow['sampled']} shadow-rerun silent misses ({srow['miss_rate_pct']:.1f}%)")

            obs_reasons = []
            if not (causal_check_rate or causal_check_loops):
                if outlier_concentrated:
                    conc_sess = safe_int(sw_cf, 0) if (raw_check_rate and not cf_spread_ok) else safe_int(sw_cl, 0)
                    conc_share = max_cf_share if (raw_check_rate and not cf_spread_ok) else max_cl_share
                    share_txt = f" ({conc_share:.0f}% in one session)" if conc_share is not None else ""
                    obs_reasons.append(
                        f"{cf}/{c_runs} check failures concentrated in {conc_sess}/{n} session(s){share_txt} — check local env/tooling before escalating model"
                    )
                elif c_runs >= 5 and cf >= 3 and c_fail_rate >= 0.35:
                    loop_txt = f", {c_loops} retry loop(s)" if c_loops else ""
                    obs_reasons.append(f"{cf}/{c_runs} check failures ({c_fail_rate * 100:.0f}% fail rate, small sample{loop_txt})")
                elif c_loops >= 2 and loop_rate >= 0.05:
                    cf_txt = f", {cf}/{c_runs} check failures" if c_runs > 0 else (f", {cf} check failures" if cf > 0 else "")
                    obs_reasons.append(f"{c_loops} check retry loop(s) across {n} sessions ({loop_rate * 100:.0f}%{cf_txt})")
            if not esc_unavail and rev_esc_cnt >= 1 and escape_rate >= 0.30:
                obs_reasons.append(f"{rev_esc_cnt} PR review escape(s)")
            if np_rate >= 0.15:
                obs_reasons.append(f"{np_per_sess:.1f} non-path errors/sess ({np_rate * 100:.0f}% error rate)")

            all_reasons = causal_reasons + obs_reasons
            if all_reasons:
                raw_tf = list(row.get("top_failures") or [])
                esc_cats = dict(row.get("escaped_pr_categories") or {})
                unrec_tf = [
                    f for f in raw_tf
                    if isinstance(f, dict) and safe_int(f.get("recovered"), 0) < safe_int(f.get("count"), 0)
                ]
                # For observational INVESTIGATE, prefer unrecovered failures; when every tool failure was
                # 100%-recovered noise and PR escapes triggered the row, let escaped_pr_categories lead.
                if causal_reasons and alt:
                    pkt_fails = raw_tf
                elif unrec_tf:
                    pkt_fails = unrec_tf + [f for f in raw_tf if f not in unrec_tf]
                elif esc_cats:
                    pkt_fails = []
                else:
                    pkt_fails = raw_tf
                ev_packet = {
                    "top_failures": pkt_fails,
                    "escaped_pr_categories": esc_cats,
                    "check_runs": c_runs,
                    "check_failures": cf,
                    "check_retry_loops": c_loops,
                    "sessions_with_check_failure": sw_cf,
                    "outlier_session_concentrated": bool(outlier_concentrated),
                    "non_path_error_rate_pct": round(np_rate * 100.0, 1),
                    "review_escapes": None if esc_unavail else rev_esc_cnt,
                    "tier_source": row.get("tier_source") or "unknown",
                    "higher_tier_available": bool(alt),
                    "sample_sessions": list(ss_map.get((shape, harness, model, tier)) or [])[:3],
                }
                if causal_reasons and alt:
                    recs.append({
                        "action": "ESCALATE",
                        "priority": "P2",
                        "harness": harness,
                        "task_shape": shape,
                        "model": model,
                        "model_tier": tier,
                        "suggested_tier": next_tier,
                        "sessions": n,
                        "target": f"{harness}:{model} ({shape})",
                        "reason": f"{n} {tier}-tier {model} sessions in {harness} on {shape}: " + "; ".join(all_reasons) + ".",
                        "suggestion": f"Route {shape} tasks in {harness} up to {next_tier} tier (e.g. {alt}) instead of {model}.",
                        "evidence_packet": ev_packet,
                    })
                else:
                    no_alt_note = f" (No higher-tier model was observed in {harness}.)" if not alt else ""
                    recs.append({
                        "action": "INVESTIGATE",
                        "priority": "P2",
                        "harness": harness,
                        "task_shape": shape,
                        "model": model,
                        "model_tier": tier,
                        "suggested_tier": None,
                        "sessions": n,
                        "target": f"{harness}:{model} ({shape})",
                        "reason": f"{n} {tier}-tier {model} sessions in {harness} on {shape}: " + "; ".join(all_reasons) + ".",
                        "suggestion": (
                            "Inspect the failing commands, recovery counts, and PR escape classes before changing models — "
                            f"root cause may be a missing check, hook, or skill gap rather than model capability.{no_alt_note}"
                        ),
                        "evidence_packet": ev_packet,
                    })

        elif tier == "frontier" and shape in _SIMPLE_SHAPES:
            clean_outcome = (
                sr is not None
                and f_cnt >= MIN_ROUTING_FACETS
                and sr >= 80.0
                and w_low >= 0.50
            )
            shape_shadow_misses = [
                sv["miss_rate_pct"]
                for (sh_h, sh_s, _), sv in shadow_map.items()
                if sh_h == harness and sh_s == shape
            ]
            shadow_ok = (not shape_shadow_misses) or (max(shape_shadow_misses) < 10.0)
            escapes_ok = (
                (not esc_unavail and rev_esc_cnt == 0)
                if shape == "small_edit_or_format"
                else (esc_unavail or rev_esc_cnt == 0)
            )
            if (
                clean_outcome
                and escapes_ok
                and row["sessions_with_escalation"] == 0
                and cf_per_sess <= 0.1
                and c_loops == 0
                and shadow_ok
                and row["error_rate"] <= 0.10
                and row["errors_per_session"] <= 0.5
            ):
                lower_tier = "fast" if shape in ("lookup_read_only", "conversation_only") else "standard"
                alt = _same_harness_model_hint(models_by_harness_tier, harness, lower_tier)
                alt_hint = f" (e.g. {alt})" if alt else ""
                sr_txt = f", {sr:.0f}% success ({good_cnt}/{f_cnt} reviewed)" if sr is not None else ""
                esc_txt = "PR escapes n/a" if esc_unavail else "0 escapes"
                recs.append({
                    "action": "DOWNGRADE",
                    "priority": "P2",
                    "harness": harness,
                    "task_shape": shape,
                    "model": model,
                    "model_tier": "frontier",
                    "suggested_tier": lower_tier,
                    "sessions": n,
                    "target": f"{harness}:{model} ({shape})",
                    "reason": f"{n} frontier {model} sessions in {harness} on simple {shape} tasks ran cleanly ({row['errors_per_session']:.1f} errors/sess, {esc_txt}{sr_txt}).",
                    "suggestion": f"Downgrade {shape} tasks in {harness} from {model} to a {lower_tier}-tier model{alt_hint} within {harness}.",
                })

    order = {"ADD_CHECK": 0, "ESCALATE": 1, "INVESTIGATE": 2, "DOWNGRADE": 3}
    recs.sort(key=lambda r: (order.get(r["action"], 9), -r["sessions"], r["harness"], r["task_shape"], r["model"]))
    return recs
