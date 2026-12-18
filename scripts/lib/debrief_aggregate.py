#!/usr/bin/env python3
"""Debrief v2 aggregation: Stage 1 meta + Stage 2 facets + hook logs + git stats."""
import datetime
import json
import os
import statistics
import sys
from collections import Counter, defaultdict

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from debrief_common import (  # noqa: E402
    VALID_HARNESSES,
    atomic_write_json,
    default_cache_dir,
    default_usage_log,
    read_json,
    resolve_since,
    safe_float,
    safe_int,
    safe_key,
)
from debrief_evals import (  # noqa: E402,F401
    _opt_float, _opt_int, _should_replace_eval, eval_stats, eval_trends, load_eval_history,
)
from debrief_hooks import (  # noqa: E402
    _aggregate_hooks,
    _iter_hook_log_paths,
    agy_hook_caveats,
    collect_git_stats_batch,
    harness_hook_caveats,
    _collect_git_stats,
    _compute_overlap,
    _read_hook_events,
    papercut_stats,
)
from debrief_changepoints import compute_changepoint_impact, discover_changepoints, latest_changepoint_epoch  # noqa: E402
from debrief_evidence import load_skill_inventory, rollup_failure_evidence  # noqa: E402
from debrief_flow import compute_flow_determinism  # noqa: E402
from debrief_hook_health import aggregate_hook_health, tool_error_chart  # noqa: E402
from debrief_coaching import build_coaching_playbook, session_health_stats  # noqa: E402
from debrief_insights import (  # noqa: E402
    build_skill_recommendations,
    interjection_reason_stats,
    repo_stats,
)
from debrief_skill_costs import (  # noqa: E402
    attribute_skill_costs,
    gap_stats,
    load_skill_sizes,
    summarize_skill_collisions,
)
from debrief_diff import (  # noqa: E402
    build_snapshot,
    compute_run_fingerprint,
    diff_snapshots,
    find_previous_snapshot,
    find_scope_matched_snapshot,
)
from debrief_pareto import compute_pareto_analysis  # noqa: E402
from debrief_radar import compute_radar_profile  # noqa: E402
from debrief_scope import (  # noqa: E402
    build_scope_meta,
    filter_hook_events_by_sessions,
    filter_metas_by_sessions,
    parse_harnesses_strict,
    parse_session_specs,
    resolve_current_session,
    resolve_window,
    session_detail_rows,
)
from debrief_github import discover_cached_github_files_for_resolved  # noqa: E402
from debrief_meta_index import (  # noqa: E402
    load_metas_for_window,
    open_meta_index,
    resolve_git_identity,
)
from debrief_repos import (  # noqa: E402
    DEFAULT_MAX_REPOS,
    DEFAULT_MIN_REPO_SESSIONS,
    canonical_repo_id,
    resolve_repos,
)
from debrief_reviews import review_escape_stats  # noqa: E402
from debrief_routing import compute_routing_scorecard  # noqa: E402
from debrief_routing_audit import load_routing_evals  # noqa: E402
from debrief_topology import build_session_tree, skill_load_split  # noqa: E402
from debrief_triggers import join_trigger_rows, trigger_stats  # noqa: E402


def parse_harnesses(raw):
    return parse_harnesses_strict(raw)


def inherit_parent_projects(metas_by_key):
    """Propagate parent project/workspaces to linked children missing their own."""
    parent_of = build_session_tree(metas_by_key)["parent_of"]
    for k, m in metas_by_key.items():
        if m.get("project") or m.get("workspaces"):
            continue
        cur_k = k
        seen = set()
        while cur_k in parent_of and cur_k not in seen:
            seen.add(cur_k)
            cur_k = parent_of[cur_k]
            cur = metas_by_key.get(cur_k)
            if cur and (cur.get("project") or cur.get("workspaces")):
                if cur.get("project"):
                    m["project"] = cur["project"]
                if cur.get("workspaces"):
                    m["workspaces"] = list(cur["workspaces"])
                break


def project_match(meta, want):
    if not want:
        return True
    w = want.lower()
    proj = str(meta.get("project") or "").lower()
    if proj and w in proj:
        return True
    for ws in meta.get("workspaces") or []:
        if w in str(ws).lower():
            return True
    return False


def _prompt_bucket(n):
    return "1" if n <= 1 else "2-3" if n <= 3 else "4-9" if n <= 9 else "10+"


def interjection_stats(top_metas):
    """Prompts-per-session distribution and follow-up rates (issue #77).

    Per-session ``prompts`` (accepted user turns) on top-level sessions.
    Ids only, never message text. Zero-prompt sessions are reported, not
    hidden: prompt mining is lossy, so every rate is a lower bound.
    """
    dist = {"1": 0, "2-3": 0, "4-9": 0, "10+": 0}
    per_harness = defaultdict(list)
    zero = 0
    steered = []
    for m in top_metas:
        p = safe_int(m.get("prompts"), 0)
        if p < 1:
            zero += 1
            continue
        dist[_prompt_bucket(p)] += 1
        per_harness[str(m.get("harness") or "unknown")].append(p)
        steered.append(m)

    def rate(ps):
        return round(100.0 * sum(1 for p in ps if p > 1) / len(ps), 1) if ps else None

    def med(ps):
        return round(float(statistics.median(ps)), 1) if ps else None

    by_harness = {
        h: {
            "sessions_with_prompts": len(per_harness[h]),
            "median_prompts": med(per_harness[h]),
            "follow_up_rate_pct": rate(per_harness[h]),
        }
        for h in sorted({str(m.get("harness") or "unknown") for m in top_metas})
    }
    steered = [m for m in steered if safe_int(m.get("prompts"), 0) > 1]
    top = sorted(steered, key=lambda m: (-safe_int(m.get("prompts"), 0), str(m.get("id") or "")))[:5]
    return dist, {
        "prompt_bearing_sessions": sum(dist.values()),
        "zero_prompt_sessions": zero,
        "follow_up_rate_pct": rate([p for ps in per_harness.values() for p in ps]),
        "by_harness": by_harness,
        "top_steered": [
            {
                "session_id": str(m.get("id") or ""),
                "harness": str(m.get("harness") or "unknown"),
                "prompts": safe_int(m.get("prompts"), 0),
                "tool_calls": safe_int(m.get("tool_calls"), 0),
            }
            for m in top
        ],
    }


def cmd_aggregate(args):
    harnesses = parse_harnesses_strict(args.harness)
    raw_harness = str(getattr(args, "harness", "") or "").strip()
    harness_filter = (
        raw_harness
        if raw_harness and raw_harness.lower() != "all" and set(harnesses) != set(VALID_HARNESSES)
        else None
    )
    specs = parse_session_specs(getattr(args, "session", None), getattr(args, "sessions_file", "") or "")
    is_current = bool(getattr(args, "current", False))
    all_time = bool(getattr(args, "all_time", False))
    explicit_sessions = bool(is_current or specs)
    days_explicit = getattr(args, "days", None) is not None
    since_str, since_ep = resolve_window(
        getattr(args, "since", "") or "",
        getattr(args, "days", None),
        all_time=all_time,
        explicit_sessions=explicit_sessions,
        days_explicit=days_explicit,
    )
    cache_dir = args.cache_dir or default_cache_dir()
    facets_dir = os.path.join(cache_dir, "facets")

    metas = load_metas_for_window(cache_dir, harnesses, since_ep=since_ep)

    inherit_parent_projects(metas)
    if args.project:
        metas = {k: m for k, m in metas.items() if project_match(m, args.project)}

    matched_sids = []
    missing_specs = []
    if is_current:
        specs = resolve_current_session(
            metas, harnesses, cwd=getattr(args, "current_cwd", "") or None
        ) + specs
    if specs:
        metas, matched_keys, missing_specs = filter_metas_by_sessions(
            metas, specs, include_children=not bool(getattr(args, "no_children", False))
        )
        matched_sids = [metas[k]["id"] for k in matched_keys]

    explicit_repos = [r.strip() for r in (args.repo or []) if r and r.strip()]
    no_auto_repos = bool(getattr(args, "no_auto_repos", False))
    min_repo_sessions = getattr(args, "min_repo_sessions", DEFAULT_MIN_REPO_SESSIONS)
    max_repos = getattr(args, "max_repos", DEFAULT_MAX_REPOS)
    has_narrowing_scope = bool(explicit_sessions or len(harnesses) < len(VALID_HARNESSES))
    repo_res = resolve_repos(
        metas=metas,
        explicit_repos=explicit_repos,
        no_auto_repos=no_auto_repos,
        min_repo_sessions=min_repo_sessions,
        max_repos=max_repos,
        cwd=getattr(args, "current_cwd", "") or None,
        has_narrowing_scope=has_narrowing_scope,
        project_filter=args.project or "",
    )
    repo_paths = list(repo_res.get("repo_paths") or [])
    skills_dirs = getattr(args, "skills_dir", None) or None
    git_memo = {}
    git_conn = open_meta_index(cache_dir)
    try:
        cp_raw = discover_changepoints(
            skills_dirs=skills_dirs,
            repo_paths=repo_paths,
            cache_dir=cache_dir,
            index_conn=git_conn,
            git_memo=git_memo,
        )
        repos = collect_git_stats_batch(
            repo_paths,
            since_str,
            cache_dir=cache_dir,
            index_conn=git_conn,
            git_memo=git_memo,
        )
        canon_by_path = {}
        for rr in repo_res.get("repos") or []:
            if isinstance(rr, dict) and rr.get("path") and rr.get("canonical_id"):
                canon_by_path[os.path.realpath(rr["path"])] = rr["canonical_id"]
        for rrow in repos:
            if isinstance(rrow, dict) and rrow.get("path") and rrow.get("canonical_id"):
                canon_by_path.setdefault(os.path.realpath(rrow["path"]), rrow["canonical_id"])
        repo_heads = {}
        for rp in repo_paths:
            _, head_sha, _ = resolve_git_identity(rp, memo=git_memo)
            if head_sha:
                real_rp = os.path.realpath(rp)
                cid = canon_by_path.get(real_rp) or canonical_repo_id(rp) or os.path.basename(os.path.abspath(rp))
                repo_heads[cid] = head_sha
    finally:
        if git_conn is not None:
            try:
                git_conn.close()
            except Exception:
                pass
    if bool(getattr(args, "since_last_edit", False)):
        loaded_sks = {sk for m in metas.values() for sk in (m.get("skill_loads") or [])}
        lce = latest_changepoint_epoch(cp_raw, loaded_skills=loaded_sks)
        if lce:
            metas = {k: m for k, m in metas.items() if float(m.get("last_epoch") or m.get("first_epoch") or m.get("source_mtime") or 0) >= lce}

    tree = build_session_tree(metas)
    children = tree["children"]
    main_skill_loads, subagent_skill_loads = skill_load_split(metas, tree=tree)

    top_metas = [m for k, m in metas.items() if k not in children]
    facets = {}
    if os.path.isdir(facets_dir):
        for k in metas:
            f = read_json(os.path.join(facets_dir, k + ".json"))
            if f:
                facets[k] = f

    tools = Counter()
    err_cats = Counter()
    langs = Counter()
    hours = Counter()
    gaps_with_harness = []
    projects = Counter()
    by_harness = defaultdict(lambda: {
        "sessions": 0, "top_sessions": 0, "facets": 0,
        "prompts": 0, "tool_calls": 0, "errors": 0,
        "tokens_in": 0, "tokens_out": 0,
        "attributed_tokens_in": 0.0, "attributed_tokens_out": 0.0,
    })
    dates = set()
    total_prompts = total_tools = total_commits = total_pushes = 0

    for k, m in metas.items():
        h = m["harness"]
        by_harness[h]["sessions"] += 1
        if k not in children:
            by_harness[h]["top_sessions"] += 1
        if k in facets:
            by_harness[h]["facets"] += 1
        p_cnt = int(m.get("prompts") or 0)
        t_cnt = int(m.get("tool_calls") or 0)
        e_cnt = sum((m.get("errors") or {}).values())
        by_harness[h]["prompts"] += p_cnt
        by_harness[h]["tool_calls"] += t_cnt
        by_harness[h]["errors"] += e_cnt
        tin_raw = m.get("tokens_in_total") if m.get("tokens_in_total") is not None else m.get("tokens_in")
        by_harness[h]["tokens_in"] += max(0, safe_int(tin_raw, 0))
        by_harness[h]["tokens_out"] += max(0, safe_int(m.get("tokens_out"), 0))
        total_prompts += p_cnt
        total_tools += t_cnt
        total_commits += int(m.get("git_commits") or 0)
        total_pushes += int(m.get("git_pushes") or 0)
        for tn, tv in (m.get("tools") or {}).items():
            tools[tn] += tv
        for ec, ev in (m.get("error_categories") or {}).items():
            err_cats[ec] += ev
        for ln, lv in (m.get("languages") or {}).items():
            langs[ln] += lv
        for hr, hv in (m.get("message_hours") or {}).items():
            hours[str(hr)] += hv
        for g in m.get("response_gaps") or []:
            if isinstance(g, (int, float)) and g >= 2:
                gaps_with_harness.append((float(g), h))
        proj = os.path.basename(str(m.get("project") or "").rstrip("/")) or "unknown"
        if k not in children:
            projects[proj] += 1
        ft = str(m.get("first_ts") or "")[:10]
        lt = str(m.get("last_ts") or "")[:10]
        if ft and (not since_str or ft >= since_str):
            dates.add(ft)
        elif lt and (not since_str or lt >= since_str):
            dates.add(lt)

    gap_buckets, med_gap, avg_gap, med_gap_by_harness = gap_stats(gaps_with_harness)
    prompt_dist, interjections = interjection_stats(top_metas)
    ij_reasons, ij_by_skill, ij_unattr = interjection_reason_stats(top_metas, metas.values())
    interjections["reasons"] = ij_reasons
    interjections["unattributed_reasons"] = ij_unattr
    skill_locations = {}
    skill_collisions_raw = {}
    skill_sizes = load_skill_sizes(
        skills_dirs=skills_dirs,
        repo_paths=repo_paths,
        collisions_out=skill_collisions_raw,
        locations_out=skill_locations,
    )
    skill_costs = attribute_skill_costs(metas.values(), skill_sizes=skill_sizes)
    skill_collisions = summarize_skill_collisions(skill_collisions_raw, repo_paths=repo_paths)
    if skill_collisions:
        skill_costs["skill_collisions"] = skill_collisions
    for h, c in (skill_costs.get("by_harness") or {}).items():
        if h in by_harness:
            by_harness[h]["attributed_tokens_in"] = c.get("attributed_tokens_in", 0.0)
            by_harness[h]["attributed_tokens_out"] = c.get("attributed_tokens_out", 0.0)
    mined_skills = Counter(skill_costs["mined_skills"])
    repositories = repo_stats(metas, children, resolved_repos=repo_res.get("repos"))

    goal_cats = Counter()
    session_types = Counter()
    outcomes = Counter()
    friction_types = Counter()
    primary_success = Counter()
    satisfaction = Counter()
    facet_summaries = []
    for k, f in facets.items():
        for gc, gv in (f.get("goal_categories") or {}).items():
            goal_cats[gc] += gv
        session_types[f.get("session_type") or "single_task"] += 1
        outcomes[f.get("outcome") or "unclear"] += 1
        for fc, fv in (f.get("friction_counts") or {}).items():
            friction_types[fc] += fv
        ps = f.get("primary_success") or "none"
        if ps != "none":
            primary_success[ps] += 1
        satisfaction[f.get("satisfaction") or "unsure"] += 1
        m = metas.get(k) or {}
        facet_summaries.append({
            "session_id": f["session_id"][:16],
            "harness": f["harness"],
            "project": os.path.basename(str(m.get("project") or "").rstrip("/")) or "unknown",
            "goal": f.get("underlying_goal") or "",
            "outcome": f.get("outcome") or "unclear",
            "friction": f.get("friction_counts") or {},
            "friction_detail": f.get("friction_detail") or "",
            "summary": f.get("brief_summary") or "",
        })

    log_paths = [p for p in (args.log or []) if p] or [default_usage_log()]
    hook_events, fixtures_dropped = _read_hook_events(log_paths, since_str)
    if explicit_sessions:
        hook_events = filter_hook_events_by_sessions(hook_events, metas)
    costs_by_skill = {r["skill"]: r for r in skill_costs["per_skill"]}
    skill_table, hooks_summary = _aggregate_hooks(
        hook_events,
        mined_skills,
        costs_by_skill,
        metas,
        main_loads=main_skill_loads,
        subagent_loads=subagent_skill_loads,
    )

    hook_health = aggregate_hook_health(metas.values())
    failure_evidence = rollup_failure_evidence(metas.values())
    inv_collisions_raw = {}
    skill_inventory = load_skill_inventory(
        skills_dirs=skills_dirs,
        repo_paths=repo_paths,
        hook_health=hook_health,
        collisions_out=inv_collisions_raw,
    )

    no_gh_cache = bool(getattr(args, "no_github_cache", False))
    cached_rev, cached_pc = ([], []) if no_gh_cache else discover_cached_github_files_for_resolved(repo_res, cache_dir=cache_dir)
    pc_src = (getattr(args, "papercuts", "") or "") or (cached_pc if cached_pc else "")
    papercuts = papercut_stats(pc_src)
    filed_by_skill = papercuts["per_skill"] if papercuts else {}
    rev_paths = list(dict.fromkeys([p for p in (getattr(args, "pr_reviews", None) or []) if p] + cached_rev))
    active_gh_repos = list(repo_res.get("gh_slugs") or [])
    review_escapes = review_escape_stats(
        rev_paths,
        metas=metas,
        since_epoch=since_ep,
        active_github_repos=active_gh_repos if active_gh_repos else None,
        since_str="" if all_time else since_str,
    )
    if isinstance(review_escapes, dict) and isinstance(review_escapes.get("coverage"), dict):
        github_coverage = review_escapes["coverage"]
    else:
        github_coverage = {
            "active_github_repos": sorted(set(active_gh_repos)),
            "synced_github_repos": [],
            "missing_github_repos": sorted(set(active_gh_repos)),
            "synced_count": 0,
            "active_count": len(set(active_gh_repos)),
        }
    routing_evals = load_routing_evals(getattr(args, "routing_evals", None) or [])
    model_routing = compute_routing_scorecard(
        metas, facets, review_escapes, children, routing_evals=routing_evals, failure_evidence=failure_evidence
    )
    rev_by_skill = review_escapes["per_skill"] if review_escapes else {}
    eval_records = []
    evals = eval_stats(getattr(args, "evals", None) or [], records_out=eval_records)
    history_paths = getattr(args, "eval_history", None) or []
    eval_trend_stats = None
    if evals is not None or history_paths:
        history, trend_sources, history_skipped = load_eval_history(history_paths)
        eval_trend_stats = eval_trends(
            eval_records + history, (evals["sources"] if evals else []) + trend_sources, history_skipped)
    evals_by_skill = evals["per_skill"] if evals else {}
    trigger_evals = trigger_stats(getattr(args, "trigger_evals", None) or [])
    join_trigger_rows(skill_table, trigger_evals)
    for row in skill_table:
        counts = filed_by_skill.get(row["skill"], {"filed": 0, "open": 0, "fixed": 0})
        row["papercut_filed"] = counts["filed"]
        row["papercut_open"] = counts.get("open", max(0, counts["filed"] - counts["fixed"]))
        row["papercut_fixed"] = counts["fixed"]
        rs = rev_by_skill.get(row["skill"]) or {}
        row["escaped_p1"] = safe_int(rs.get("real_p1"), 0)
        row["escaped_p2"] = safe_int(rs.get("real_p2"), 0)
        ev = evals_by_skill.get(row["skill"]) or {}
        row["eval_win_rate"] = ev.get("win_rate")
        row["eval_noise_band"] = ev.get("noise_band")
        row["eval_pass_rate"] = ev.get("pass_rate_with")
        row["eval_pairs"] = ev.get("cross_pairs")
        sk_ij = ij_by_skill.get(row["skill"]) or {}
        row["redirect_interjections"] = round(safe_float(sk_ij.get("redirect_goal"), 0.0), 2)
        row["top_interjection_reason"] = (
            max(sk_ij.items(), key=lambda kv: (kv[1], kv[0]))[0] if sk_ij else None
        )

    today_iso = datetime.datetime.now(datetime.timezone.utc).date().isoformat()
    span_from = min(dates) if dates else since_str
    span_to = max(dates) if dates else today_iso
    days_active = max(1, len(dates))
    cp_impact = compute_changepoint_impact(metas.values(), hook_events, skill_sizes, cp_raw, since_epoch=since_ep)
    ignore_cp = bool(getattr(args, "ignore_changepoints", False))
    pareto = compute_pareto_analysis(skill_table, eval_trend_stats)
    skill_recs = build_skill_recommendations(
        skill_table, repositories, skill_sizes, ij_unattr, days_active,
        pareto=pareto, changepoints=None if ignore_cp else cp_impact,
        review_escapes=review_escapes,
        active_skills=hooks_summary.get("active_skills"),
        harness_filter=harness_filter,
        skill_inventory=skill_inventory,
        failure_evidence=failure_evidence,
        skill_locations=skill_locations,
    )
    flow_determinism = compute_flow_determinism(
        metas,
        facets=facets,
        review_escapes=review_escapes,
        hook_health=hook_health,
        failure_evidence=failure_evidence,
        skill_table=skill_table,
        skill_inventory=skill_inventory,
        skill_sizes=skill_sizes,
        skill_locations=skill_locations,
        changepoints=None if ignore_cp else cp_impact,
        children=children,
    )
    sess_health = session_health_stats(
        metas.values(),
        skill_costs,
        skill_sizes=skill_sizes,
        facets=facets,
        digests_dir=os.path.join(cache_dir, "digests"),
    )
    scope_meta = build_scope_meta(
        harnesses,
        args.project,
        since_str,
        args.days if days_explicit else 30,
        all_time,
        session_ids=matched_sids,
        missing_sessions=missing_specs,
        explicit_repos=explicit_repos,
        no_auto_repos=no_auto_repos,
    )
    pc_files = [pc_src] if isinstance(pc_src, str) and pc_src else (list(pc_src) if isinstance(pc_src, (list, tuple)) else [])
    gh_fp_files = list(dict.fromkeys(list(rev_paths) + pc_files))
    hook_log_files = list(_iter_hook_log_paths(log_paths))
    run_fingerprint = compute_run_fingerprint(
        metas=metas,
        facets=facets,
        repo_heads=repo_heads,
        github_files=gh_fp_files,
        hook_log_files=hook_log_files,
        hook_event_count=len(hook_events),
        scope_key=scope_meta.get("scope_key"),
    )
    reports_dir = getattr(args, "reports_dir", "") or None
    _, latest_scope_snap = find_scope_matched_snapshot(
        reports_dir=reports_dir,
        scope_key=scope_meta.get("scope_key"),
    )
    unchanged_since_prev = bool(
        latest_scope_snap
        and latest_scope_snap.get("run_fingerprint")
        and latest_scope_snap.get("run_fingerprint") == run_fingerprint
    )
    sess_details = session_detail_rows(metas, children, facets, limit=25) if (explicit_sessions or len(top_metas) == 1) else []

    agg = {
        "meta": {
            "from": span_from,
            "to": span_to,
            "since": since_str or None,
            "days_active": days_active,
            "harnesses": harnesses,
            "project": args.project or None,
            "scope": scope_meta,
            "run_fingerprint": run_fingerprint,
            "unchanged_since_prev": unchanged_since_prev,
            "repo_heads": repo_heads,
            "total_sessions": len(metas),
            "top_level_sessions": len(top_metas),
            "child_sessions": len(children),
            "facets_analyzed": len(facets),
            "prompts": total_prompts,
            "msgs_per_day": round(total_prompts / days_active, 1),
            "tool_calls": total_tools,
            "git_commits_in_transcripts": total_commits,
            "git_pushes_in_transcripts": total_pushes,
            "fixtures_excluded": fixtures_dropped,
            "repos": repos,
            "resolved_repos": repo_res.get("repos") or [],
            "repo_discovery_mode": repo_res.get("mode") or "auto",
            "github_coverage": github_coverage,
        },
        "sessions_detail": sess_details,
        "by_harness": dict(by_harness),
        "hooks": hooks_summary,
        "hook_health": hook_health,
        "failure_evidence": failure_evidence,
        "skill_inventory": skill_inventory,
        "charts": {
            "what_you_wanted": dict(goal_cats.most_common(8)),
            "top_tools": dict(tools.most_common(8)),
            "languages": dict(langs.most_common(8)),
            "session_types": dict(session_types.most_common(8)),
            "response_time_buckets": {b: gap_buckets[b] for b in ("2-10s", "10-30s", "30s-1m", "1-2m", "2-5m", "5-15m", ">15m")},
            "prompt_distribution": dict(prompt_dist),
            "interjection_reasons": ij_reasons,
            "median_response_gap_s": med_gap,
            "median_response_gap_s_by_harness": med_gap_by_harness,
            "avg_response_gap_s": avg_gap,
            "hour_counts_utc": {str(h): hours[str(h)] for h in range(24)},
            "tool_error_categories": tool_error_chart(err_cats),
            "what_helped_most": dict(primary_success.most_common(8)),
            "outcomes": dict(outcomes.most_common(8)),
            "primary_friction_types": dict(friction_types.most_common(8)),
            "satisfaction": dict(satisfaction.most_common(6)),
            "multi_agent_overlap": _compute_overlap(top_metas),
        },
        "projects": dict(projects.most_common(12)),
        "repositories": repositories,
        "skill_table": skill_table,
        "changepoints": cp_impact,
        "pareto": pareto,
        "skill_recommendations": skill_recs,
        "session_health": sess_health,
        "flow_determinism": flow_determinism,
        "model_routing": model_routing,
        "skill_costs": skill_costs,
        "papercuts": papercuts,
        "review_escapes": review_escapes,
        "evals": evals,
        "eval_trends": eval_trend_stats,
        "trigger_evals": trigger_evals,
        "interjections": interjections,
        "facet_summaries": facet_summaries,
        "not_tracked": [
            "Full transcript contents, file contents, and secrets (telemetry logs and snapshots stay content-free by design; outlier drill-downs show bounded, redacted prompt snippets, goal summaries, and sanitized failure samples).",
            *harness_hook_caveats(hooks_summary),
            "Correlation is never causation: session outcomes and satisfaction are estimated from bounded session summaries.",
        ],
    }
    agg["coaching_playbook"] = build_coaching_playbook(agg, sess_health)
    agg["radar_profile"] = compute_radar_profile(agg)
    compare_path = getattr(args, "compare", "") or ""
    compare_prev = bool(getattr(args, "compare_prev", False))
    agg["diff_from_prev"] = None
    if compare_path or compare_prev:
        prev_snap = None
        if compare_path:
            prev_snap = read_json(compare_path)
            if not isinstance(prev_snap, dict) or not prev_snap.get("kpis"):
                sys.stderr.write(f"debrief aggregate: invalid or missing --compare snapshot: {compare_path}\n")
                raise SystemExit(2)
        else:
            _, prev_snap = find_previous_snapshot(
                reports_dir=getattr(args, "reports_dir", "") or None,
                scope_key=scope_meta.get("scope_key"),
            )
        if prev_snap:
            skills_dirs = getattr(args, "skills_dir", None) or None
            curr_snap = build_snapshot(
                agg, repo_paths=repo_paths, skills_dirs=skills_dirs, repo_heads=repo_heads
            )
            agg["diff_from_prev"] = diff_snapshots(
                prev_snap, curr_snap, repo_paths=repo_paths, skills_dirs=skills_dirs
            )
            if compare_prev and agg["diff_from_prev"].get("unchanged_since_prev"):
                agg["meta"]["unchanged_since_prev"] = True
    if args.out:
        atomic_write_json(args.out, agg)
    sys.stdout.write(json.dumps(agg, indent=2, sort_keys=True) + "\n")
