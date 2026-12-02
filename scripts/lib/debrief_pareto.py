#!/usr/bin/env python3
"""Multi-objective Pareto front optimizer for controlled evals and observational scatter."""
import math

from debrief_common import safe_float, safe_int
from debrief_render_pareto import (  # noqa: F401
    _fmt_ov_tick,
    _render_observational_svg,
    _render_portfolio_svg,
    render_pareto_card,
)

# Conservative uncertainty margins so tiny measurement jitter never fabricates strict dominance.
DEFAULT_EVAL_NOISE_FLOOR = 0.05   # minimum separation on win_rate / trigger_f1
DEFAULT_OVERHEAD_ABS_TOL = 250.0  # minimum token separation on overhead / cost_delta
DEFAULT_OVERHEAD_REL_TOL = 0.10   # 10% relative tolerance on overhead / cost_delta
DEFAULT_FRICTION_ABS_TOL = 0.05   # minimum separation on friction / error delta
DEFAULT_LATENCY_ABS_TOL = 0.5     # minimum separation on latency_delta_s (seconds)
DEFAULT_LATENCY_REL_TOL = 0.10    # 10% relative tolerance on latency_delta_s

_CONTROLLED_QUALITY_SOURCES = ("eval_win_rate", "trigger_f1")


def _axis_margin(a, b, va, vb, noise_key=None, abs_floor=0.0, rel_tol=0.0):
    """Return the minimum separation required for `a` to strictly beat `b` on an axis."""
    margin = max(1e-9, float(abs_floor or 0.0))
    if rel_tol and rel_tol > 0.0:
        margin = max(margin, float(rel_tol) * max(abs(va), abs(vb)))
    if noise_key:
        na = safe_float(a.get(noise_key), 0.0)
        nb = safe_float(b.get(noise_key), 0.0)
        margin = max(margin, na, nb)
    return margin


def _dominates(a, b, specs):
    """Return True iff point `a` strictly Pareto-dominates `b` under noise-aware specs.

    Each spec is ``(key, direction, noise_key)`` or
    ``(key, direction, noise_key, abs_floor, rel_tol)``. Missing values on an
    axis make that axis neutral (never allow a missing value to fabricate
    dominance).
    """
    strictly_better = False
    comparable_axes = 0
    for spec in specs:
        key, direction, noise_key = spec[0], spec[1], spec[2]
        abs_floor = spec[3] if len(spec) > 3 else 0.0
        rel_tol = spec[4] if len(spec) > 4 else 0.0
        va, vb = a.get(key), b.get(key)
        if va is None or vb is None:
            continue
        comparable_axes += 1
        va, vb = float(va), float(vb)
        margin = _axis_margin(a, b, va, vb, noise_key, abs_floor, rel_tol)
        if direction == "max":
            if va < vb - 1e-9:
                return False
            if va - vb > margin:
                strictly_better = True
        else:
            if va > vb + 1e-9:
                return False
            if vb - va > margin:
                strictly_better = True
    return comparable_axes > 0 and strictly_better


def _partition_pareto(items, specs, id_key):
    """Split items into non-dominated frontier and dominated list with dominated_by IDs."""
    dom_by = {it[id_key]: [] for it in items}
    for i, b in enumerate(items):
        for j, a in enumerate(items):
            if i == j:
                continue
            if _dominates(a, b, specs):
                dom_by[b[id_key]].append(a[id_key])
    frontier = []
    dominated = []
    for it in items:
        cid = it[id_key]
        row = dict(it)
        if dom_by[cid]:
            row["pareto_status"] = "dominated"
            row["dominated_by"] = sorted(set(dom_by[cid]))
            dominated.append(row)
        else:
            row["pareto_status"] = "frontier"
            row["dominated_by"] = []
            frontier.append(row)
    return frontier, dominated


def _find_knee(frontier, specs, id_key):
    """Return the frontier item closest in normalized Euclidean distance to the utopia point."""
    if not frontier:
        return None
    if len(frontier) == 1:
        return frontier[0][id_key]
    bounds = {}
    for spec in specs:
        key, direction = spec[0], spec[1]
        vals = [float(it[key]) for it in frontier if it.get(key) is not None]
        if vals:
            bounds[key] = (min(vals), max(vals), direction)
    best_id = None
    best_dist = float("inf")
    for it in frontier:
        sq = 0.0
        dims = 0
        for key, (lo, hi, direction) in bounds.items():
            v = it.get(key)
            if v is None:
                continue
            span = hi - lo
            norm = 1.0 if span <= 1e-12 else ((float(v) - lo) / span if direction == "max" else (hi - float(v)) / span)
            sq += (1.0 - norm) ** 2
            dims += 1
        dist = math.sqrt(sq / dims) if dims else float("inf")
        if dist < best_dist - 1e-12 or (abs(dist - best_dist) <= 1e-12 and str(it[id_key]) < str(best_id or "~")):
            best_dist = dist
            best_id = it[id_key]
    return best_id


def _hypervolume_2d(points):
    """Exact 2D hypervolume over (x in [0,1], y in [0,1]) relative to reference (0, 0)."""
    clean = [
        (max(0.0, min(1.0, float(x))), max(0.0, min(1.0, float(y))))
        for x, y in points
        if x is not None and y is not None
    ]
    if not clean:
        return None
    clean.sort(key=lambda p: (-p[0], -p[1]))
    env = []
    max_y = -1.0
    for x, y in clean:
        if y > max_y:
            env.append((x, y))
            max_y = y
    env.reverse()  # x ascending, y descending
    area = 0.0
    prev_x = 0.0
    for x, y in env:
        if x > prev_x:
            area += (x - prev_x) * y
            prev_x = x
    return round(area, 4)


def _version_cost_efficiency(cost_delta, center=5000.0, scale=5000.0):
    """Map signed cost_delta into (0, 1) without clamping negative token savings.

    Shifts cost_delta into a fixed positive reference-point space centered at
    ``center`` tokens (+5k -> 0.50, 0 -> 0.75, -5k -> 0.833, -20k -> 0.917) so
    genuine token savings strictly increase hypervolume while staying
    comparable across snapshots.
    """
    d = (float(cost_delta) - center) / scale
    return 0.5 * (1.0 - d / (1.0 + abs(d)))


def _compute_version_fronts(eval_trends):
    """Compute per-(skill, harness) Pareto fronts over skill_sha versions."""
    per_skill = (eval_trends or {}).get("per_skill") or {}
    specs = (
        ("quality", "max", "noise_band", DEFAULT_EVAL_NOISE_FLOOR, 0.0),
        ("cost_delta", "min", None, DEFAULT_OVERHEAD_ABS_TOL, DEFAULT_OVERHEAD_REL_TOL),
        ("friction_delta", "min", None, DEFAULT_FRICTION_ABS_TOL, 0.0),
        ("latency_delta_s", "min", None, DEFAULT_LATENCY_ABS_TOL, DEFAULT_LATENCY_REL_TOL),
    )
    fronts = []
    regressions = []
    hvs = []
    for skill, rows in sorted(per_skill.items()):
        if not isinstance(rows, list):
            continue
        by_harness = {}
        for r in rows:
            if isinstance(r, dict):
                by_harness.setdefault(str(r.get("harness") or "unknown"), []).append(r)
        for harness, hrows in sorted(by_harness.items()):
            if len(hrows) < 2:
                continue
            pts = []
            for r in hrows:
                q = r.get("win_rate") if r.get("win_rate") is not None else r.get("pass_rate_with")
                cin, cout = r.get("cost_delta_in"), r.get("cost_delta_out")
                cost = (float(cin or 0) + float(cout or 0)) if (cin is not None or cout is not None) else None
                err_d = r.get("tool_errors_delta")
                lat_d = r.get("latency_delta_s")
                pts.append({
                    "sha": str(r.get("sha_short") or r.get("skill_sha") or "unversioned"),
                    "skill_sha": r.get("skill_sha"),
                    "last_recorded_at": r.get("last_recorded_at") or "",
                    "quality": round(float(q), 4) if q is not None else None,
                    "noise_band": max(DEFAULT_EVAL_NOISE_FLOOR, safe_float(r.get("noise_band"), 0.0)),
                    "cost_delta": round(cost, 1) if cost is not None else None,
                    "friction_delta": round(float(err_d), 4) if err_d is not None else None,
                    "latency_delta_s": round(float(lat_d), 4) if lat_d is not None else None,
                })
            frontier, dominated = _partition_pareto(pts, specs, "sha")
            knee_sha = _find_knee(frontier, specs, "sha")
            for f in frontier:
                f["is_knee"] = f["sha"] == knee_sha

            hv_pts = []
            for f in frontier:
                if f["quality"] is not None:
                    c = float(f["cost_delta"]) if f["cost_delta"] is not None else 0.0
                    hv_pts.append((_version_cost_efficiency(c), f["quality"]))
            hv = _hypervolume_2d(hv_pts)
            if hv is not None:
                hvs.append(hv)

            head_pt = pts[-1]
            head_dom = next((d for d in dominated if d["sha"] == head_pt["sha"]), None)
            if head_dom:
                regressions.append({
                    "skill": skill,
                    "harness": harness,
                    "head_sha": head_pt["sha"],
                    "dominated_by": head_dom["dominated_by"],
                    "head_quality": head_pt["quality"],
                    "head_cost_delta": head_pt["cost_delta"],
                })
            fronts.append({
                "skill": skill,
                "harness": harness,
                "versions_count": len(pts),
                "frontier": frontier,
                "dominated": dominated,
                "knee_sha": knee_sha,
                "hypervolume": hv,
                "head_sha": head_pt["sha"],
                "head_regressed": bool(head_dom),
            })
    return fronts, regressions, (round(sum(hvs) / len(hvs), 4) if hvs else None)


def _compute_portfolio_fronts(skill_table):
    """Compute controlled-eval Pareto fronts and descriptive live observational scatter.

    Strict Pareto dominance runs ONLY on controlled eval rows
    (``eval_win_rate`` or ``trigger_f1``). Observational live rows lacking evals
    are returned separately in ``observational_scatter`` without circular
    effectiveness scoring or Pareto dominance labels.
    """
    strata = {}
    observational = []
    for row in skill_table or []:
        sk = row.get("skill")
        loads = safe_int(row.get("mined_loads"), 0)
        if not sk or loads < 5:
            continue
        tax = safe_float(row.get("estimated_context_tax_tokens"), 0.0)
        ov_per_load = round(tax / loads, 1)
        err_rate = round(safe_float(row.get("error_rate_per_session"), 0.0), 4)
        red_rate = round(safe_float(row.get("redirect_interjections"), 0.0) / float(loads), 4)
        forced_rate = (
            round(safe_float(row.get("forced_pct"), 0.0) / 100.0, 4)
            if (row.get("forced_pct") is not None and safe_int(row.get("hook_loads"), 0) >= 3)
            else 0.0
        )
        fric = round(err_rate + red_rate + forced_rate, 4)

        if row.get("eval_win_rate") is not None:
            q_src = "eval_win_rate"
            eff = round(safe_float(row.get("eval_win_rate"), 0.0), 4)
            noise = max(DEFAULT_EVAL_NOISE_FLOOR, safe_float(row.get("eval_noise_band"), 0.0))
        elif row.get("trigger_f1") is not None:
            q_src = "trigger_f1"
            eff = round(safe_float(row.get("trigger_f1"), 0.0), 4)
            noise = max(DEFAULT_EVAL_NOISE_FLOOR, safe_float(row.get("trigger_noise_band"), 0.0))
        else:
            observational.append({
                "skill": sk,
                "loads": loads,
                "overhead_per_load": ov_per_load,
                "friction_per_load": fric,
                "error_rate_per_session": err_rate,
                "redirect_rate_per_load": red_rate,
                "forced_rate": forced_rate,
            })
            continue

        raw_stratum = str(row.get("stratum") or row.get("pareto_stratum") or "").strip()
        stratum = raw_stratum or q_src
        strata.setdefault((stratum, q_src), []).append({
            "skill": sk,
            "loads": loads,
            "effectiveness": eff,
            "noise_band": noise,
            "overhead_per_load": ov_per_load,
            "friction_per_load": fric,
            "stratum": stratum,
            "quality_source": q_src,
        })

    specs = (
        ("effectiveness", "max", "noise_band", DEFAULT_EVAL_NOISE_FLOOR, 0.0),
        ("overhead_per_load", "min", None, DEFAULT_OVERHEAD_ABS_TOL, DEFAULT_OVERHEAD_REL_TOL),
        ("friction_per_load", "min", None, DEFAULT_FRICTION_ABS_TOL, 0.0),
    )
    out = []
    all_dominated = []
    for (stratum, q_src), items in sorted(strata.items()):
        if q_src not in _CONTROLLED_QUALITY_SOURCES or len(items) < 2:
            continue
        frontier, dominated = _partition_pareto(items, specs, "skill")
        knee_skill = _find_knee(frontier, specs, "skill")
        for f in frontier:
            f["is_knee"] = f["skill"] == knee_skill
        hv = _hypervolume_2d([
            (1.0 / (1.0 + max(0.0, f["overhead_per_load"]) / 5_000_000.0), f["effectiveness"])
            for f in frontier
        ])
        out.append({
            "stratum": stratum,
            "quality_source": q_src,
            "skills_count": len(items),
            "frontier": frontier,
            "dominated": dominated,
            "knee_skill": knee_skill,
            "hypervolume": hv,
        })
        all_dominated.extend(dominated)
    observational.sort(key=lambda p: (-p["loads"], p["skill"]))
    return out, all_dominated, observational


def compute_pareto_analysis(skill_table, eval_trends=None):
    """Compute controlled-eval Skill Version / Portfolio Pareto fronts and live observational scatter."""
    v_fronts, v_regs, mean_vhv = _compute_version_fronts(eval_trends)
    p_fronts, p_dom, obs_scatter = _compute_portfolio_fronts(skill_table)
    p_hvs = [f["hypervolume"] for f in p_fronts if f.get("hypervolume") is not None]
    mean_phv = round(sum(p_hvs) / len(p_hvs), 4) if p_hvs else None
    return {
        "version_fronts": v_fronts,
        "head_regressions": v_regs,
        "portfolio_fronts": p_fronts,
        "portfolio_dominated": p_dom,
        "observational_scatter": obs_scatter,
        "summary": {
            "version_series": len(v_fronts),
            "head_regressions_count": len(v_regs),
            "portfolio_strata": len(p_fronts),
            "portfolio_dominated_count": len(p_dom),
            "observational_skills_count": len(obs_scatter),
            "mean_version_hv": mean_vhv,
            "mean_portfolio_hv": mean_phv,
        },
    }
