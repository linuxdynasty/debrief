#!/usr/bin/env python3
"""Report snapshots, report-to-report diffs, and recommendation accountability verification."""
import datetime
import hashlib
import json
import os
import subprocess
import sys

from debrief_common import atomic_write_json, default_reports_dir, read_json, safe_float, safe_int, ts_to_epoch
from debrief_format import extract_cache_pct
from debrief_radar import compare_radar_profiles, compute_radar_profile
from debrief_repos import canonical_repo_id, repo_paths_from_aggregate
from debrief_skill_costs import classify_skill_path, default_skill_dirs

SNAPSHOT_SCHEMA_VERSION = 1

_MIN_VERIFY_SAMPLES = 5
_MIN_CARRYOVER_HOURS = 24.0
_METRIC_MIN_MARGINS = {
    "errors_per_session": 0.05,
    "forced_pct": 5.0,
    "redirect_rate_per_session": 0.05,
    "redirect_per_session": 0.05,
    "eval_win_rate": 0.02,
    "trigger_f1": 0.02,
    "review_unanswered_pct": 5.0,
    "review_timing_noise_rate": 0.05,
    "review_timing_noise_p1": 1.0,
    "skill_on_disk_bytes": 1.0,
    "post_edit_verified_pct": 5.0,
    "false_green_rate_pct": 5.0,
    "repeated_chains_count": 1.0,
}
_EVAL_METRICS = frozenset({
    "eval_win_rate",
    "trigger_f1",
    "eval_mean_win_rate",
    "trigger_mean_f1",
    "review_unanswered_pct",
    "skill_on_disk_bytes",
})


def _fail(msg, code=2):
    sys.stderr.write(str(msg).rstrip("\n") + "\n")
    raise SystemExit(code)


def default_snapshots_dir(reports_dir=None):
    return os.path.join(reports_dir or default_reports_dir(), "snapshots")


def _file_sha256(path):
    if not path or not os.path.isfile(path):
        return None
    h = hashlib.sha256()
    try:
        with open(path, "rb") as fh:
            for chunk in iter(lambda: fh.read(65536), b""):
                h.update(chunk)
        return h.hexdigest()
    except OSError:
        return None


def _git_head(repo_path):
    if not repo_path or not os.path.isdir(repo_path):
        return None
    try:
        out = subprocess.check_output(
            ["git", "-C", repo_path, "rev-parse", "HEAD"],
            stderr=subprocess.DEVNULL,
            text=True,
            timeout=5,
        ).strip()
        return out or None
    except Exception:
        return None


def _git_touched_since(repo_path, prev_sha, rel_path):
    if not (repo_path and prev_sha and rel_path and os.path.isdir(repo_path)):
        return []
    try:
        out = subprocess.check_output(
            ["git", "-C", repo_path, "log", "--format=%h", f"{prev_sha}..HEAD", "--", rel_path],
            stderr=subprocess.DEVNULL,
            text=True,
            timeout=5,
        ).strip()
        return [ln.strip() for ln in out.splitlines() if ln.strip()]
    except Exception:
        return []


def _resolve_target_path(target, repo_paths=None, skills_dirs=None):
    """Best-effort local path for a recommendation target (skill name or repo file)."""
    if not target:
        return None, None
    t = str(target).strip()
    if os.path.isfile(t):
        return t, None
    # Skill name lookup in explicit skills_dirs, DEBRIEF_SKILLS_DIRS, or auto-discovered skill dirs
    if skills_dirs:
        search_skill_dirs = [os.path.expanduser(str(d)) for d in skills_dirs if str(d).strip()]
        for rp in repo_paths or []:
            if rp and os.path.isdir(os.path.join(rp, "skills")):
                search_skill_dirs.append(os.path.join(rp, "skills"))
    else:
        env_dirs = [os.path.expanduser(d) for d in (os.environ.get("DEBRIEF_SKILLS_DIRS") or "").split(os.pathsep) if d.strip()]
        search_skill_dirs = env_dirs or default_skill_dirs(repo_paths=repo_paths)
    for sd in search_skill_dirs:
        if not sd or not os.path.isdir(sd):
            continue
        direct = os.path.join(sd, t, "SKILL.md")
        if os.path.isfile(direct):
            return direct, os.path.join(t, "SKILL.md")
        try:
            subdirs = sorted(os.listdir(sd))
        except OSError:
            subdirs = []
        for sub in subdirs:
            cand = os.path.join(sd, sub, t, "SKILL.md")
            if os.path.isfile(cand):
                return cand, os.path.join(sub, t, "SKILL.md")
    for rp in repo_paths or []:
        if not rp:
            continue
        cand = os.path.join(rp, t)
        if os.path.isfile(cand):
            return cand, t
    return None, None


def _rec_id(kind, action, target):
    raw = f"{kind}|{action}|{str(target or '').strip().lower()}"
    return "rec_" + hashlib.sha256(raw.encode("utf-8")).hexdigest()[:12]


def _extract_kpis(agg):
    meta = agg.get("meta") or {}
    charts = agg.get("charts") or {}
    by_h = agg.get("by_harness") or {}
    skills = agg.get("skill_table") or []
    tot_sess = sum(safe_int(v.get("sessions"), 0) for v in by_h.values())
    top_sess = safe_int(meta.get("top_level_sessions"), 0)
    tot_errs = sum(safe_int(v.get("errors"), 0) for v in by_h.values())
    hook_tot = (agg.get("hook_health") or {}).get("totals") or {}
    redirs = safe_int((charts.get("interjection_reasons") or {}).get("redirect_goal"), 0)
    totals = (agg.get("skill_costs") or {}).get("totals") or {}
    tot_tokens = safe_int(totals.get("tokens_in"), 0) + safe_int(totals.get("tokens_out"), 0)
    cache_hit_pct = extract_cache_pct(agg, as_percent=True, decimals=2)
    eval_wrs = [safe_float(r.get("eval_win_rate"), -1.0) for r in skills if r.get("eval_win_rate") is not None]
    eval_wrs = [w for w in eval_wrs if 0.0 <= w <= 1.0]
    f1s = [safe_float(r.get("trigger_f1"), -1.0) for r in skills if r.get("trigger_f1") is not None]
    f1s = [f for f in f1s if 0.0 <= f <= 1.0]
    rev = agg.get("review_escapes") if isinstance(agg.get("review_escapes"), dict) else {}
    prs_rev = safe_int(rev.get("prs_reviewed"), 0) if rev else 0
    serious_pr_bugs = (
        safe_int(rev.get("real_p0"), 0) + safe_int(rev.get("real_p1"), 0)
        if (rev and prs_rev > 0)
        else None
    )
    if rev and prs_rev > 0:
        if rev.get("prs_with_serious_escapes") is not None:
            prs_serious = max(0, min(prs_rev, safe_int(rev.get("prs_with_serious_escapes"), 0)))
        elif serious_pr_bugs == 0:
            prs_serious = 0
        else:
            prs_serious = max(0, min(prs_rev, safe_int(rev.get("prs_with_real_escapes"), 0)))
        if rev.get("clean_prs_pct") is not None:
            clean_prs_pct = round(max(0.0, min(100.0, safe_float(rev.get("clean_prs_pct"), 0.0))), 1)
        else:
            clean_prs_pct = round(100.0 * max(0, prs_rev - prs_serious) / float(prs_rev), 1)
    else:
        prs_serious = None
        clean_prs_pct = None
    forced_num = 0.0
    forced_den = 0
    for r in skills:
        hl = safe_int(r.get("hook_loads"), 0)
        fp = r.get("forced_pct")
        if hl >= 1 and fp is not None:
            fp_f = safe_float(fp, -1.0)
            if 0.0 <= fp_f <= 100.0:
                forced_num += hl * fp_f
                forced_den += hl
    skills_self_loaded_pct = round(100.0 - (forced_num / float(forced_den)), 1) if forced_den > 0 else None
    mr = agg.get("model_routing") if isinstance(agg.get("model_routing"), dict) else {}
    has_mr = safe_int(mr.get("sessions_analyzed"), 0) > 0
    mr_esc = mr.get("escalations") if isinstance(mr.get("escalations"), dict) else {}
    fd = agg.get("flow_determinism") if isinstance(agg.get("flow_determinism"), dict) else {}
    fd_k = fd.get("summary_kpis") if isinstance(fd.get("summary_kpis"), dict) else {}
    has_fd = bool(fd_k) and (
        safe_int(fd_k.get("code_editing_sessions"), 0) > 0
        or safe_int(fd_k.get("repeated_chains_count"), 0) > 0
        or safe_int(fd_k.get("oversized_skills_count"), 0) > 0
        or fd_k.get("false_green_rate_pct") is not None
    )
    return {
        "total_sessions": tot_sess,
        "top_level_sessions": top_sess,
        "total_errors": tot_errs,
        "errors_per_session": round(tot_errs / tot_sess, 4) if tot_sess > 0 else None,
        "errors_per_chat": round(tot_errs / top_sess, 4) if top_sess > 0 else None,
        "hook_blocked": safe_int(hook_tot.get("blocked"), 0),
        "hook_failed": safe_int(hook_tot.get("failed"), 0),
        "hook_timed_out": safe_int(hook_tot.get("timed_out"), 0),
        "hook_retry_loops": safe_int(hook_tot.get("retry_loops"), 0),
        "redirect_goal": redirs,
        "redirect_per_session": round(redirs / top_sess, 4) if top_sess > 0 else None,
        "skills_self_loaded_pct": skills_self_loaded_pct,
        "median_gap_s": charts.get("median_response_gap_s"),
        "total_tokens": tot_tokens,
        "cache_hit_pct": cache_hit_pct,
        "eval_mean_win_rate": round(sum(eval_wrs) / len(eval_wrs), 4) if eval_wrs else None,
        "trigger_mean_f1": round(sum(f1s) / len(f1s), 4) if f1s else None,
        "review_prs_reviewed": prs_rev if rev else None,
        "review_prs_with_serious_escapes": prs_serious,
        "clean_prs_pct": clean_prs_pct,
        "serious_pr_bugs": serious_pr_bugs,
        "review_escape_rate_pct": rev.get("escape_rate_pct"),
        "review_repeat_p1_rate_pct": rev.get("repeat_p1_rate_pct"),
        "review_timing_noise_p1": rev.get("timing_noise_p1"),
        "review_timing_noise_rate": (
            round(safe_float(rev.get("timing_noise_p1"), 0.0) / float(prs_rev), 4)
            if rev and prs_rev > 0 and rev.get("timing_noise_p1") is not None
            else None
        ),
        "review_unanswered_pct": rev.get("unanswered_pct"),
        "routing_escalation_rate_pct": mr_esc.get("escalation_rate_pct") if has_mr else None,
        "routing_overrouted_frontier_pct": mr.get("overrouted_frontier_pct") if has_mr else None,
        "routing_unchecked_side_effects": safe_int(mr.get("unchecked_side_effects_count"), 0) if has_mr else None,
        "post_edit_verified_pct": fd_k.get("verification_rate_pct") if has_fd else None,
        "code_editing_sessions": safe_int(fd_k.get("code_editing_sessions"), 0) if has_fd else None,
        "unverified_finishes": safe_int(fd_k.get("unverified_finishes"), 0) if has_fd else None,
        "repeated_chains_count": safe_int(fd_k.get("repeated_chains_count"), 0) if has_fd else None,
        "oversized_skills_count": safe_int(fd_k.get("oversized_skills_count"), 0) if has_fd else None,
        "false_green_rate_pct": fd_k.get("false_green_rate_pct") if has_fd else None,
        "false_green_sessions": safe_int(fd_k.get("false_green_sessions"), 0) if (has_fd and fd_k.get("false_green_rate_pct") is not None) else None,
    }


def _skill_metrics_map(agg, skills_dirs=None, repo_paths=None):
    out = {}
    trends = (agg.get("eval_trends") or {}).get("per_skill") or {}
    cp_skills = (agg.get("changepoints") or {}).get("skills") or {}
    for row in agg.get("skill_table") or []:
        sk = row.get("skill")
        if not sk:
            continue
        loads = safe_int(row.get("mined_loads"), 0)
        tax = safe_float(row.get("estimated_context_tax_tokens"), 0.0)
        fp, _ = _resolve_target_path(sk, repo_paths=repo_paths, skills_dirs=skills_dirs)
        sha = _file_sha256(fp)
        if not sha and sk in trends:
            tval = trends.get(sk)
            if isinstance(tval, list) and tval:
                sha = (tval[-1] or {}).get("skill_sha") or sha
            elif isinstance(tval, dict):
                for entries in tval.values():
                    if isinstance(entries, list) and entries:
                        sha = (entries[-1] or {}).get("skill_sha") or sha
        redirs = round(safe_float(row.get("redirect_interjections"), 0.0), 2)
        entry = {
            "mined_loads": loads,
            "hook_loads": safe_int(row.get("hook_loads"), 0),
            "forced_pct": row.get("forced_pct"),
            "overhead_tokens": round(tax, 1),
            "overhead_per_load": round(tax / loads, 1) if loads > 0 else None,
            "errors_per_session": row.get("error_rate_per_session"),
            "redirect_interjections": redirs,
            "redirect_rate_per_session": round(redirs / float(loads), 4) if loads > 0 else None,
            "papercut_open": safe_int(row.get("papercut_open"), 0),
            "papercut_fixed": safe_int(row.get("papercut_fixed"), 0),
            "eval_win_rate": row.get("eval_win_rate"),
            "eval_noise_band": row.get("eval_noise_band"),
            "trigger_f1": row.get("trigger_f1"),
            "skill_sha": sha,
            "skill_bytes": os.path.getsize(fp) if fp and os.path.isfile(fp) else None,
        }
        cp = cp_skills.get(sk) if isinstance(cp_skills.get(sk), dict) else None
        if cp:
            pre, post = cp.get("pre") or {}, cp.get("post") or {}
            entry["cp_post_loads"] = safe_int(post.get("loads"), 0)
            entry["cp_pre_errors"] = pre.get("errors_per_session")
            entry["cp_post_errors"] = post.get("errors_per_session")
            entry["cp_pre_redirects"] = pre.get("redirects_per_session")
            entry["cp_post_redirects"] = post.get("redirects_per_session")
            entry["cp_pre_overhead"] = pre.get("overhead_per_load")
            entry["cp_post_overhead"] = post.get("overhead_per_load")
            entry["cp_pre_forced_pct"] = pre.get("forced_pct")
            entry["cp_post_forced_pct"] = post.get("forced_pct")
        out[sk] = entry
    return out


def _pick_target_metric(action, target, sm_map, kpis, review_cat_counts=None, skill_bytes=None):
    t_low = str(target or "").strip().lower()
    prs_rev = safe_int((kpis or {}).get("review_prs_reviewed"), 0)
    if t_low.startswith("pre-push guard (") and t_low.endswith(")"):
        cat = t_low[len("pre-push guard ("):-1].strip()
        base_c = (review_cat_counts or {}).get(cat)
        base_r = round(float(base_c) / float(prs_rev), 4) if (base_c is not None and prs_rev > 0) else None
        return {"name": f"review_cat_rate:{cat}", "baseline": base_r, "direction": "min", "skill": None, "category": cat}
    if t_low == "pre-push unanswered-thread guard":
        return {"name": "review_unanswered_pct", "baseline": kpis.get("review_unanswered_pct"), "direction": "min", "skill": None}
    if t_low == "pr reviewer / ci timing":
        return {"name": "review_timing_noise_rate", "baseline": kpis.get("review_timing_noise_rate"), "direction": "min", "skill": None}
    if action == "remove":
        return {"name": "skill_on_disk_bytes", "baseline": skill_bytes, "direction": "min", "skill": target}
    sm = sm_map.get(target)
    if sm:
        if sm.get("forced_pct") is not None and safe_float(sm["forced_pct"], 0) >= 25.0:
            return {"name": "forced_pct", "baseline": sm["forced_pct"], "direction": "min", "skill": target}
        if sm.get("overhead_per_load") is not None and safe_float(sm["overhead_tokens"], 0) >= 50_000_000:
            return {"name": "overhead_per_load", "baseline": sm["overhead_per_load"], "direction": "min", "skill": target}
        if sm.get("errors_per_session") is not None and safe_float(sm["errors_per_session"], 0) >= 2.0:
            return {"name": "errors_per_session", "baseline": sm["errors_per_session"], "direction": "min", "skill": target}
        if sm.get("eval_win_rate") is not None:
            return {"name": "eval_win_rate", "baseline": sm["eval_win_rate"], "direction": "max", "skill": target}
        return {"name": "redirect_rate_per_session", "baseline": sm.get("redirect_rate_per_session"), "direction": "min", "skill": target}
    if action == "create":
        return {"name": "redirect_per_session", "baseline": kpis.get("redirect_per_session"), "direction": "min", "skill": None}
    return {"name": "errors_per_session", "baseline": kpis.get("errors_per_session"), "direction": "min", "skill": None}


def compute_run_fingerprint(
    metas=None,
    facets=None,
    repo_heads=None,
    github_files=None,
    hook_log_files=None,
    hook_event_count=0,
    scope_key="",
):
    """Compute a deterministic SHA-256 hex digest covering inputs that define a debrief run."""
    metas_map = metas if isinstance(metas, dict) else {}
    max_mtime = 0.0
    sess_sigs = []
    for k in sorted(metas_map):
        m = metas_map[k]
        if not isinstance(m, dict):
            continue
        smt = round(safe_float(m.get("source_mtime"), 0.0), 3)
        if smt > max_mtime:
            max_mtime = smt
        sess_sigs.append((
            str(k),
            smt,
            safe_int(m.get("source_size"), -1),
            safe_int(m.get("meta_version"), 0),
            str(m.get("cache_config_hash") or ""),
            round(safe_float(m.get("last_epoch"), 0.0), 3),
            safe_int(m.get("prompts"), 0),
            safe_int(m.get("tool_calls"), 0),
        ))

    facets_map = facets if isinstance(facets, dict) else {}
    facets_sig = ""
    if facets_map:
        fhash = hashlib.sha256()
        for k in sorted(facets_map):
            fhash.update(str(k).encode("utf-8"))
            fhash.update(b"=")
            fhash.update(
                json.dumps(facets_map[k], sort_keys=True, separators=(",", ":")).encode("utf-8")
            )
            fhash.update(b"\n")
        facets_sig = fhash.hexdigest()

    norm_heads = {
        str(k): str(v)
        for k, v in sorted((repo_heads or {}).items())
        if k and v
    }

    gh_sigs = []
    for p in sorted({os.path.abspath(str(x)) for x in (github_files or ()) if x}):
        if not os.path.isfile(p):
            continue
        try:
            st = os.stat(p)
            mt, sz = round(float(st.st_mtime), 3), int(st.st_size)
        except OSError:
            mt, sz = 0.0, -1
        synced_at = ""
        raw = read_json(p)
        if isinstance(raw, dict) and raw.get("synced_at"):
            synced_at = str(raw.get("synced_at"))
        gh_sigs.append((p, synced_at, mt, sz))

    log_sigs = []
    for p in sorted({os.path.realpath(str(x)) for x in (hook_log_files or ()) if x and os.path.isfile(x)}):
        try:
            st = os.stat(p)
            log_sigs.append((p, round(float(st.st_mtime), 3), int(st.st_size)))
        except OSError:
            continue

    payload = {
        "v": 1,
        "scope_key": str(scope_key or ""),
        "session_count": len(sess_sigs),
        "max_mtime": max_mtime,
        "sessions": sess_sigs,
        "facet_count": len(facets_map),
        "facets_sha256": facets_sig,
        "repo_heads": norm_heads,
        "github_cache": gh_sigs,
        "hook_logs": log_sigs,
        "hook_event_count": safe_int(hook_event_count, 0),
    }
    raw_bytes = json.dumps(payload, sort_keys=True, separators=(",", ":")).encode("utf-8")
    return hashlib.sha256(raw_bytes).hexdigest()


def build_snapshot(agg, syn=None, repo_paths=None, skills_dirs=None, snapshot_id=None, repo_heads=None):
    """Build a compact content-free snapshot JSON from aggregate (+ optional synthesis)."""
    now_iso = datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds")
    sid = snapshot_id or ("snap-" + datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%d-%H%M%S"))
    eff_repos = repo_paths_from_aggregate(agg, explicit_repos=repo_paths)
    kpis = _extract_kpis(agg)
    sm_map = _skill_metrics_map(agg, skills_dirs=skills_dirs, repo_paths=eff_repos)
    radar = agg.get("radar_profile") or compute_radar_profile(agg)
    rev_obj = agg.get("review_escapes") if isinstance(agg.get("review_escapes"), dict) else None
    review_cat_counts = (
        {
            str(c.get("category") or "").strip().lower(): safe_int(c.get("p0"), 0) + safe_int(c.get("p1"), 0) + safe_int(c.get("p2"), 0)
            for c in (rev_obj.get("by_category") or [])
            if isinstance(c, dict) and str(c.get("category") or "").strip()
        }
        if rev_obj and safe_int(rev_obj.get("prs_reviewed"), 0) > 0
        else None
    )
    if isinstance(repo_heads, dict):
        resolved_heads = {str(k): str(v) for k, v in repo_heads.items() if k and v}
    else:
        resolved_heads = {}
        for rp in eff_repos:
            head = _git_head(rp)
            if head:
                cid = canonical_repo_id(rp) or os.path.basename(os.path.abspath(rp))
                resolved_heads[cid] = head
        if not resolved_heads:
            meta_heads = (agg.get("meta") or {}).get("repo_heads")
            if isinstance(meta_heads, dict):
                resolved_heads = {str(k): str(v) for k, v in meta_heads.items() if k and v}

    resolved_meta = (agg.get("meta") or {}).get("resolved_repos")
    if isinstance(resolved_meta, list) and resolved_meta:
        resolved_repo_ids = sorted({
            str(r.get("canonical_id") or r.get("name") or "").strip()
            for r in resolved_meta
            if isinstance(r, dict) and str(r.get("canonical_id") or r.get("name") or "").strip()
        })
    else:
        resolved_repo_ids = sorted(resolved_heads.keys())

    # Carry forward carry_over_count / first_seen_at from prior accountability check if present
    prev_acct = {
        r["rec_id"]: r
        for r in ((agg.get("diff_from_prev") or {}).get("accountability") or [])
        if isinstance(r, dict) and r.get("rec_id")
    }
    recs = []
    seen = set()

    def _carried_pending_metric(prev_r, fallback_target, fallback_kind):
        pm = prev_r.get("metric") if isinstance(prev_r.get("metric"), dict) else {}
        prev_tm = prev_r.get("target_metric") if isinstance(prev_r.get("target_metric"), dict) else None
        if prev_tm is not None:
            orig_tm = dict(prev_tm)
            if orig_tm.get("baseline") is None and pm.get("prev") is not None:
                orig_tm["baseline"] = pm.get("prev")
            return orig_tm
        return {
            "name": pm.get("name"),
            "baseline": pm.get("prev"),
            "direction": pm.get("direction") or "min",
            "skill": fallback_target if fallback_kind == "skill_lifecycle" else None,
        }

    def add_rec(kind, action, target, summary, location=None, location_path=None, explicit_metric=None):
        rid = _rec_id(kind, action, target)
        if rid in seen:
            return
        seen.add(rid)
        fp, _ = _resolve_target_path(target, repo_paths=eff_repos, skills_dirs=skills_dirs)
        sk_bytes = os.path.getsize(fp) if (fp and os.path.isfile(fp)) else None
        if fp and not location:
            loc_info = classify_skill_path(fp, repo_paths=eff_repos)
            location = loc_info.get("label")
            location_path = loc_info.get("path")
        prev_r = prev_acct.get(rid) or {}
        if prev_r.get("status") == "implemented_pending_data":
            target_sha = (
                prev_r.get("prev_target_sha")
                if "prev_target_sha" in prev_r
                else (_file_sha256(fp) or (sm_map.get(target) or {}).get("skill_sha"))
            )
            target_metric = _carried_pending_metric(prev_r, target, kind)
            carry_over = 0
        else:
            target_sha = _file_sha256(fp) or (sm_map.get(target) or {}).get("skill_sha")
            if isinstance(explicit_metric, dict):
                target_metric = dict(explicit_metric)
                if target_metric.get("name") == "skill_on_disk_bytes" and target_metric.get("baseline") is None:
                    target_metric["baseline"] = sk_bytes
            else:
                target_metric = _pick_target_metric(
                    action, target, sm_map, kpis, review_cat_counts=review_cat_counts, skill_bytes=sk_bytes
                )
            carry_over = safe_int(prev_r.get("carry_over_count"), 0)
        rec_obj = {
            "rec_id": rid,
            "kind": kind,
            "action": action,
            "target": target,
            "target_sha": target_sha,
            "target_metric": target_metric,
            "summary": str(summary or "")[:320],
            "first_seen_at": prev_r.get("first_seen_at") or now_iso,
            "carry_over_count": carry_over,
        }
        if location:
            rec_obj["location"] = location
        if location_path:
            rec_obj["location_path"] = location_path
        recs.append(rec_obj)

    for item in agg.get("skill_recommendations") or []:
        tgt = item.get("target") or ""
        reason_s = str(item.get("reason") or "").strip()
        sug_s = str(item.get("suggestion") or "").strip()
        if str(tgt).lower().startswith("pre-push ") and reason_s and sug_s:
            summ = f"{reason_s} {sug_s}"
        else:
            summ = sug_s or reason_s
        add_rec(
            "skill_lifecycle",
            item.get("action") or "modify",
            tgt,
            summ,
            location=item.get("location"),
            location_path=item.get("location_path"),
        )
    for item in (syn or {}).get("agents_md_additions") or []:
        add_rec("agents_rule", "add_rule", item.get("target") or "AGENTS.md", item.get("why") or item.get("snippet") or "")

    fd_obj = agg.get("flow_determinism") if isinstance(agg.get("flow_determinism"), dict) else {}
    for frec in (fd_obj.get("recommendations") or []):
        if not isinstance(frec, dict):
            continue
        fact = str(frec.get("action") or "").strip().lower()
        ftgt = str(frec.get("target") or "").strip()
        if not fact or not ftgt:
            continue
        mkey = str(frec.get("metric_key") or "").strip()
        exp_m = None
        if mkey:
            exp_m = {
                "name": mkey,
                "baseline": frec.get("metric_baseline"),
                "direction": frec.get("metric_direction") or "min",
                "skill": frec.get("skill"),
                "repo": frec.get("repo") or None,
                "category": frec.get("review_category") or None,
                "threshold_bytes": frec.get("threshold_bytes"),
            }
        add_rec(
            "flow_determinism",
            fact,
            ftgt,
            frec.get("suggestion") or frec.get("reason") or "",
            location=frec.get("location"),
            location_path=frec.get("location_path"),
            explicit_metric=exp_m,
        )

    # Carry forward implemented_pending_data recommendations with their original baseline & pre-edit SHA
    # so they automatically verify once >=5 post-edit samples accumulate on a later run.
    for rid, prev_r in prev_acct.items():
        if prev_r.get("status") != "implemented_pending_data" or rid in seen:
            continue
        seen.add(rid)
        orig_tm = _carried_pending_metric(
            prev_r, prev_r.get("target") or "", prev_r.get("kind") or "skill_lifecycle"
        )
        pending_rec = {
            "rec_id": rid,
            "kind": prev_r.get("kind") or "skill_lifecycle",
            "action": prev_r.get("action") or "modify",
            "target": prev_r.get("target") or "",
            "target_sha": prev_r.get("prev_target_sha"),
            "target_metric": orig_tm,
            "summary": str(prev_r.get("summary") or "")[:320],
            "first_seen_at": prev_r.get("first_seen_at") or now_iso,
            "carry_over_count": 0,
        }
        if prev_r.get("location"):
            pending_rec["location"] = prev_r["location"]
        if prev_r.get("location_path"):
            pending_rec["location_path"] = prev_r["location_path"]
        recs.append(pending_rec)

    pareto = agg.get("pareto") or {}
    pareto_sum = pareto.get("summary") or {}
    pareto_hv = pareto_sum.get("mean_version_hv")
    pareto_portfolio_hv = pareto_sum.get("mean_portfolio_hv")

    serious_pr_bugs_by_repo = None
    review_summary = None
    if rev_obj and safe_int(rev_obj.get("prs_reviewed"), 0) > 0:
        by_repo_raw = rev_obj.get("by_repo") if isinstance(rev_obj.get("by_repo"), dict) else {}
        serious_by_repo = {}
        for rslug, entry in sorted(by_repo_raw.items()):
            if not isinstance(entry, dict):
                continue
            rk = entry.get("kpis") if isinstance(entry.get("kpis"), dict) else entry
            if safe_int(rk.get("prs_reviewed"), 0) > 0 or safe_int(rk.get("real_p0"), 0) + safe_int(rk.get("real_p1"), 0) > 0:
                serious_by_repo[str(rslug)] = max(
                    0, safe_int(rk.get("real_p0"), 0) + safe_int(rk.get("real_p1"), 0)
                )
        if not serious_by_repo:
            rev_repos = [str(r).strip() for r in (rev_obj.get("repos") or []) if str(r).strip()]
            tot_serious = max(0, safe_int(rev_obj.get("real_p0"), 0) + safe_int(rev_obj.get("real_p1"), 0))
            if len(rev_repos) == 1:
                serious_by_repo[rev_repos[0]] = tot_serious
            elif tot_serious > 0:
                serious_by_repo["workspace"] = tot_serious
        raw_weekly = rev_obj.get("weekly_serious_by_repo")
        weekly_serious_by_repo = None
        if isinstance(raw_weekly, dict):
            cleaned_weekly = {}
            for wk, rmap in sorted(raw_weekly.items()):
                wkey = str(wk or "").strip()
                if not wkey or not isinstance(rmap, dict):
                    continue
                clean_rmap = {
                    str(rk).strip(): max(0, safe_int(rv, 0))
                    for rk, rv in sorted(rmap.items())
                    if str(rk).strip()
                }
                if clean_rmap:
                    cleaned_weekly[wkey] = clean_rmap
            if cleaned_weekly:
                weekly_serious_by_repo = cleaned_weekly

        raw_weekly_noise = rev_obj.get("weekly_timing_noise_p1")
        weekly_timing_noise_p1 = None
        if isinstance(raw_weekly_noise, dict) and weekly_serious_by_repo:
            weekly_timing_noise_p1 = {
                str(wk).strip(): max(0, safe_int(cnt, 0))
                for wk, cnt in sorted(raw_weekly_noise.items())
                if str(wk).strip() in weekly_serious_by_repo
            }

        serious_pr_bugs_by_repo = serious_by_repo
        review_summary = {
            "prs_reviewed": safe_int(rev_obj.get("prs_reviewed"), 0),
            "prs_with_serious_escapes": kpis.get("review_prs_with_serious_escapes"),
            "clean_prs_pct": kpis.get("clean_prs_pct"),
            "real_p0": safe_int(rev_obj.get("real_p0"), 0),
            "real_p1": safe_int(rev_obj.get("real_p1"), 0),
            "timing_noise_p1": safe_int(rev_obj.get("timing_noise_p1"), 0),
            "serious_by_repo": serious_by_repo,
        }
        if weekly_serious_by_repo is not None:
            review_summary["weekly_serious_by_repo"] = weekly_serious_by_repo
        if weekly_timing_noise_p1 is not None:
            review_summary["weekly_timing_noise_p1"] = weekly_timing_noise_p1

    acct_summary = []
    for row in ((agg.get("diff_from_prev") or {}).get("accountability") or []):
        if not isinstance(row, dict):
            continue
        st = str(row.get("status") or "")
        if st in ("implemented_verified", "implemented_ineffective", "implemented_pending_data", "resolved_externally"):
            acct_summary.append({
                "rec_id": row.get("rec_id"),
                "target": row.get("target") or "",
                "action": row.get("action") or "modify",
                "summary": str(row.get("summary") or "")[:240],
                "status": st,
                "metric": dict(row.get("metric") or {}),
                "recorded_at": now_iso,
            })

    cp_summary = []
    cp_obj = agg.get("changepoints") if isinstance(agg.get("changepoints"), dict) else {}
    for sk, entry in sorted((cp_obj.get("skills") or {}).items()):
        if not isinstance(entry, dict) or not (entry.get("edited_at") or entry.get("edited_sha")):
            continue
        cp_summary.append({
            "kind": "skill",
            "target": str(sk),
            "edited_at": entry.get("edited_at"),
            "edited_sha": entry.get("edited_sha"),
            "verdict": entry.get("verdict"),
            "pre": dict(entry.get("pre") or {}),
            "post": dict(entry.get("post") or {}),
        })
    hooks_cp = cp_obj.get("hooks") if isinstance(cp_obj.get("hooks"), dict) else None
    if hooks_cp and (hooks_cp.get("edited_at") or hooks_cp.get("edited_sha")):
        cp_summary.append({
            "kind": "hooks",
            "target": "hooks/",
            "edited_at": hooks_cp.get("edited_at"),
            "edited_sha": hooks_cp.get("edited_sha"),
            "verdict": hooks_cp.get("verdict"),
            "pre": dict(hooks_cp.get("pre") or {}),
            "post": dict(hooks_cp.get("post") or {}),
        })

    determinism_metrics = None
    if fd_obj:
        fd_ver = fd_obj.get("verification") if isinstance(fd_obj.get("verification"), dict) else {}
        fd_fg = fd_obj.get("false_green") if isinstance(fd_obj.get("false_green"), dict) else {}
        by_repo_ver = {
            str(r.get("repo")): {
                "editing_sessions": safe_int(r.get("observable"), 0),
                "verification_rate_pct": r.get("verified_rate_pct"),
                "unverified": safe_int(r.get("unverified"), 0),
            }
            for r in (fd_ver.get("by_repo") or [])
            if isinstance(r, dict) and r.get("repo")
        }
        rep_chains_map = {
            f"{c.get('repo')}|{c.get('chain')}": {
                "sessions": safe_int(c.get("sessions"), 0),
                "occurrences": safe_int(c.get("occurrences"), 0),
            }
            for c in (fd_obj.get("repeated_chains") or [])
            if isinstance(c, dict) and c.get("repo") and c.get("chain")
        }
        hook_loops_map = {
            str(h.get("hook") or h.get("name")): safe_int(h.get("retry_loops"), 0)
            for h in ((agg.get("hook_health") or {}).get("hooks") or [])
            if isinstance(h, dict) and (h.get("hook") or h.get("name"))
        }
        determinism_metrics = {
            "by_repo_verification": by_repo_ver,
            "repeated_chains": rep_chains_map,
            "hook_retry_loops": hook_loops_map,
            "false_green": {
                "joined_green": safe_int(fd_fg.get("joined_green_sessions"), 0),
                "false_green": safe_int(fd_fg.get("false_green_sessions"), 0),
                "rate_pct": fd_fg.get("false_green_rate_pct"),
            },
        }

    snap_payload = {
        "schema_version": SNAPSHOT_SCHEMA_VERSION,
        "snapshot_id": sid,
        "recorded_at": now_iso,
        "run_fingerprint": (agg.get("meta") or {}).get("run_fingerprint") or None,
        "scope": (agg.get("meta") or {}).get("scope") or {},
        "repo_heads": resolved_heads,
        "resolved_repo_ids": resolved_repo_ids,
        "kpis": kpis,
        "review_cat_counts": review_cat_counts,
        "serious_pr_bugs_by_repo": serious_pr_bugs_by_repo,
        "review_summary": review_summary,
        "determinism_metrics": determinism_metrics,
        "radar": radar,
        "pareto_hv": pareto_hv,
        "pareto_portfolio_hv": pareto_portfolio_hv,
        "skill_metrics": sm_map,
        "recommendations": recs,
    }
    if acct_summary:
        snap_payload["accountability_summary"] = acct_summary
    if cp_summary:
        snap_payload["changepoints_summary"] = cp_summary
    return snap_payload


def save_snapshot(snapshot, reports_dir=None, explicit_out=""):
    """Persist snapshot to local snapshots dir (updating latest + scope pointer) and optional --snapshot-out."""
    sdir = default_snapshots_dir(reports_dir)
    os.makedirs(sdir, exist_ok=True)
    snap_obj = snapshot
    snap_path = os.path.join(sdir, f"{snap_obj['snapshot_id']}.json")
    if os.path.exists(snap_path):
        base_id = snap_obj["snapshot_id"]
        suffix = 1
        while os.path.exists(os.path.join(sdir, f"{base_id}-{suffix}.json")):
            suffix += 1
        snap_obj = dict(snap_obj)
        snap_obj["snapshot_id"] = f"{base_id}-{suffix}"
        snap_path = os.path.join(sdir, f"{snap_obj['snapshot_id']}.json")
    atomic_write_json(snap_path, snap_obj)
    atomic_write_json(os.path.join(sdir, "latest-snapshot.json"), snap_obj)
    skey = (snap_obj.get("scope") or {}).get("scope_key")
    if skey:
        atomic_write_json(os.path.join(sdir, f"latest-{skey}.json"), snap_obj)
    if explicit_out:
        atomic_write_json(explicit_out, snap_obj)
    return snap_path


def find_scope_matched_snapshot(reports_dir=None, scope_key=None):
    """Locate most recent snapshot strictly matching scope_key; returns (path, obj) or (None, None)."""
    sdir = default_snapshots_dir(reports_dir)
    if scope_key:
        p = os.path.join(sdir, f"latest-{scope_key}.json")
        if os.path.isfile(p):
            obj = read_json(p)
            if isinstance(obj, dict) and obj.get("kpis"):
                return p, obj
    p_lat = os.path.join(sdir, "latest-snapshot.json")
    if os.path.isfile(p_lat):
        obj = read_json(p_lat)
        if isinstance(obj, dict) and obj.get("kpis"):
            snap_skey = (obj.get("scope") or {}).get("scope_key")
            if not scope_key or snap_skey == scope_key:
                return p_lat, obj
    return None, None


def resolve_snapshot_file_path(snap_path, snap_obj, reports_dir=None):
    """Prefer the timestamped <snapshots>/<snapshot_id>.json path when reusing a snapshot."""
    sid = str((snap_obj or {}).get("snapshot_id") or "").strip()
    if sid:
        cand = os.path.join(default_snapshots_dir(reports_dir), f"{sid}.json")
        if os.path.isfile(cand):
            return cand
    return snap_path


def _rec_signature(rec):
    if not isinstance(rec, dict):
        return ()
    return (
        str(rec.get("rec_id") or ""),
        str(rec.get("kind") or ""),
        str(rec.get("action") or ""),
        str(rec.get("target") or ""),
        str(rec.get("target_sha") or ""),
        str(rec.get("location") or ""),
        str(rec.get("location_path") or ""),
        str(rec.get("summary") or ""),
    )


def snapshot_recommendations_match(existing_snap, candidate_snap):
    """Return True iff both snapshots have identical recommendation identities, target metadata, and summaries."""
    if not isinstance(existing_snap, dict) or not isinstance(candidate_snap, dict):
        return False
    prev_sigs = [_rec_signature(r) for r in (existing_snap.get("recommendations") or [])]
    curr_sigs = [_rec_signature(r) for r in (candidate_snap.get("recommendations") or [])]
    return prev_sigs == curr_sigs


def find_previous_snapshot(reports_dir=None, scope_key=None):
    """Locate most recent snapshot matching scope_key, falling back to latest-snapshot.json."""
    sdir = default_snapshots_dir(reports_dir)
    cands = []
    if scope_key:
        cands.append(os.path.join(sdir, f"latest-{scope_key}.json"))
    cands.append(os.path.join(sdir, "latest-snapshot.json"))
    for p in cands:
        if os.path.isfile(p):
            obj = read_json(p)
            if isinstance(obj, dict) and obj.get("kpis"):
                return p, obj
    return None, None


def _kpi_delta(prev_v, curr_v, direction):
    if prev_v is None or curr_v is None:
        return {"prev": prev_v, "curr": curr_v, "delta": None, "pct_change": None, "improved": None}
    pv, cv = float(prev_v), float(curr_v)
    delta = round(cv - pv, 4)
    pct = round(((cv - pv) / abs(pv)) * 100.0, 1) if pv != 0 else None
    improved = (delta > 0) if direction == "max" else (delta < 0) if delta != 0 else None
    return {"prev": prev_v, "curr": curr_v, "delta": delta, "pct_change": pct, "improved": improved}


def _verify_recommendation(
    rec, prev_snap, curr_snap, repo_paths=None, skills_dirs=None, short_interval=False, curr_rec_ids=None
):
    target = rec.get("target") or ""
    action = rec.get("action") or "modify"
    prev_sha = rec.get("target_sha")
    curr_sm = (curr_snap.get("skill_metrics") or {}).get(target)
    prev_sm = (prev_snap.get("skill_metrics") or {}).get(target)

    # 1. Check implementation evidence
    evidence = []
    changed = False
    fp, rel = _resolve_target_path(target, repo_paths=repo_paths, skills_dirs=skills_dirs)
    curr_sha = _file_sha256(fp) or (curr_sm or {}).get("skill_sha")
    if prev_sha and curr_sha and curr_sha != prev_sha:
        changed = True
        evidence.append(f"target SHA changed ({prev_sha[:7]} -> {curr_sha[:7]})")
    elif action == "remove" and prev_sha and not fp and (not curr_sm or (rec.get("target_metric") or {}).get("baseline") is not None):
        changed = True
        evidence.append("target skill removed")
    elif action == "create" and not prev_sha and fp:
        changed = True
        evidence.append("target skill/file created")

    if curr_sm and prev_sm:
        if safe_int(curr_sm.get("papercut_fixed"), 0) > safe_int(prev_sm.get("papercut_fixed"), 0):
            changed = True
            evidence.append("tied papercut closed")
        if curr_sm.get("skill_sha") and prev_sm.get("skill_sha") and curr_sm["skill_sha"] != prev_sm["skill_sha"]:
            if not any("SHA changed" in e for e in evidence):
                changed = True
                evidence.append(f"skill version updated ({prev_sm['skill_sha'][:7]} -> {curr_sm['skill_sha'][:7]})")

    prev_heads = prev_snap.get("repo_heads") or {}
    for rp in repo_paths or []:
        cid = canonical_repo_id(rp)
        rname = os.path.basename(os.path.abspath(rp))
        short_cid = cid.split("/")[-1] if cid else ""
        prev_head = prev_heads.get(cid) or prev_heads.get(rname) or (prev_heads.get(short_cid) if short_cid else None)
        check_rel = rel or target
        commits = _git_touched_since(rp, prev_head, check_rel)
        if commits:
            changed = True
            evidence.append(f"git commits touching {check_rel}: {', '.join(commits[:3])}")

    # 2. Check target metric movement (rates + practical minimum margins + sample floor)
    tm = rec.get("target_metric") or {}
    mname = tm.get("name")
    base_v = tm.get("baseline")
    direction = tm.get("direction") or "min"
    sk = tm.get("skill")
    is_review_cat_rate = bool(isinstance(mname, str) and mname.startswith("review_cat_rate:"))
    is_review_cat_legacy = bool(isinstance(mname, str) and mname.startswith("review_cat:"))
    is_review_cat = is_review_cat_rate or is_review_cat_legacy
    if mname == "skill_on_disk_bytes":
        if fp and os.path.isfile(fp):
            curr_v = os.path.getsize(fp)
        else:
            curr_v = 0 if base_v is not None else None
        sample_n = 1
        noise = 0.0
    elif mname == "post_edit_verified_pct":
        det_m = curr_snap.get("determinism_metrics") if isinstance(curr_snap.get("determinism_metrics"), dict) else {}
        tm_repo = str(tm.get("repo") or "").strip()
        if tm_repo and isinstance(det_m.get("by_repo_verification"), dict) and tm_repo in det_m["by_repo_verification"]:
            rv = det_m["by_repo_verification"][tm_repo]
            curr_v = rv.get("verification_rate_pct")
            sample_n = safe_int(rv.get("editing_sessions"), 0)
        else:
            curr_v = (curr_snap.get("kpis") or {}).get("post_edit_verified_pct")
            sample_n = safe_int((curr_snap.get("kpis") or {}).get("code_editing_sessions"), 0)
        noise = 0.0
    elif isinstance(mname, str) and mname.startswith("chain_sessions:"):
        ckey = mname.split(":", 1)[1]
        det_m = curr_snap.get("determinism_metrics") if isinstance(curr_snap.get("determinism_metrics"), dict) else {}
        rc_map = det_m.get("repeated_chains") if isinstance(det_m.get("repeated_chains"), dict) else {}
        if ckey in rc_map:
            curr_v = safe_int((rc_map[ckey] or {}).get("sessions"), 0)
        elif det_m:
            curr_v = 0
        else:
            curr_v = None
        kpis_curr = curr_snap.get("kpis") or {}
        sample_n = safe_int(kpis_curr.get("top_level_sessions"), safe_int(kpis_curr.get("total_sessions"), 0))
        noise = 0.0
    elif isinstance(mname, str) and mname.startswith("hook_retry_loops:"):
        hkey = mname.split(":", 1)[1]
        det_m = curr_snap.get("determinism_metrics") if isinstance(curr_snap.get("determinism_metrics"), dict) else {}
        hl_map = det_m.get("hook_retry_loops") if isinstance(det_m.get("hook_retry_loops"), dict) else {}
        curr_v = safe_int(hl_map.get(hkey), 0) if det_m else None
        kpis_curr = curr_snap.get("kpis") or {}
        sample_n = safe_int(kpis_curr.get("top_level_sessions"), safe_int(kpis_curr.get("total_sessions"), 0))
        noise = 0.0
    elif mname == "false_green_rate_pct":
        det_m = curr_snap.get("determinism_metrics") if isinstance(curr_snap.get("determinism_metrics"), dict) else {}
        fg_m = det_m.get("false_green") if isinstance(det_m.get("false_green"), dict) else {}
        curr_v = fg_m.get("rate_pct") if fg_m else (curr_snap.get("kpis") or {}).get("false_green_rate_pct")
        sample_n = safe_int(fg_m.get("joined_green"), 0) if fg_m else 0
        noise = 0.0
    elif is_review_cat:
        cat_k = tm.get("category") or mname.split(":", 1)[1]
        curr_cats = curr_snap.get("review_cat_counts")
        curr_prs = safe_int((curr_snap.get("kpis") or {}).get("review_prs_reviewed"), 0)
        prev_prs = safe_int((prev_snap.get("kpis") or {}).get("review_prs_reviewed"), 0)
        if is_review_cat_legacy and base_v is not None and prev_prs > 0 and curr_prs > 0:
            mname = f"review_cat_rate:{cat_k}"
            is_review_cat_rate = True
            base_v = round(safe_float(base_v, 0.0) / float(prev_prs), 4)
        if is_review_cat_rate:
            curr_v = (
                round(float(curr_cats.get(cat_k, 0)) / float(curr_prs), 4)
                if (isinstance(curr_cats, dict) and curr_prs > 0)
                else None
            )
            sample_n = curr_prs
        else:
            curr_v = curr_cats.get(cat_k, 0) if isinstance(curr_cats, dict) else None
            sample_n = curr_prs
        noise = 0.0
    elif mname == "review_timing_noise_rate":
        curr_v = (curr_snap.get("kpis") or {}).get("review_timing_noise_rate")
        sample_n = safe_int((curr_snap.get("kpis") or {}).get("review_prs_reviewed"), 0)
        noise = 0.0
    elif sk:
        if mname == "redirect_interjections":
            # Upgrade legacy raw-count snapshots to per-session redirect rate so fewer sessions never falsely verify.
            p_loads = safe_int((prev_sm or {}).get("mined_loads"), 0)
            c_loads = safe_int((curr_sm or {}).get("mined_loads"), 0)
            if base_v is not None and p_loads > 0 and c_loads > 0:
                mname = "redirect_rate_per_session"
                base_v = round(safe_float(base_v, 0.0) / float(p_loads), 4)
                curr_v = (curr_sm or {}).get("redirect_rate_per_session")
                if curr_v is None:
                    curr_v = round(safe_float((curr_sm or {}).get("redirect_interjections"), 0.0) / float(c_loads), 4)
            else:
                curr_v = None
        elif mname == "redirect_rate_per_session":
            curr_v = (curr_sm or {}).get("redirect_rate_per_session")
            if curr_v is None and curr_sm and safe_int(curr_sm.get("mined_loads"), 0) > 0:
                curr_v = round(safe_float(curr_sm.get("redirect_interjections"), 0.0) / float(curr_sm["mined_loads"]), 4)
        else:
            curr_v = (curr_sm or {}).get(mname)
        sample_n = safe_int((curr_sm or {}).get("hook_loads" if mname == "forced_pct" else "mined_loads"), 0)
        noise = safe_float((curr_sm or {}).get("eval_noise_band"), 0.0) if mname == "eval_win_rate" else 0.0
    else:
        curr_v = (curr_snap.get("kpis") or {}).get(mname)
        kpis_curr = curr_snap.get("kpis") or {}
        sample_n = safe_int(kpis_curr.get("top_level_sessions"), safe_int(kpis_curr.get("total_sessions"), 0))
        noise = 0.0

    needs_sample_floor = mname not in _EVAL_METRICS
    # When a skill was edited, prefer post-edit changepoint sessions over the diluted 30d window
    # so recent post-fix sessions show the difference immediately without waiting for old runs to age out.
    if changed and sk and isinstance(curr_sm, dict) and curr_sm.get("cp_post_loads") is not None:
        cp_map = {
            "errors_per_session": ("cp_pre_errors", "cp_post_errors"),
            "redirect_rate_per_session": ("cp_pre_redirects", "cp_post_redirects"),
            "overhead_per_load": ("cp_pre_overhead", "cp_post_overhead"),
            "forced_pct": ("cp_pre_forced_pct", "cp_post_forced_pct"),
        }
        cp_pair = cp_map.get(mname)
        post_n = safe_int(curr_sm.get("cp_post_loads"), 0)
        if cp_pair:
            cp_pre_v, cp_post_v = curr_sm.get(cp_pair[0]), curr_sm.get(cp_pair[1])
            if post_n == 0:
                sample_n = 0
                evidence.append("0 post-edit sessions yet")
            elif cp_pre_v is not None and cp_post_v is not None:
                base_v, curr_v, sample_n = cp_pre_v, cp_post_v, post_n
                evidence.append(f"post-edit ({post_n} recent session(s)): {cp_pre_v} -> {cp_post_v}")

    improved = None
    metric_delta = None
    if base_v is not None and curr_v is not None:
        metric_delta = round(float(curr_v) - float(base_v), 4)
        if mname == "overhead_per_load":
            base_margin = max(1000.0, abs(float(base_v)) * 0.05)
        elif mname == "skill_on_disk_bytes" and tm.get("threshold_bytes") is not None:
            thresh_b = safe_float(tm.get("threshold_bytes"), 15000.0)
            improved = (float(curr_v) <= thresh_b) and (float(base_v) - float(curr_v) >= 1.0)
            base_margin = None
        elif isinstance(mname, str) and mname.startswith("chain_sessions:"):
            improved = (float(curr_v) == 0.0 and float(base_v) > 0.0) or ((float(base_v) - float(curr_v)) >= 2.0)
            base_margin = None
        elif isinstance(mname, str) and mname.startswith("hook_retry_loops:"):
            improved = (float(curr_v) == 0.0 and float(base_v) > 0.0) or ((float(base_v) - float(curr_v)) >= 2.0)
            base_margin = None
        elif mname == "false_green_rate_pct":
            improved = (float(curr_v) == 0.0 and float(base_v) > 0.0) or ((float(base_v) - float(curr_v)) >= 5.0)
            base_margin = None
        elif is_review_cat_rate:
            base_margin = 0.05
        elif is_review_cat:
            base_margin = 1.0
        else:
            base_margin = _METRIC_MIN_MARGINS.get(mname, 0.05)
        if base_margin is not None:
            margin = max(noise, base_margin)
            diff_val = (float(curr_v) - float(base_v)) if direction == "max" else (float(base_v) - float(curr_v))
            if noise > 0 and margin == noise:
                improved = diff_val > margin
            else:
                improved = round(diff_val, 6) >= margin

    prev_carry = safe_int(rec.get("carry_over_count"), 0)
    if changed:
        if needs_sample_floor and sample_n < _MIN_VERIFY_SAMPLES:
            status = "implemented_pending_data"
        elif improved is True:
            status = "implemented_verified"
        else:
            status = "implemented_ineffective"
        carry = 0
    else:
        if improved is True and (not needs_sample_floor or sample_n >= _MIN_VERIFY_SAMPLES):
            status = "resolved_externally"
            carry = 0
        elif curr_rec_ids is not None and rec.get("rec_id") and rec.get("rec_id") not in curr_rec_ids:
            status = "no_longer_flagged"
            carry = 0
            evidence.append("not recommended in current report")
        elif short_interval:
            status = "too_recent"
            carry = prev_carry
        else:
            status = "not_done"
            carry = prev_carry + 1

    if not changed and not evidence:
        if is_review_cat or mname in ("review_timing_noise_p1", "review_timing_noise_rate"):
            evidence.append("tracked via PR review catches")
        elif mname == "review_unanswered_pct":
            evidence.append("tracked via PR review threads")

    loc_lbl = rec.get("location")
    loc_path = rec.get("location_path")
    if fp and not loc_lbl:
        loc_info = classify_skill_path(fp, repo_paths=repo_paths)
        loc_lbl = loc_info.get("label")
        loc_path = loc_info.get("path")

    out_row = {
        "rec_id": rec.get("rec_id"),
        "kind": rec.get("kind"),
        "action": action,
        "target": target,
        "summary": rec.get("summary") or "",
        "status": status,
        "changed": changed,
        "evidence": evidence,
        "metric": {"name": mname, "prev": base_v, "curr": curr_v, "delta": metric_delta, "direction": direction, "improved": improved},
        "first_seen_at": rec.get("first_seen_at"),
        "carry_over_count": carry,
    }
    if status == "implemented_pending_data":
        out_row["prev_target_sha"] = prev_sha
        out_row["target_metric"] = dict(tm)
    if loc_lbl:
        out_row["location"] = loc_lbl
    if loc_path:
        out_row["location_path"] = loc_path
    return out_row


def diff_snapshots(prev_snap, curr_snap, repo_paths=None, skills_dirs=None):
    """Compare two report snapshots: KPI deltas, skill deltas, radar diff, HV delta, and recommendation accountability."""
    p_sc = prev_snap.get("scope") or {}
    c_sc = curr_snap.get("scope") or {}
    warnings = []
    if p_sc.get("mode") != c_sc.get("mode"):
        warnings.append(f"Scope mode differs: prev={p_sc.get('mode')} vs curr={c_sc.get('mode')}")
    if sorted(p_sc.get("harnesses") or []) != sorted(c_sc.get("harnesses") or []):
        warnings.append(f"Harnesses differ: prev={p_sc.get('harnesses')} vs curr={c_sc.get('harnesses')}")
    if p_sc.get("project") != c_sc.get("project"):
        warnings.append(f"Project filter differs: prev={p_sc.get('project')} vs curr={c_sc.get('project')}")
    prev_rids = prev_snap.get("resolved_repo_ids")
    curr_rids = curr_snap.get("resolved_repo_ids")
    if isinstance(prev_rids, list) and isinstance(curr_rids, list):
        p_set, c_set = set(prev_rids), set(curr_rids)
        if p_set != c_set:
            added = sorted(c_set - p_set)
            removed = sorted(p_set - c_set)
            parts = []
            if added:
                parts.append(f"added={added}")
            if removed:
                parts.append(f"removed={removed}")
            warnings.append(f"Resolved repos shifted: {', '.join(parts)}")
    elif (prev_snap.get("repo_heads") or {}) and (curr_snap.get("repo_heads") or {}):
        p_keys = {k.split("/")[-1] for k in (prev_snap.get("repo_heads") or {})}
        c_keys = {k.split("/")[-1] for k in (curr_snap.get("repo_heads") or {})}
        if p_keys != c_keys:
            warnings.append(f"Resolved repos shifted: prev={sorted(p_keys)} vs curr={sorted(c_keys)}")

    pk, ck = prev_snap.get("kpis") or {}, curr_snap.get("kpis") or {}

    def _epc(kdict):
        if kdict.get("errors_per_chat") is not None:
            return kdict.get("errors_per_chat")
        top_s = safe_int(kdict.get("top_level_sessions"), 0)
        if top_s > 0 and kdict.get("total_errors") is not None:
            return round(safe_float(kdict.get("total_errors"), 0.0) / float(top_s), 4)
        return kdict.get("errors_per_session")

    kpi_specs = (
        ("errors_per_session", "min"),
        ("hook_failed", "min"),
        ("hook_timed_out", "min"),
        ("hook_retry_loops", "min"),
        ("redirect_per_session", "min"),
        ("cache_hit_pct", "max"),
        ("eval_mean_win_rate", "max"),
        ("trigger_mean_f1", "max"),
        ("total_tokens", "min"),
        ("routing_escalation_rate_pct", "min"),
        ("routing_overrouted_frontier_pct", "min"),
        ("routing_unchecked_side_effects", "min"),
        ("top_level_sessions", "max"),
        ("review_prs_reviewed", "max"),
        ("serious_pr_bugs", "min"),
        ("clean_prs_pct", "max"),
        ("post_edit_verified_pct", "max"),
        ("repeated_chains_count", "min"),
        ("oversized_skills_count", "min"),
        ("false_green_rate_pct", "min"),
    )
    kpi_deltas = {name: _kpi_delta(pk.get(name), ck.get(name), d) for name, d in kpi_specs}
    kpi_deltas["errors_per_chat"] = _kpi_delta(_epc(pk), _epc(ck), "min")

    radar_diff = compare_radar_profiles(prev_snap.get("radar"), curr_snap.get("radar"))
    hv_prev, hv_curr = prev_snap.get("pareto_hv"), curr_snap.get("pareto_hv")
    hv_delta = round(float(hv_curr) - float(hv_prev), 4) if (hv_prev is not None and hv_curr is not None) else None
    phv_prev, phv_curr = prev_snap.get("pareto_portfolio_hv"), curr_snap.get("pareto_portfolio_hv")
    phv_delta = round(float(phv_curr) - float(phv_prev), 4) if (phv_prev is not None and phv_curr is not None) else None

    prev_ep = ts_to_epoch(prev_snap.get("recorded_at"))
    curr_ep = ts_to_epoch(curr_snap.get("recorded_at"))
    raw_elapsed = (curr_ep - prev_ep) / 3600.0 if (prev_ep is not None and curr_ep is not None) else None
    if raw_elapsed is not None and -1.0 / 3600.0 < raw_elapsed < 0.0:
        raw_elapsed = 0.0
    elapsed_hours = (round(raw_elapsed, 1) + 0.0) if raw_elapsed is not None else None
    short_interval = bool(raw_elapsed is not None and 0.0 <= raw_elapsed < _MIN_CARRYOVER_HOURS)
    disp_elapsed = min(elapsed_hours, _MIN_CARRYOVER_HOURS - 0.1) if short_interval else elapsed_hours
    freshness_note = (
        f"Previous snapshot was recorded {disp_elapsed:.1f}h ago (<24h); implemented fixes verify "
        "immediately on recent sessions, while unchanged recommendations show No change yet instead of carrying over as not done."
        if short_interval
        else ""
    )

    curr_rec_ids = (
        {r.get("rec_id") for r in curr_snap["recommendations"] if isinstance(r, dict) and r.get("rec_id")}
        if isinstance(curr_snap.get("recommendations"), list)
        else None
    )
    acct = [
        _verify_recommendation(
            r,
            prev_snap,
            curr_snap,
            repo_paths=repo_paths,
            skills_dirs=skills_dirs,
            short_interval=short_interval,
            curr_rec_ids=curr_rec_ids,
        )
        for r in (prev_snap.get("recommendations") or [])
    ]
    counts = {}
    for row in acct:
        counts[row["status"]] = counts.get(row["status"], 0) + 1

    prev_fp = str(prev_snap.get("run_fingerprint") or "").strip()
    curr_fp = str(curr_snap.get("run_fingerprint") or "").strip()
    unchanged_since_prev = bool(prev_fp and curr_fp and prev_fp == curr_fp and not warnings)

    return {
        "prev_snapshot_id": prev_snap.get("snapshot_id"),
        "prev_recorded_at": prev_snap.get("recorded_at"),
        "curr_snapshot_id": curr_snap.get("snapshot_id"),
        "unchanged_since_prev": unchanged_since_prev,
        "elapsed_hours": elapsed_hours,
        "short_interval": short_interval,
        "freshness_note": freshness_note,
        "scope_warnings": warnings,
        "kpi_deltas": kpi_deltas,
        "radar_diff": radar_diff,
        "pareto_hv": {"prev": hv_prev, "curr": hv_curr, "delta": hv_delta},
        "pareto_portfolio_hv": {"prev": phv_prev, "curr": phv_curr, "delta": phv_delta},
        "accountability": acct,
        "accountability_counts": counts,
    }
