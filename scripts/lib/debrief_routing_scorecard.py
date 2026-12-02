#!/usr/bin/env python3
"""Aggregate Model Routing Scorecard (task_shape x model) and within-harness recommendations."""
import os
import sys
from collections import Counter, defaultdict

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from debrief_common import safe_int, safe_key  # noqa: E402
from debrief_routing import (  # noqa: E402
    VALID_TASK_SHAPES,
    _SIMPLE_SHAPES,
    _TIER_RANK,
    classify_model_tier,
    classify_task_shape,
    clean_model_name,
    load_model_tier_overrides,
)
from debrief_routing_audit import summarize_shadow_audit  # noqa: E402
from debrief_topology import build_session_tree  # noqa: E402


def _meta_primary_model(meta):
    pm = clean_model_name(meta.get("primary_model"))
    if pm:
        return pm
    tbm = meta.get("tokens_by_model")
    if isinstance(tbm, dict):
        valid_tbm = [
            (clean_model_name(m), v)
            for m, v in tbm.items()
            if isinstance(v, dict)
        ]
        valid_tbm = [(m, v) for m, v in valid_tbm if m]
        if valid_tbm:
            return min(
                valid_tbm,
                key=lambda mv: (
                    -safe_int(mv[1].get("turns"), 0),
                    -(
                        safe_int(mv[1].get("input"), 0)
                        + safe_int(mv[1].get("output"), 0)
                        + safe_int(mv[1].get("cache_read"), 0)
                        + safe_int(mv[1].get("cache_write"), 0)
                    ),
                    mv[0],
                ),
            )[0]
    smod = meta.get("session_models")
    if isinstance(smod, dict) and smod:
        valid_smod = [(clean_model_name(m), safe_int(c, 0)) for m, c in smod.items()]
        valid_smod = [(m, c) for m, c in valid_smod if m]
        if valid_smod:
            return min(valid_smod, key=lambda mc: (-mc[1], mc[0]))[0]
    return clean_model_name(meta.get("model")) or "unknown"


def _meta_tier(meta, model, overrides):
    t = str(meta.get("model_tier") or "").strip().lower()
    if t in _TIER_RANK and (t != "unknown" or model == "unknown"):
        return t
    return classify_model_tier(model, overrides=overrides)


def _meta_tokens(meta):
    t = safe_int(meta.get("tokens_in"), 0) + safe_int(meta.get("tokens_out"), 0)
    if t > 0:
        return t
    tbm = meta.get("tokens_by_model")
    if isinstance(tbm, dict):
        return sum(
            safe_int(v.get("input"), 0) + safe_int(v.get("output"), 0)
            for v in tbm.values()
            if isinstance(v, dict)
        )
    return 0


def _session_review_escapes(review_escapes, key, sid):
    if not isinstance(review_escapes, dict):
        return 0
    ps = review_escapes.get("per_session")
    src = ps if isinstance(ps, dict) else review_escapes
    for cand in (key, sid):
        val = src.get(cand)
        if isinstance(val, int):
            return max(0, val)
        if isinstance(val, dict):
            return max(
                0,
                safe_int(val.get("real_escape_prs"), 0)
                or (safe_int(val.get("real_p1"), 0) + safe_int(val.get("real_p2"), 0)),
            )
    return 0


def _resolve_role(key, meta, child_keys, parent_of, metas_dict):
    if key not in child_keys:
        return "main"
    for fld in ("subagent_role", "team_role", "agent_name", "role"):
        v = str(meta.get(fld) or "").strip()
        if v:
            return v[:60]
    pk = parent_of.get(key)
    if pk and isinstance(metas_dict.get(pk), dict):
        sroles = metas_dict[pk].get("subagent_roles")
        if isinstance(sroles, dict) and len(sroles) == 1:
            return str(next(iter(sroles.keys())))[:60] or "subagent"
    return "subagent"


def _same_harness_model_hint(models_by_harness_tier, harness, tier):
    ctr = models_by_harness_tier.get((harness, tier))
    if not ctr:
        return ""
    return min(ctr.items(), key=lambda kv: (-kv[1], kv[0]))[0]


def _build_routing_recommendations(by_shape_rows, unchecked, models_by_harness_tier, shadow_by_key=None):
    recs = []
    shadow_map = shadow_by_key if isinstance(shadow_by_key, dict) else {}
    # 1. ADD_CHECK (P1, n >= 1): fast-tier irreversible_side_effect without stronger-tier check.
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
        alt = (
            _same_harness_model_hint(models_by_harness_tier, harness, "frontier")
            or _same_harness_model_hint(models_by_harness_tier, harness, "standard")
        )
        alt_hint = f" (e.g. {alt})" if alt else ""
        recs.append({
            "action": "ADD_CHECK",
            "priority": "P1",
            "harness": harness,
            "task_shape": "irreversible_side_effect",
            "model": model,
            "model_tier": "fast",
            "suggested_tier": "standard_or_frontier_check",
            "sessions": len(items),
            "action_counts": action_counts,
            "sample_sessions": sample_sessions,
            "target": f"{harness}:{model} (irreversible_side_effect)",
            "reason": (
                f"{len(items)} fast-tier {model} session(s) in {harness} ran remote/non-temp "
                f"irreversible side effects ({counts_str}{sess_suffix}) without stronger-tier verification."
            ),
            "suggestion": f"Add a stronger-tier check{alt_hint} or pre-action gate within {harness} before {model} executes {cmd_str}.",
        })

    # 2. ESCALATE & DOWNGRADE (P2, n >= 3, strictly within-harness).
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
        escape_rate = row["review_escapes"] / float(n)
        cf = row["check_failures"]
        cf_per_sess = cf / float(n)
        c_loops = row["check_retry_loops"]
        c_runs = row["check_runs"]
        c_fail_rate = row["check_failure_rate"]
        np_rate = row["non_path_error_rate"]
        np_per_sess = row["non_path_errors_per_session"]
        srow = shadow_map.get((harness, shape, model))

        if tier in ("fast", "standard"):
            reasons = []
            if sr is not None and sr <= 60.0:
                reasons.append(f"{sr:.0f}% success rate")
            if esc_rate >= 0.30:
                reasons.append(f"{row['sessions_with_escalation']}/{n} escalated mid-session")
            if cf_per_sess >= 1.0 or c_loops >= 2 or (c_runs >= 3 and c_fail_rate >= 0.35):
                loop_txt = f", {c_loops} retry loop(s)" if c_loops else ""
                reasons.append(f"{cf} check failure(s) ({cf_per_sess:.1f}/sess{loop_txt})")
            if row["review_escapes"] >= 1 and escape_rate >= 0.30:
                reasons.append(f"{row['review_escapes']} PR review escape(s)")
            if srow and srow["sampled"] >= 3 and srow["miss_rate_pct"] >= 20.0:
                reasons.append(f"{srow['misses']}/{srow['sampled']} shadow-rerun silent misses ({srow['miss_rate_pct']:.1f}%)")
            if np_per_sess >= 2.0 or np_rate >= 0.25:
                reasons.append(f"{np_per_sess:.1f} non-path errors/sess ({np_rate * 100:.0f}% error rate)")
            if reasons:
                next_tier = "frontier" if (tier == "standard" or shape in ("debugging", "irreversible_side_effect")) else "standard"
                alt = _same_harness_model_hint(models_by_harness_tier, harness, next_tier)
                alt_hint = f" (e.g. {alt})" if alt else ""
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
                    "reason": f"{n} {tier}-tier {model} sessions in {harness} on {shape}: " + "; ".join(reasons) + ".",
                    "suggestion": f"Route {shape} tasks in {harness} up to {next_tier} tier{alt_hint} instead of {model}.",
                })

        elif tier == "frontier" and shape in _SIMPLE_SHAPES:
            clean_outcome = (sr is None) or (sr >= 80.0)
            shape_shadow_misses = [
                sv["miss_rate_pct"]
                for (sh_h, sh_s, _), sv in shadow_map.items()
                if sh_h == harness and sh_s == shape
            ]
            shadow_ok = (not shape_shadow_misses) or (max(shape_shadow_misses) < 10.0)
            if (
                clean_outcome
                and row["review_escapes"] == 0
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
                sr_txt = f", {sr:.0f}% success" if sr is not None else ""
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
                    "reason": f"{n} frontier {model} sessions in {harness} on simple {shape} tasks ran cleanly ({row['errors_per_session']:.1f} errors/sess, 0 escapes{sr_txt}).",
                    "suggestion": f"Downgrade {shape} tasks in {harness} from {model} to a {lower_tier}-tier model{alt_hint} within {harness}.",
                })

    order = {"ADD_CHECK": 0, "ESCALATE": 1, "DOWNGRADE": 2}
    recs.sort(key=lambda r: (order.get(r["action"], 9), -r["sessions"], r["harness"], r["task_shape"], r["model"]))
    return recs


def compute_routing_scorecard(metas, facets=None, review_escapes=None, children=None, routing_evals=None):
    """Aggregate task_shape x model scorecard and within-harness recommendations."""
    if isinstance(metas, dict):
        metas_dict = {k: m for k, m in metas.items() if isinstance(m, dict)}
    elif isinstance(metas, list):
        metas_dict = {safe_key(m.get("harness"), m.get("id")): m for m in metas if isinstance(m, dict)}
    else:
        metas_dict = {}

    shadow_audit = summarize_shadow_audit(routing_evals) if routing_evals else None
    if not metas_dict:
        return {
            "sessions_analyzed": 0,
            "by_shape_model": [],
            "by_role_model": [],
            "escalations": {
                "total_transitions": 0, "up_count": 0, "down_count": 0, "lateral_count": 0,
                "sessions_with_escalation": 0, "escalation_rate_pct": 0.0, "pairs": [],
            },
            "unchecked_side_effects": [],
            "unchecked_side_effects_count": 0,
            "overrouted_frontier_pct": 0.0,
            "shadow_audit": shadow_audit,
            "recommendations": [],
        }

    facets = facets if isinstance(facets, dict) else {}
    overrides = load_model_tier_overrides()
    tree = build_session_tree(metas_dict)
    parent_of = tree["parent_of"]
    descendants_of = tree["descendants_of"]
    child_keys = set(children or ()) | set(tree["children"])

    session_info = {}
    models_by_harness_tier = defaultdict(Counter)
    for k, m in metas_dict.items():
        harness = str(m.get("harness") or "unknown")
        model = _meta_primary_model(m)
        tier = _meta_tier(m, model, overrides)
        if model != "unknown" and tier != "unknown":
            models_by_harness_tier[(harness, tier)][model] += 1
        session_info[k] = (harness, model, tier)

    shape_buckets = defaultdict(lambda: {
        "sessions": 0, "tokens": 0, "tool_calls": 0, "tool_errors": 0,
        "non_path_errors": 0, "check_runs": 0, "check_failures": 0, "check_retry_loops": 0,
        "escalations": 0, "sessions_with_escalation": 0, "review_escapes": 0,
        "outcomes": Counter(), "facets_count": 0,
    })
    role_buckets = defaultdict(lambda: {
        "sessions": 0, "tokens": 0, "tool_errors": 0, "escalations": 0,
        "review_escapes": 0, "outcomes": Counter(), "facets_count": 0,
    })
    trans_pairs = defaultdict(lambda: {"count": 0, "err_sum": 0})
    total_trans = up_cnt = down_cnt = lat_cnt = sess_with_esc = 0
    simple_total = simple_frontier = 0
    unchecked = []

    for k in sorted(metas_dict):
        m = metas_dict[k]
        harness, model, tier = session_info[k]
        sid = str(m.get("id") or k)
        shape = str(m.get("task_shape") or "")
        if shape not in VALID_TASK_SHAPES:
            shape = classify_task_shape(
                side_effects=m.get("side_effects"),
                tools=m.get("tools"),
                errors=m.get("errors"),
                interjection_reasons=m.get("interjection_reasons"),
                subagents=m.get("subagents"),
                tool_calls=m.get("tool_calls"),
            )
        tokens = _meta_tokens(m)
        t_calls = safe_int(m.get("tool_calls"), 0) or sum(safe_int(v, 0) for v in (m.get("tools") or {}).values())
        t_errs = sum(safe_int(v, 0) for v in (m.get("errors") or {}).values())
        if "non_path_errors" in m and m.get("non_path_errors") is not None:
            np_errs = max(0, safe_int(m.get("non_path_errors"), 0))
        else:
            fnf = safe_int((m.get("error_categories") or {}).get("File Not Found"), 0) if isinstance(m.get("error_categories"), dict) else 0
            np_errs = max(0, t_errs - fnf)
        c_runs = sum(safe_int(v, 0) for v in (m.get("check_runs") or {}).values()) if isinstance(m.get("check_runs"), dict) else 0
        if "check_failures_total" in m and m.get("check_failures_total") is not None:
            c_fails = max(0, safe_int(m.get("check_failures_total"), 0))
        else:
            c_fails = sum(safe_int(v, 0) for v in (m.get("check_failures") or {}).values()) if isinstance(m.get("check_failures"), dict) else 0
        c_loops = max(0, safe_int(m.get("check_retry_loops"), 0))
        r_esc = _session_review_escapes(review_escapes, k, sid)

        transitions = m.get("model_transitions") if isinstance(m.get("model_transitions"), list) else []
        sess_up = 0
        for tr in transitions:
            if not isinstance(tr, dict):
                continue
            d = str(tr.get("direction") or "lateral")
            total_trans += 1
            if d == "up":
                up_cnt += 1
                sess_up += 1
            elif d == "down":
                down_cnt += 1
            else:
                lat_cnt += 1
            pkey = (
                harness, str(tr.get("from") or ""), str(tr.get("to") or ""),
                str(tr.get("from_tier") or "unknown"), str(tr.get("to_tier") or "unknown"), d,
            )
            trans_pairs[pkey]["count"] += 1
            trans_pairs[pkey]["err_sum"] += safe_int(tr.get("preceding_errors"), 0)
        if sess_up > 0:
            sess_with_esc += 1

        if shape in _SIMPLE_SHAPES:
            simple_total += 1
            if tier == "frontier":
                simple_frontier += 1

        side_effects = m.get("side_effects") if isinstance(m.get("side_effects"), list) else []
        se_has_tier = any(isinstance(se, dict) and se.get("tier") in _TIER_RANK for se in side_effects)
        has_fast_se = (
            any(isinstance(se, dict) and se.get("tier") == "fast" for se in side_effects)
            if se_has_tier else (tier == "fast")
        )
        if side_effects and has_fast_se:
            checked = bool(m.get("checked_by_stronger_tier"))
            fast_rank = _TIER_RANK["fast"]
            if not checked and not se_has_tier:
                for tr in transitions:
                    if isinstance(tr, dict):
                        r_from = _TIER_RANK.get(str(tr.get("from_tier") or ""), 0)
                        r_to = _TIER_RANK.get(str(tr.get("to_tier") or ""), 0)
                        if r_to > fast_rank and r_to > r_from:
                            checked = True
                            break
            if not checked:
                cur = parent_of.get(k)
                seen_anc = set()
                while cur and cur not in seen_anc:
                    seen_anc.add(cur)
                    if _TIER_RANK.get(session_info.get(cur, ("", "", "unknown"))[2], 0) > fast_rank:
                        checked = True
                        break
                    cur = parent_of.get(cur)
            if not checked:
                for dk in descendants_of.get(k, ()):
                    if _TIER_RANK.get(session_info.get(dk, ("", "", "unknown"))[2], 0) > fast_rank:
                        checked = True
                        break
            if not checked:
                se_model = model
                if tier != "fast":
                    tbm = m.get("tokens_by_model") if isinstance(m.get("tokens_by_model"), dict) else {}
                    fast_models = sorted(
                        clean_model_name(mn)
                        for mn in tbm
                        if clean_model_name(mn) and classify_model_tier(mn, overrides=overrides) == "fast"
                    )
                    if fast_models:
                        se_model = fast_models[0]
                flagged_se = (
                    [se for se in side_effects if isinstance(se, dict) and se.get("tier") == "fast"]
                    if se_has_tier
                    else [se for se in side_effects if isinstance(se, dict)]
                )
                unchecked.append({
                    "session_id": sid,
                    "harness": harness,
                    "model": se_model,
                    "model_tier": "fast",
                    "side_effects": flagged_se,
                })

        facet = facets.get(k) if isinstance(facets.get(k), dict) else None
        outcome = str(facet.get("outcome") or "") if facet else ""

        sb = shape_buckets[(shape, harness, model, tier)]
        sb["sessions"] += 1
        sb["tokens"] += tokens
        sb["tool_calls"] += t_calls
        sb["tool_errors"] += t_errs
        sb["non_path_errors"] += np_errs
        sb["check_runs"] += c_runs
        sb["check_failures"] += c_fails
        sb["check_retry_loops"] += c_loops
        sb["escalations"] += sess_up
        if sess_up > 0:
            sb["sessions_with_escalation"] += 1
        sb["review_escapes"] += r_esc
        if outcome:
            sb["outcomes"][outcome] += 1
            sb["facets_count"] += 1

        role = _resolve_role(k, m, child_keys, parent_of, metas_dict)
        rb = role_buckets[(role, harness, model, tier)]
        rb["sessions"] += 1
        rb["tokens"] += tokens
        rb["tool_errors"] += t_errs
        rb["escalations"] += sess_up
        rb["review_escapes"] += r_esc
        if outcome:
            rb["outcomes"][outcome] += 1
            rb["facets_count"] += 1

    def _success_rate(outcomes_ctr, f_cnt):
        if f_cnt <= 0:
            return None
        good = outcomes_ctr.get("fully_achieved", 0) + outcomes_ctr.get("mostly_achieved", 0)
        return round(100.0 * good / float(f_cnt), 1)

    shadow_by_key = {}
    if isinstance(shadow_audit, dict):
        for srow in (shadow_audit.get("by_shape_model") or []):
            if isinstance(srow, dict):
                shadow_by_key[(srow["harness"], srow["task_shape"], srow["model"])] = srow

    by_shape_rows = []
    for (shape, harness, model, tier), b in sorted(shape_buckets.items(), key=lambda kv: (-kv[1]["sessions"], kv[0])):
        n = b["sessions"]
        row_out = {
            "task_shape": shape,
            "harness": harness,
            "model": model,
            "model_tier": tier,
            "sessions": n,
            "tokens": b["tokens"],
            "avg_tokens": int(round(b["tokens"] / float(n))) if n else 0,
            "tool_calls": b["tool_calls"],
            "tool_errors": b["tool_errors"],
            "error_rate": round(b["tool_errors"] / float(b["tool_calls"]), 4) if b["tool_calls"] > 0 else 0.0,
            "errors_per_session": round(b["tool_errors"] / float(n), 2) if n else 0.0,
            "non_path_errors": b["non_path_errors"],
            "non_path_error_rate": round(b["non_path_errors"] / float(b["tool_calls"]), 4) if b["tool_calls"] > 0 else 0.0,
            "non_path_errors_per_session": round(b["non_path_errors"] / float(n), 2) if n else 0.0,
            "check_runs": b["check_runs"],
            "check_failures": b["check_failures"],
            "check_failure_rate": round(b["check_failures"] / float(b["check_runs"]), 4) if b["check_runs"] > 0 else 0.0,
            "check_retry_loops": b["check_retry_loops"],
            "escalations": b["escalations"],
            "sessions_with_escalation": b["sessions_with_escalation"],
            "review_escapes": b["review_escapes"],
            "outcomes": dict(b["outcomes"]),
            "facets_count": b["facets_count"],
            "success_rate": _success_rate(b["outcomes"], b["facets_count"]),
        }
        srow = shadow_by_key.get((harness, shape, model))
        if srow:
            row_out["shadow_sampled"] = srow["sampled"]
            row_out["shadow_misses"] = srow["misses"]
            row_out["shadow_miss_rate_pct"] = srow["miss_rate_pct"]
        by_shape_rows.append(row_out)

    by_role_rows = []
    for (role, harness, model, tier), b in sorted(
        role_buckets.items(),
        key=lambda kv: (0 if kv[0][0] == "main" else 1, -kv[1]["sessions"], kv[0]),
    ):
        n = b["sessions"]
        by_role_rows.append({
            "role": role,
            "harness": harness,
            "model": model,
            "model_tier": tier,
            "sessions": n,
            "tokens": b["tokens"],
            "avg_tokens": int(round(b["tokens"] / float(n))) if n else 0,
            "tool_errors": b["tool_errors"],
            "escalations": b["escalations"],
            "review_escapes": b["review_escapes"],
            "success_rate": _success_rate(b["outcomes"], b["facets_count"]),
        })

    pairs = []
    for (harness, m1, m2, t1, t2, d), info in sorted(
        trans_pairs.items(), key=lambda kv: (-kv[1]["count"], kv[0])
    ):
        pairs.append({
            "harness": harness,
            "from": m1,
            "to": m2,
            "from_tier": t1,
            "to_tier": t2,
            "direction": d,
            "count": info["count"],
            "avg_preceding_errors": round(info["err_sum"] / float(info["count"]), 2),
        })

    recs = _build_routing_recommendations(
        by_shape_rows, unchecked, models_by_harness_tier, shadow_by_key=shadow_by_key
    )
    total_sessions = len(metas_dict)
    return {
        "sessions_analyzed": total_sessions,
        "by_shape_model": by_shape_rows,
        "by_role_model": by_role_rows,
        "escalations": {
            "total_transitions": total_trans,
            "up_count": up_cnt,
            "down_count": down_cnt,
            "lateral_count": lat_cnt,
            "sessions_with_escalation": sess_with_esc,
            "escalation_rate_pct": round(100.0 * sess_with_esc / float(total_sessions), 1),
            "pairs": pairs[:12],
        },
        "unchecked_side_effects": unchecked,
        "unchecked_side_effects_count": len(unchecked),
        "overrouted_frontier_pct": round(100.0 * simple_frontier / float(simple_total), 1) if simple_total > 0 else 0.0,
        "shadow_audit": shadow_audit,
        "recommendations": recs,
    }
