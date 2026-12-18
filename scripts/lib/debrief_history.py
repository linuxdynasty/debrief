#!/usr/bin/env python3
"""Historical checkpoint aggregation, Start->Now trajectory math, and Delta Strip computation for /debrief v3."""
import datetime
import glob
import os

from debrief_common import read_json, safe_float, safe_int, ts_to_epoch
from debrief_diff import default_snapshots_dir
from debrief_format import fmt_tokens

_HELPED_STATUSES = frozenset({"implemented_verified", "improved"})
_WATCHING_STATUSES = frozenset({
    "implemented_pending_data",
    "awaiting_data",
    "insufficient_baseline",
    "unchanged",
    "resolved_externally",
})
_ATTENTION_STATUSES = frozenset({"implemented_ineffective", "regressed"})


def format_human_date(raw_ts):
    """Format an ISO timestamp or YYYY-MM-DD date string as 'Nov 10, 2026'."""
    if not raw_ts:
        return ""
    s = str(raw_ts).strip()
    ep = ts_to_epoch(s)
    if ep is not None:
        dt = datetime.datetime.fromtimestamp(ep, tz=datetime.timezone.utc)
        return f"{dt.strftime('%b')} {dt.day}, {dt.year}"
    if len(s) >= 10 and s[4:5] == "-" and s[7:8] == "-":
        try:
            d = datetime.date.fromisoformat(s[:10])
            return f"{d.strftime('%b')} {d.day}, {d.year}"
        except ValueError:
            pass
    return s


def _short_date(raw_ts):
    """Format an ISO timestamp as short axis label 'Nov 10'."""
    if not raw_ts:
        return ""
    ep = ts_to_epoch(str(raw_ts).strip())
    if ep is not None:
        dt = datetime.datetime.fromtimestamp(ep, tz=datetime.timezone.utc)
        return f"{dt.strftime('%b')} {dt.day}"
    s = str(raw_ts).strip()
    if len(s) >= 10 and s[4:5] == "-" and s[7:8] == "-":
        try:
            d = datetime.date.fromisoformat(s[:10])
            return f"{d.strftime('%b')} {d.day}"
        except ValueError:
            pass
    return s[:10]


def _iso_week_monday(wkey):
    """Return datetime.date for Monday of ISO week 'YYYY-Www', or None."""
    s = str(wkey or "").strip()
    if len(s) == 8 and s[4:6] == "-W":
        try:
            return datetime.date.fromisocalendar(int(s[:4]), int(s[6:8]), 1)
        except ValueError:
            return None
    return None


def _iso_week_monday_label(wkey):
    """Convert ISO week key 'YYYY-Www' into a concise Monday short label like 'Nov 2'."""
    mon = _iso_week_monday(wkey)
    if mon is not None:
        return f"{mon.strftime('%b')} {mon.day}"
    return str(wkey or "")


def _iso_week_key(raw_ts):
    """Return ('YYYY-Www', Monday short label) for an ISO timestamp, or (None, '')."""
    ep = ts_to_epoch(str(raw_ts or "").strip())
    if ep is None:
        s = str(raw_ts or "").strip()
        if len(s) >= 10 and s[4:5] == "-" and s[7:8] == "-":
            try:
                d = datetime.date.fromisoformat(s[:10])
                iso_y, iso_w, _ = d.isocalendar()
                mon = datetime.date.fromisocalendar(iso_y, iso_w, 1)
                return f"{iso_y}-W{iso_w:02d}", f"{mon.strftime('%b')} {mon.day}"
            except ValueError:
                return None, ""
        return None, ""
    dt = datetime.datetime.fromtimestamp(ep, tz=datetime.timezone.utc)
    iso_y, iso_w, _ = dt.isocalendar()
    mon = datetime.date.fromisocalendar(iso_y, iso_w, 1)
    return f"{iso_y}-W{iso_w:02d}", f"{mon.strftime('%b')} {mon.day}"


def fmt_plain_num(val, decimals=2):
    """Format a float cleanly without trailing zeros or negative zero."""
    if val is None:
        return "—"
    v = round(float(val), decimals) + 0.0
    if v == 0.0:
        return "0"
    txt = f"{v:.{decimals}f}"
    if "." in txt:
        txt = txt.rstrip("0").rstrip(".")
    return txt


def classify_fix_pill(raw_status):
    """Strictly map internal verdict status to plain-English pill label & CSS key."""
    st = str(raw_status or "").strip().lower()
    if st in _HELPED_STATUSES:
        return "Helped", "helped"
    if st in _ATTENTION_STATUSES:
        return "Needs attention", "attention"
    if st in _WATCHING_STATUSES:
        return "Still watching", "watching"
    return "Still watching", "watching"


def _legacy_snapshot_signature(snap):
    """Content-free signature for collapsing consecutive identical legacy snapshots without run_fingerprint."""
    kpis = snap.get("kpis") if isinstance(snap.get("kpis"), dict) else {}
    scope_key = str((snap.get("scope") or {}).get("scope_key") or "")
    heads = tuple(sorted((str(k), str(v)) for k, v in (snap.get("repo_heads") or {}).items()))
    rev_by_repo = snap.get("serious_pr_bugs_by_repo")
    if not isinstance(rev_by_repo, dict):
        rev_sum = snap.get("review_summary") if isinstance(snap.get("review_summary"), dict) else {}
        rev_by_repo = rev_sum.get("serious_by_repo") if isinstance(rev_sum.get("serious_by_repo"), dict) else {}
    rev_sig = tuple(sorted((str(k), safe_int(v, 0)) for k, v in rev_by_repo.items()))
    rev_sum_obj = snap.get("review_summary") if isinstance(snap.get("review_summary"), dict) else {}
    wk_rev = rev_sum_obj.get("weekly_serious_by_repo") if isinstance(rev_sum_obj.get("weekly_serious_by_repo"), dict) else None
    wk_sig = (
        tuple(
            (str(wk), tuple(sorted((str(r), safe_int(c, 0)) for r, c in rmap.items())))
            for wk, rmap in sorted(wk_rev.items())
            if isinstance(rmap, dict)
        )
        if wk_rev
        else ()
    )
    recs_sig = tuple(
        sorted(
            (str(r.get("rec_id") or ""), str(r.get("target") or ""), str(r.get("target_sha") or ""))
            for r in (snap.get("recommendations") or [])
            if isinstance(r, dict)
        )
    )
    kpi_sig = (
        safe_int(kpis.get("total_sessions"), 0),
        safe_int(kpis.get("top_level_sessions"), 0),
        safe_int(kpis.get("total_errors"), 0),
        kpis.get("errors_per_session"),
        kpis.get("errors_per_chat"),
        safe_int(kpis.get("redirect_goal"), 0),
        kpis.get("redirect_per_session"),
        safe_int(kpis.get("total_tokens"), 0),
        kpis.get("review_prs_reviewed"),
        kpis.get("review_escape_rate_pct"),
        kpis.get("serious_pr_bugs"),
        kpis.get("clean_prs_pct"),
        kpis.get("skills_self_loaded_pct"),
        kpis.get("post_edit_verified_pct"),
        kpis.get("oversized_skills_count"),
        kpis.get("false_green_sessions"),
    )
    return (scope_key, heads, kpi_sig, rev_sig, wk_sig, recs_sig)


def _snapshots_are_equivalent(prev_snap, curr_snap):
    """Return True if two consecutive snapshots represent the exact same underlying state."""
    pfp = str(prev_snap.get("run_fingerprint") or "").strip()
    cfp = str(curr_snap.get("run_fingerprint") or "").strip()
    if pfp and cfp:
        return pfp == cfp
    return _legacy_snapshot_signature(prev_snap) == _legacy_snapshot_signature(curr_snap)


def _sort_key_snapshot(item):
    snap, fname = item
    ep = ts_to_epoch(snap.get("recorded_at"))
    return (ep if ep is not None else 0.0, str(snap.get("snapshot_id") or ""), str(fname or ""))


def load_scope_snapshots(reports_dir=None, scope_key=None):
    """Load all persisted snapshots matching scope_key in chronological order."""
    sdir = default_snapshots_dir(reports_dir)
    if not os.path.isdir(sdir):
        return []
    want_key = str(scope_key or "").strip()

    def _matches(obj):
        if not isinstance(obj, dict) or not isinstance(obj.get("kpis"), dict):
            return False
        skey = str((obj.get("scope") or {}).get("scope_key") or "").strip()
        if want_key:
            return skey == want_key
        return True

    items = []
    for path in sorted(glob.glob(os.path.join(sdir, "snap-*.json"))):
        obj = read_json(path)
        if _matches(obj):
            items.append((obj, os.path.basename(path)))

    # Fallback when only pointer files exist (e.g. minimal hand-seeded snapshot dirs)
    if not items:
        cands = []
        if want_key:
            cands.append(os.path.join(sdir, f"latest-{want_key}.json"))
        cands.append(os.path.join(sdir, "latest-snapshot.json"))
        for path in cands:
            if os.path.isfile(path):
                obj = read_json(path)
                if _matches(obj):
                    items.append((obj, os.path.basename(path)))
                    break

    items.sort(key=_sort_key_snapshot)
    return [snap for snap, _ in items]


def deduplicate_snapshots(snapshots):
    """Collapse consecutive identical runs (by run_fingerprint or legacy metrics signature).

    Returns (distinct_snapshots, collapsed_noop_runs). Live unsaved current snapshots
    tagged with ``_live_current=True`` collapse without inflating ``collapsed_noop_runs``.
    """
    distinct = []
    collapsed = 0
    for snap in snapshots or []:
        if not isinstance(snap, dict) or not isinstance(snap.get("kpis"), dict):
            continue
        is_live = bool(snap.get("_live_current"))
        if distinct and _snapshots_are_equivalent(distinct[-1], snap):
            if not is_live:
                collapsed += 1
            continue
        distinct.append(snap)
    return distinct, collapsed


def _snap_sessions(snap):
    kpis = snap.get("kpis") if isinstance(snap.get("kpis"), dict) else {}
    if "top_level_sessions" in kpis and kpis["top_level_sessions"] is not None:
        return max(0, safe_int(kpis["top_level_sessions"], 0))
    return max(0, safe_int(kpis.get("total_sessions"), 0))


def _snap_errors_per_chat(snap):
    kpis = snap.get("kpis") if isinstance(snap.get("kpis"), dict) else {}
    if kpis.get("errors_per_chat") is not None:
        return round(safe_float(kpis["errors_per_chat"], 0.0), 2) + 0.0
    if "top_level_sessions" in kpis and kpis["top_level_sessions"] is not None and kpis.get("total_errors") is not None:
        top_s = safe_int(kpis["top_level_sessions"], 0)
        if top_s > 0:
            return round(safe_float(kpis["total_errors"], 0.0) / float(top_s), 2) + 0.0
        return None
    if kpis.get("errors_per_session") is not None and _snap_sessions(snap) > 0:
        return round(safe_float(kpis["errors_per_session"], 0.0), 2) + 0.0
    return None


def _snap_redirects_per_chat(snap):
    kpis = snap.get("kpis") if isinstance(snap.get("kpis"), dict) else {}
    if "top_level_sessions" in kpis and kpis["top_level_sessions"] is not None and kpis.get("redirect_goal") is not None:
        top_s = safe_int(kpis["top_level_sessions"], 0)
        if top_s > 0:
            return round(safe_float(kpis["redirect_goal"], 0.0) / float(top_s), 2) + 0.0
        return None
    if kpis.get("redirect_per_session") is not None and _snap_sessions(snap) > 0:
        return round(safe_float(kpis["redirect_per_session"], 0.0), 2) + 0.0
    return None


def _snap_clean_prs_pct(snap):
    kpis = snap.get("kpis") if isinstance(snap.get("kpis"), dict) else {}
    rev_sum = snap.get("review_summary") if isinstance(snap.get("review_summary"), dict) else {}
    prs_rev = safe_int(rev_sum.get("prs_reviewed"), safe_int(kpis.get("review_prs_reviewed"), 0))
    if prs_rev <= 0:
        return None
    if rev_sum.get("clean_prs_pct") is not None:
        return round(max(0.0, min(100.0, safe_float(rev_sum["clean_prs_pct"], 0.0))), 1) + 0.0
    if kpis.get("clean_prs_pct") is not None:
        return round(max(0.0, min(100.0, safe_float(kpis["clean_prs_pct"], 0.0))), 1) + 0.0
    if rev_sum.get("prs_with_serious_escapes") is not None:
        clean = max(0, prs_rev - safe_int(rev_sum["prs_with_serious_escapes"], 0))
        return round(100.0 * clean / float(prs_rev), 1) + 0.0
    if kpis.get("review_prs_with_serious_escapes") is not None:
        clean = max(0, prs_rev - safe_int(kpis["review_prs_with_serious_escapes"], 0))
        return round(100.0 * clean / float(prs_rev), 1) + 0.0
    return None


def _snap_skills_self_loaded_pct(snap):
    kpis = snap.get("kpis") if isinstance(snap.get("kpis"), dict) else {}
    if kpis.get("skills_self_loaded_pct") is not None:
        return round(max(0.0, min(100.0, safe_float(kpis["skills_self_loaded_pct"], 0.0))), 1) + 0.0
    radar = snap.get("radar") if isinstance(snap.get("radar"), dict) else {}
    trig = ((radar.get("axes") or {}).get("trigger")) if isinstance(radar.get("axes"), dict) else None
    if isinstance(trig, dict) and trig.get("score") is not None:
        return round(max(0.0, min(100.0, safe_float(trig["score"], 0.0) * 100.0)), 1) + 0.0
    sm_map = snap.get("skill_metrics") if isinstance(snap.get("skill_metrics"), dict) else {}
    forced_num = 0.0
    forced_den = 0
    for rec in sm_map.values():
        if not isinstance(rec, dict):
            continue
        hl = safe_int(rec.get("hook_loads"), 0)
        fp = rec.get("forced_pct")
        if hl >= 1 and fp is not None:
            fp_f = safe_float(fp, -1.0)
            if 0.0 <= fp_f <= 100.0:
                forced_num += hl * fp_f
                forced_den += hl
    if forced_den > 0:
        return round(max(0.0, min(100.0, 100.0 - forced_num / float(forced_den))), 1) + 0.0
    return None


def _snap_serious_pr_bugs(snap):
    """Return (by_repo_dict_or_None, prs_reviewed, timing_noise_excluded) strictly for P0/P1 real bugs."""
    kpis = snap.get("kpis") if isinstance(snap.get("kpis"), dict) else {}
    rev_sum = snap.get("review_summary") if isinstance(snap.get("review_summary"), dict) else {}
    prs_rev = safe_int(rev_sum.get("prs_reviewed"), safe_int(kpis.get("review_prs_reviewed"), 0))
    timing_excl = safe_int(rev_sum.get("timing_noise_p1"), safe_int(kpis.get("review_timing_noise_p1"), 0))

    raw_by_repo = snap.get("serious_pr_bugs_by_repo")
    if not isinstance(raw_by_repo, dict):
        raw_by_repo = rev_sum.get("serious_by_repo") if isinstance(rev_sum.get("serious_by_repo"), dict) else None

    if isinstance(raw_by_repo, dict):
        cleaned = {str(k).strip(): max(0, safe_int(v, 0)) for k, v in sorted(raw_by_repo.items()) if str(k).strip()}
        if prs_rev > 0 or cleaned:
            return cleaned, prs_rev, timing_excl
        return None, 0, timing_excl

    if prs_rev > 0 and kpis.get("serious_pr_bugs") is not None:
        tot = max(0, safe_int(kpis.get("serious_pr_bugs"), 0))
        rids = [str(r).strip() for r in (snap.get("resolved_repo_ids") or []) if str(r).strip()]
        if len(rids) == 1:
            return {rids[0]: tot}, prs_rev, timing_excl
        if tot > 0:
            return {"workspace": tot}, prs_rev, timing_excl
        return {}, prs_rev, timing_excl

    return None, 0, timing_excl


def _snap_weekly_serious_pr_bugs(snap):
    """Return (weekly_by_repo_or_None, weekly_timing_noise_dict) from a snapshot's per-PR event-week map."""
    rev_sum = snap.get("review_summary") if isinstance(snap.get("review_summary"), dict) else {}
    raw = rev_sum.get("weekly_serious_by_repo")
    if not isinstance(raw, dict):
        raw = snap.get("weekly_serious_by_repo")
    if not isinstance(raw, dict) or not raw:
        return None, {}
    cleaned = {}
    for wk, rmap in sorted(raw.items()):
        wkey = str(wk or "").strip()
        if not wkey or not isinstance(rmap, dict):
            continue
        clean_rmap = {
            str(rk).strip(): max(0, safe_int(rv, 0))
            for rk, rv in sorted(rmap.items())
            if str(rk).strip()
        }
        if clean_rmap:
            cleaned[wkey] = clean_rmap
    if not cleaned:
        return None, {}
    raw_noise = rev_sum.get("weekly_timing_noise_p1")
    if not isinstance(raw_noise, dict):
        raw_noise = snap.get("weekly_timing_noise_p1")
    noise_map = {}
    if isinstance(raw_noise, dict):
        for wk, cnt in raw_noise.items():
            wkey = str(wk or "").strip()
            if wkey in cleaned:
                noise_map[wkey] = max(0, safe_int(cnt, 0))
    return cleaned, noise_map


def _snapshot_week_coverage(snap, wkey):
    """Estimate how many seconds of ISO week wkey fall inside snap's rolling window."""
    mon = _iso_week_monday(wkey)
    rec_ep = ts_to_epoch(snap.get("recorded_at"))
    if mon is None or rec_ep is None:
        return 0.0
    wk_start = datetime.datetime(mon.year, mon.month, mon.day, tzinfo=datetime.timezone.utc).timestamp()
    wk_end = wk_start + 7.0 * 86400.0
    scope = snap.get("scope") if isinstance(snap.get("scope"), dict) else {}
    if scope.get("all_time"):
        win_start = float("-inf")
    elif isinstance(scope.get("days"), (int, float)) and scope["days"] > 0:
        win_start = rec_ep - float(scope["days"]) * 86400.0
    else:
        win_start = float("-inf")
    overlap = min(wk_end, rec_ep) - max(wk_start, win_start)
    return max(0.0, overlap)


def _snapshot_min_iso_week(snap):
    """Return the snapshot's UTC ISO week lower bound ('YYYY-Www') for windowed scopes, or None."""
    scope = snap.get("scope") if isinstance(snap.get("scope"), dict) else {}
    if scope.get("all_time"):
        return None
    since_raw = scope.get("since")
    if since_raw:
        wk, _ = _iso_week_key(since_raw)
        if wk:
            return wk
    days = safe_int(scope.get("days"), 0)
    rec_ep = ts_to_epoch(snap.get("recorded_at"))
    if days > 0 and rec_ep is not None and rec_ep > 0.0:
        win_start = rec_ep - (days * 86400.0)
        if win_start > 0.0:
            try:
                dt = datetime.datetime.fromtimestamp(win_start, tz=datetime.timezone.utc)
                iso_y, iso_w, _ = dt.isocalendar()
                return f"{iso_y:04d}-W{iso_w:02d}"
            except (OverflowError, OSError, ValueError):
                return None
    return None


def _build_weekly_pr_bugs_from_events(deduped):
    """Merge true per-PR event-week serious P0/P1 counts across snapshots without double-counting."""
    best_cell = {}   # (wkey, repo) -> ((coverage_s, snap_idx), count)
    best_noise = {}  # wkey -> ((coverage_s, snap_idx), noise_count)
    all_weeks = set()
    all_repos = set()

    for idx, snap in enumerate(deduped):
        wk_map, noise_map = _snap_weekly_serious_pr_bugs(snap)
        if not wk_map:
            continue
        snap_min_week = _snapshot_min_iso_week(snap)
        for wkey, rmap in wk_map.items():
            if snap_min_week and wkey < snap_min_week:
                continue
            all_weeks.add(wkey)
            cov = _snapshot_week_coverage(snap, wkey)
            rank = (round(cov, 1), idx)
            for rname, cnt in rmap.items():
                all_repos.add(rname)
                cell_key = (wkey, rname)
                prev = best_cell.get(cell_key)
                if prev is None or rank >= prev[0]:
                    best_cell[cell_key] = (rank, cnt)
            if wkey in noise_map:
                prev_n = best_noise.get(wkey)
                if prev_n is None or rank >= prev_n[0]:
                    best_noise[wkey] = (rank, noise_map[wkey])

    if not all_weeks:
        return [], []

    sorted_repos = sorted(all_repos)
    weekly_pr_bugs = []
    for wkey in sorted(all_weeks):
        by_repo = {
            rname: best_cell[(wkey, rname)][1] if (wkey, rname) in best_cell else 0
            for rname in sorted_repos
        }
        weekly_pr_bugs.append({
            "week": wkey,
            "week_label": _iso_week_monday_label(wkey),
            "total": sum(by_repo.values()),
            "by_repo": by_repo,
            "timing_noise_excluded": best_noise[wkey][1] if wkey in best_noise else 0,
        })
    return weekly_pr_bugs, sorted_repos


def _earliest_measured(deduped, extractor_fn):
    """Return (earliest_val, earliest_idx, measured_count) for the first snapshot with a non-None value."""
    earliest_val = None
    earliest_idx = None
    measured_count = 0
    for idx, snap in enumerate(deduped or []):
        val = extractor_fn(snap)
        if val is not None:
            measured_count += 1
            if earliest_idx is None:
                earliest_val = val
                earliest_idx = idx
    return earliest_val, earliest_idx, measured_count


def _trajectory_metric(start_val, now_val, lower_is_better=True, decimals=2):
    s = (round(float(start_val), decimals) + 0.0) if start_val is not None else None
    n = (round(float(now_val), decimals) + 0.0) if now_val is not None else None
    if s is None or n is None:
        return {"start": s, "now": n, "delta": None, "improved": None}
    delta = round(n - s, decimals) + 0.0
    if delta == 0.0:
        improved = None
    else:
        improved = (delta < 0.0) if lower_is_better else (delta > 0.0)
    return {"start": s, "now": n, "delta": delta, "improved": improved}


def _measured_trajectory_metric(deduped, extractor_fn, lower_is_better=True, decimals=2):
    """Build a Start->Now trajectory metric using the earliest measured checkpoint when deduped[0] is unmeasured."""
    if not deduped:
        return _trajectory_metric(None, None, lower_is_better=lower_is_better, decimals=decimals)
    last_idx = len(deduped) - 1
    now_snap = deduped[last_idx]
    now_val = extractor_fn(now_snap)
    earliest_val, earliest_idx, _ = _earliest_measured(deduped, extractor_fn)
    if now_val is None or earliest_idx is None:
        return _trajectory_metric(None, None, lower_is_better=lower_is_better, decimals=decimals)
    if earliest_idx == last_idx:
        metric = _trajectory_metric(None, now_val, lower_is_better=lower_is_better, decimals=decimals)
        metric["baseline_only"] = True
        bdate = format_human_date(now_snap.get("recorded_at"))
        metric["baseline_date"] = bdate or None
        return metric
    metric = _trajectory_metric(earliest_val, now_val, lower_is_better=lower_is_better, decimals=decimals)
    if earliest_idx > 0:
        sdate = format_human_date(deduped[earliest_idx].get("recorded_at"))
        metric["since_date"] = sdate or None
    return metric


def _format_impact_from_metric(metric, status):
    """Build a concrete plain-English before->after impact string without inventing fake numbers."""
    st = str(status or "").strip().lower()
    m = metric if isinstance(metric, dict) else {}
    mname = str(m.get("name") or "").strip().lower()
    pv = m.get("prev")
    cv = m.get("curr")
    if st in ("implemented_pending_data", "awaiting_data") and (cv is None or pv is None):
        return "Awaiting more runs"
    if mname == "skill_on_disk_bytes":
        if cv is not None and safe_int(cv, 0) == 0:
            return "Removed from active skills"
        if pv is not None and cv is not None:
            return f"{fmt_plain_num(safe_float(pv, 0.0) / 1024.0, 1)} KB → {fmt_plain_num(safe_float(cv, 0.0) / 1024.0, 1)} KB"
        return "Awaiting more runs"
    if pv is None or cv is None:
        if st in ("implemented_pending_data", "awaiting_data", "insufficient_baseline"):
            return "Awaiting more runs"
        return "No metric baseline yet"
    if mname in ("errors_per_session", "errors_per_chat", "errors/session"):
        return f"{fmt_plain_num(pv, 2)} → {fmt_plain_num(cv, 2)} errors/chat"
    if mname in ("redirect_rate_per_session", "redirect_per_session", "redirects_per_session", "redirects_per_chat"):
        return f"{fmt_plain_num(pv, 2)} → {fmt_plain_num(cv, 2)} redirects/chat"
    if mname == "forced_pct":
        return f"{fmt_plain_num(pv, 1)}% → {fmt_plain_num(cv, 1)}% manually nudged"
    if mname == "overhead_per_load":
        return f"{fmt_tokens(pv)} → {fmt_tokens(cv)} tokens/load"
    if mname.startswith("review_cat_rate:"):
        return f"{fmt_plain_num(pv, 2)} → {fmt_plain_num(cv, 2)} catches/PR"
    if mname.startswith("review_cat:"):
        return f"{fmt_plain_num(pv, 0)} → {fmt_plain_num(cv, 0)} catches"
    if mname == "review_unanswered_pct":
        return f"{fmt_plain_num(pv, 1)}% → {fmt_plain_num(cv, 1)}% unanswered"
    if mname == "review_timing_noise_rate":
        return f"{fmt_plain_num(pv, 2)} → {fmt_plain_num(cv, 2)} false alarms/PR"
    if mname == "review_timing_noise_p1":
        return f"{fmt_plain_num(pv, 0)} → {fmt_plain_num(cv, 0)} false alarms"
    if mname in ("eval_win_rate", "eval win rate"):
        p_pct = safe_float(pv, 0.0) * (100.0 if safe_float(pv, 0.0) <= 1.0 else 1.0)
        c_pct = safe_float(cv, 0.0) * (100.0 if safe_float(cv, 0.0) <= 1.0 else 1.0)
        return f"{fmt_plain_num(p_pct, 1)}% → {fmt_plain_num(c_pct, 1)}% win rate"
    if mname == "trigger_f1":
        return f"{fmt_plain_num(pv, 2)} → {fmt_plain_num(cv, 2)} trigger F1"
    if mname == "hook_problems_per_session":
        return f"{fmt_plain_num(pv, 2)} → {fmt_plain_num(cv, 2)} hook issues/chat"
    if mname == "post_edit_verified_pct":
        return f"{fmt_plain_num(pv, 0)}% → {fmt_plain_num(cv, 0)}% checks after edit"
    if mname.startswith("chain_sessions:"):
        return f"{fmt_plain_num(pv, 0)} → {fmt_plain_num(cv, 0)} chats improvising chain"
    if mname.startswith("hook_retry_loops:"):
        return f"{fmt_plain_num(pv, 0)} → {fmt_plain_num(cv, 0)} retry loops"
    if mname == "false_green_rate_pct":
        return f"{fmt_plain_num(pv, 0)}% → {fmt_plain_num(cv, 0)}% false-green chats"
    return f"{fmt_plain_num(pv, 2)} → {fmt_plain_num(cv, 2)}"


def _format_changepoint_impact(pre, post, verdict):
    if str(verdict or "").lower() in ("awaiting_data", "insufficient_baseline"):
        return "Awaiting more runs"
    pr = pre if isinstance(pre, dict) else {}
    po = post if isinstance(post, dict) else {}
    for key, mname in (
        ("errors_per_session", "errors_per_session"),
        ("redirects_per_session", "redirects_per_session"),
        ("hook_problems_per_session", "hook_problems_per_session"),
        ("forced_pct", "forced_pct"),
    ):
        if pr.get(key) is not None and po.get(key) is not None:
            return _format_impact_from_metric({"name": mname, "prev": pr[key], "curr": po[key]}, verdict)
    return "Awaiting more runs"


def _build_fixes_timeline(deduped, agg):
    """Collect concrete fixes across checkpoints + current aggregate with honest status pills."""
    by_key = {}  # (source, target_low, rec_or_sha) -> item
    acct_targets = set()
    acct_epochs = {}  # key -> (recorded_epoch_or_None, first_seen_epoch_or_None)

    def _upsert_acct(row, fallback_ts):
        if not isinstance(row, dict):
            return
        st = str(row.get("status") or "").strip().lower()
        if st not in ("implemented_verified", "implemented_ineffective", "implemented_pending_data", "resolved_externally"):
            return
        target = str(row.get("target") or "").strip()
        if not target:
            return
        pill, pill_key = classify_fix_pill(st)
        ts = row.get("recorded_at") or fallback_ts or ""
        rec_ep = ts_to_epoch(ts)
        fs_ep = ts_to_epoch(row.get("first_seen_at"))
        rec_id = str(row.get("rec_id") or target.lower())
        summary = str(row.get("summary") or "").strip()
        action = str(row.get("action") or "modify").strip().lower()
        if not summary:
            verb = {"remove": "Removed", "create": "Created", "add_rule": "Updated rule for"}.get(action, "Updated")
            summary = f"{verb} {target}"
        impact = _format_impact_from_metric(row.get("metric"), st)
        key = ("acct", target.lower(), rec_id)
        acct_targets.add(target.lower())
        acct_epochs[key] = (rec_ep, fs_ep)
        by_key[key] = {
            "target": target,
            "title": summary,
            "date": format_human_date(ts) or "Recent",
            "recorded_at": str(ts or ""),
            "epoch": rec_ep or 0.0,
            "impact": impact,
            "status_raw": st,
            "status_pill": pill,
            "status_key": pill_key,
            "source": "accountability",
        }

    # Chronologically process checkpoints so later verified outcomes upgrade earlier pending rows
    for snap in deduped:
        snap_ts = snap.get("recorded_at") or ""
        for row in snap.get("accountability_summary") or []:
            _upsert_acct(row, snap_ts)

    diff = agg.get("diff_from_prev") if isinstance(agg.get("diff_from_prev"), dict) else {}
    curr_ts = (deduped[-1].get("recorded_at") if deduped else "") or (agg.get("meta") or {}).get("to") or ""
    for row in diff.get("accountability") or []:
        _upsert_acct(row, curr_ts)

    def _upsert_cp(entry, source_ts=None):
        if not isinstance(entry, dict):
            return
        target = str(entry.get("target") or "").strip()
        if not target:
            return
        verdict = str(entry.get("verdict") or "").strip().lower()
        if not verdict:
            return
        pill, pill_key = classify_fix_pill(verdict)
        tlow = target.lower()
        if tlow in acct_targets:
            # Only upgrade an existing accountability entry if it is still implemented_pending_data,
            # the changepoint verdict is decisive, and the changepoint is not older than the pending fix.
            if pill_key in ("helped", "attention"):
                cp_ep = ts_to_epoch(entry.get("edited_at"))
                src_ep = ts_to_epoch(source_ts)
                for k, existing in list(by_key.items()):
                    if k[0] == "acct" and k[1] == tlow and existing.get("status_raw") == "implemented_pending_data":
                        rec_ep, fs_ep = acct_epochs.get(k, (None, None))
                        ref_ep = fs_ep if fs_ep is not None else rec_ep
                        if cp_ep is not None and ref_ep is not None and cp_ep < ref_ep:
                            continue
                        if src_ep is not None and rec_ep is not None and src_ep < rec_ep:
                            continue
                        ts = entry.get("edited_at") or existing.get("recorded_at") or curr_ts
                        existing["status_raw"] = verdict
                        existing["status_pill"] = pill
                        existing["status_key"] = pill_key
                        existing["impact"] = _format_changepoint_impact(entry.get("pre"), entry.get("post"), verdict)
                        existing["date"] = format_human_date(ts) or existing["date"]
                        existing["epoch"] = max(existing.get("epoch") or 0.0, ts_to_epoch(ts) or 0.0)
            return
        ts = entry.get("edited_at") or curr_ts
        sha = str(entry.get("edited_sha") or "").strip()
        kind = str(entry.get("kind") or "skill")
        title = f"Updated {target} hooks" if kind == "hooks" else f"Updated {target}"
        impact = _format_changepoint_impact(entry.get("pre"), entry.get("post"), verdict)
        key = ("cp", tlow, sha or tlow)
        by_key[key] = {
            "target": target,
            "title": title,
            "date": format_human_date(ts) or "Recent",
            "recorded_at": str(ts or ""),
            "epoch": ts_to_epoch(ts) or 0.0,
            "impact": impact,
            "status_raw": verdict,
            "status_pill": pill,
            "status_key": pill_key,
            "source": "changepoint",
        }

    for snap in deduped:
        snap_ts = snap.get("recorded_at") or ""
        for entry in snap.get("changepoints_summary") or []:
            _upsert_cp(entry, source_ts=snap_ts)

    cp_obj = agg.get("changepoints") if isinstance(agg.get("changepoints"), dict) else {}
    for sk, entry in sorted((cp_obj.get("skills") or {}).items()):
        if isinstance(entry, dict) and (entry.get("edited_at") or entry.get("edited_sha")):
            _upsert_cp({"kind": "skill", "target": sk, **entry}, source_ts=curr_ts)
    hcp = cp_obj.get("hooks") if isinstance(cp_obj.get("hooks"), dict) else None
    if hcp and (hcp.get("edited_at") or hcp.get("edited_sha")):
        _upsert_cp({"kind": "hooks", "target": "hooks/", **hcp}, source_ts=curr_ts)

    items = list(by_key.values())
    items.sort(key=lambda x: (-float(x.get("epoch") or 0.0), str(x.get("target") or "").lower()))
    return items


def _build_weekly_buckets(deduped):
    """Group checkpoints into chronological weekly buckets (or per-checkpoint points if all in 1 ISO week)."""
    if not deduped:
        return [], [], [], "checkpoint", None

    week_pairs = [_iso_week_key(s.get("recorded_at")) for s in deduped]
    distinct_weeks = {wk for wk, _ in week_pairs if wk}
    use_weekly = len(distinct_weeks) >= 2
    granularity = "week" if use_weekly else "checkpoint"

    grouped = []
    if use_weekly:
        by_week = {}
        counts_per_week = {}
        first_idx = {}
        for idx, (snap, (wk, mon_lbl)) in enumerate(zip(deduped, week_pairs)):
            if wk:
                wkey = wk
                fallback_lbl = mon_lbl or f"Run {idx + 1}"
            else:
                wkey = f"run-{idx + 1:04d}"
                fallback_lbl = f"Run {idx + 1}"
            counts_per_week[wkey] = counts_per_week.get(wkey, 0) + 1
            if wkey not in first_idx:
                first_idx[wkey] = idx
            by_week[wkey] = (snap, fallback_lbl)
        ordered_keys = sorted(
            by_week.keys(),
            key=lambda k: (0, first_idx[k], k) if k.startswith("run-") else (1, 0, k),
        )
        for wkey in ordered_keys:
            snap, fallback_lbl = by_week[wkey]
            short_d = _short_date(snap.get("recorded_at"))
            lbl = short_d if (counts_per_week.get(wkey, 0) == 1 and short_d) else fallback_lbl
            grouped.append((wkey, lbl, snap))
    else:
        seen_labels = {}
        for idx, snap in enumerate(deduped):
            wk, _ = week_pairs[idx]
            base_lbl = _short_date(snap.get("recorded_at")) or f"Run {idx + 1}"
            seen_labels[base_lbl] = seen_labels.get(base_lbl, 0) + 1
            lbl = base_lbl if seen_labels[base_lbl] == 1 else f"{base_lbl} ({seen_labels[base_lbl]})"
            grouped.append((wk or f"run-{idx + 1}", lbl, snap))

    weekly_mistakes = []
    for wkey, lbl, snap in grouped:
        epc = _snap_errors_per_chat(snap)
        rpc = _snap_redirects_per_chat(snap)
        sess = _snap_sessions(snap)
        weekly_mistakes.append({
            "week": wkey,
            "week_label": lbl,
            "recorded_at": snap.get("recorded_at") or "",
            "errors_per_chat": epc,
            "redirects_per_chat": rpc,
            "sessions": sess,
        })

    # Prefer true per-PR event-week buckets when snapshots persist weekly_serious_by_repo
    event_weekly, event_repos = _build_weekly_pr_bugs_from_events(deduped)
    if event_weekly:
        return weekly_mistakes, event_weekly, event_repos, granularity, "event_week"

    # Fallback: older/synthetic snapshots that only carry rolling snapshot-window totals
    weekly_pr_bugs = []
    has_any_pr_data = False
    all_repos = set()
    for wkey, lbl, snap in grouped:
        by_repo, prs_rev, timing_excl = _snap_serious_pr_bugs(snap)
        if by_repo is not None:
            has_any_pr_data = True
            for rname in by_repo:
                all_repos.add(rname)
            weekly_pr_bugs.append({
                "week": wkey,
                "week_label": lbl,
                "recorded_at": snap.get("recorded_at") or "",
                "total": sum(by_repo.values()),
                "by_repo": dict(by_repo),
                "prs_reviewed": prs_rev,
                "timing_noise_excluded": timing_excl,
            })

    if not has_any_pr_data:
        return weekly_mistakes, [], [], granularity, None

    sorted_repos = sorted(all_repos)
    for bucket in weekly_pr_bugs:
        for rname in sorted_repos:
            bucket["by_repo"].setdefault(rname, 0)
        bucket["total"] = sum(bucket["by_repo"].values())
    return weekly_mistakes, weekly_pr_bugs, sorted_repos, granularity, "snapshot_window"


def build_delta_strip(agg, prev_snap=None):
    """Build plain-English 'What Changed Since Your Last Run' payload from aggregate + prior snapshot."""
    agg = agg if isinstance(agg, dict) else {}
    meta = agg.get("meta") if isinstance(agg.get("meta"), dict) else {}
    diff = agg.get("diff_from_prev") if isinstance(agg.get("diff_from_prev"), dict) else None
    has_diff = bool(diff and diff.get("prev_snapshot_id"))
    if not has_diff and not isinstance(prev_snap, dict):
        return None

    unchanged = bool(
        (diff.get("unchanged_since_prev") if has_diff else False)
        or (meta.get("unchanged_since_prev") is True and (has_diff or isinstance(prev_snap, dict)))
    )
    prev_recorded = (
        (diff.get("prev_recorded_at") if has_diff else None)
        or (prev_snap.get("recorded_at") if isinstance(prev_snap, dict) else None)
    )
    prev_date = format_human_date(prev_recorded)

    if unchanged:
        return {
            "unchanged": True,
            "is_net_window_delta": True,
            "prev_date": prev_date,
            "new_chats": 0,
            "prev_chats": None,
            "curr_chats": None,
            "new_pr_catches": 0,
            "prev_pr_catches": None,
            "curr_pr_catches": None,
            "verified_fixes": 0,
            "error_movement": None,
            "score_movement": None,
        }

    kd = (diff.get("kpi_deltas") or {}) if has_diff else {}

    # 1. Net window change in chats (exact integer delta in top_level_sessions across rolling windows)
    new_chats = None
    prev_chats = None
    curr_chats = None
    ts_kd = kd.get("top_level_sessions") if isinstance(kd.get("top_level_sessions"), dict) else {}
    if ts_kd.get("prev") is not None and ts_kd.get("curr") is not None:
        prev_chats = safe_int(ts_kd["prev"], 0)
        curr_chats = safe_int(ts_kd["curr"], 0)
        new_chats = curr_chats - prev_chats
    elif isinstance(prev_snap, dict) and isinstance(prev_snap.get("kpis"), dict):
        prev_chats = _snap_sessions(prev_snap)
        curr_chats = safe_int(meta.get("top_level_sessions"), safe_int(meta.get("total_sessions"), 0))
        new_chats = curr_chats - prev_chats

    # 2. New serious P0/P1 PR catches (strictly excluding CI-timing noise and P2/P3)
    new_pr_catches = None
    prev_pr_catches = None
    curr_pr_catches = None
    sp_kd = kd.get("serious_pr_bugs") if isinstance(kd.get("serious_pr_bugs"), dict) else {}
    if sp_kd.get("prev") is not None and sp_kd.get("curr") is not None:
        prev_pr_catches = safe_int(sp_kd["prev"], 0)
        curr_pr_catches = safe_int(sp_kd["curr"], 0)
        new_pr_catches = curr_pr_catches - prev_pr_catches
    else:
        rev_obj = agg.get("review_escapes") if isinstance(agg.get("review_escapes"), dict) else None
        curr_has_rev = bool(rev_obj and safe_int(rev_obj.get("prs_reviewed"), 0) > 0)
        prev_by_repo, _prev_prs, _ = _snap_serious_pr_bugs(prev_snap) if isinstance(prev_snap, dict) else (None, 0, 0)
        if curr_has_rev and isinstance(prev_by_repo, dict):
            curr_pr_catches = max(0, safe_int(rev_obj.get("real_p0"), 0) + safe_int(rev_obj.get("real_p1"), 0))
            prev_pr_catches = sum(prev_by_repo.values())
            new_pr_catches = curr_pr_catches - prev_pr_catches

    # 3. Verified fixes (strictly implemented_verified count)
    verified_fixes = 0
    if has_diff:
        acct_rows = diff.get("accountability")
        if isinstance(acct_rows, list) and acct_rows:
            verified_fixes = sum(
                1 for r in acct_rows if isinstance(r, dict) and r.get("status") == "implemented_verified"
            )
        else:
            verified_fixes = safe_int((diff.get("accountability_counts") or {}).get("implemented_verified"), 0)

    # 4. Errors per chat movement
    error_movement = None
    epc_kd = kd.get("errors_per_chat") if isinstance(kd.get("errors_per_chat"), dict) else {}
    if epc_kd.get("prev") is None or epc_kd.get("curr") is None:
        epc_kd = kd.get("errors_per_session") if isinstance(kd.get("errors_per_session"), dict) else {}
    if epc_kd.get("prev") is not None and epc_kd.get("curr") is not None:
        pv = round(safe_float(epc_kd["prev"], 0.0), 2) + 0.0
        cv = round(safe_float(epc_kd["curr"], 0.0), 2) + 0.0
        dv = round(cv - pv, 2) + 0.0
        error_movement = {
            "prev": pv,
            "curr": cv,
            "delta": dv,
            "improved": (dv < 0.0) if dv != 0.0 else None,
        }
    elif isinstance(prev_snap, dict):
        pv = _snap_errors_per_chat(prev_snap)
        by_h = agg.get("by_harness") if isinstance(agg.get("by_harness"), dict) else {}
        tot_errs = sum(safe_int(v.get("errors"), 0) for v in by_h.values() if isinstance(v, dict))
        top_s = safe_int(meta.get("top_level_sessions"), 0)
        cv = (round(tot_errs / float(top_s), 2) + 0.0) if top_s > 0 else None
        if pv is not None and cv is not None:
            dv = round(cv - pv, 2) + 0.0
            error_movement = {
                "prev": pv,
                "curr": cv,
                "delta": dv,
                "improved": (dv < 0.0) if dv != 0.0 else None,
            }

    # 5. Overall health / radar score movement (0-100 scale, ONLY when both exist)
    score_movement = None
    rd = (diff.get("radar_diff") or {}) if has_diff else {}
    mp = rd.get("mean_score_prev") if rd.get("mean_score_prev") is not None else rd.get("area_prev")
    mc = rd.get("mean_score_curr") if rd.get("mean_score_curr") is not None else rd.get("area_curr")
    if mp is not None and mc is not None:
        pv = round(safe_float(mp, 0.0) * 100.0, 1) + 0.0
        cv = round(safe_float(mc, 0.0) * 100.0, 1) + 0.0
        dv = round(cv - pv, 1) + 0.0
        score_movement = {
            "prev": pv,
            "curr": cv,
            "delta": dv,
            "improved": (dv > 0.0) if dv != 0.0 else None,
        }

    return {
        "unchanged": False,
        "is_net_window_delta": True,
        "prev_date": prev_date,
        "new_chats": new_chats,
        "prev_chats": prev_chats,
        "curr_chats": curr_chats,
        "new_pr_catches": new_pr_catches,
        "prev_pr_catches": prev_pr_catches,
        "curr_pr_catches": curr_pr_catches,
        "verified_fixes": verified_fixes,
        "error_movement": error_movement,
        "score_movement": score_movement,
    }


def build_history_model(agg, reports_dir=None, snapshots=None, current_snap=None):
    """Build the complete v3 History & Progress + Delta Strip model.

    When ``snapshots`` is explicitly provided, uses that list (filtered to matching scope_key if
    agg carries one). Otherwise, loads persisted snapshots from ``reports_dir`` when provided.
    Never touches default host directories when both ``snapshots`` and ``reports_dir`` are None.
    """
    agg = agg if isinstance(agg, dict) else {}
    meta = agg.get("meta") if isinstance(agg.get("meta"), dict) else {}
    scope_key = str((meta.get("scope") or {}).get("scope_key") or "").strip()

    if snapshots is not None:
        loaded = []
        for s in snapshots:
            if not isinstance(s, dict) or not isinstance(s.get("kpis"), dict):
                continue
            s_key = str((s.get("scope") or {}).get("scope_key") or "").strip()
            if scope_key and s_key and s_key != scope_key:
                continue
            if scope_key and not s_key:
                continue
            loaded.append(s)
        loaded.sort(key=lambda s: (ts_to_epoch(s.get("recorded_at")) or 0.0, str(s.get("snapshot_id") or "")))
    elif reports_dir:
        loaded = load_scope_snapshots(reports_dir=reports_dir, scope_key=scope_key)
    else:
        loaded = []

    raw_chain = list(loaded)
    if isinstance(current_snap, dict) and isinstance(current_snap.get("kpis"), dict):
        # Append unsaved live snapshot unless an equivalent snapshot with the same ID is already persisted
        curr_sid = str(current_snap.get("snapshot_id") or "")
        already_persisted = bool(
            curr_sid
            and any(
                str(s.get("snapshot_id") or "") == curr_sid and _snapshots_are_equivalent(s, current_snap)
                for s in loaded
            )
        )
        if not already_persisted:
            live_copy = dict(current_snap)
            live_copy["_live_current"] = True
            raw_chain.append(live_copy)

    deduped, collapsed_noop_runs = deduplicate_snapshots(raw_chain)

    # Identify immediate prior snapshot for Delta Strip enrichment
    if deduped and meta.get("unchanged_since_prev") is True:
        prev_snap = deduped[-1]
    elif len(deduped) >= 2:
        prev_snap = deduped[-2]
    else:
        prev_snap = None
    delta_strip = build_delta_strip(agg, prev_snap=prev_snap)

    if len(deduped) < 2:
        return {
            "has_history": False,
            "checkpoints": len(deduped),
            "collapsed_noop_runs": collapsed_noop_runs,
            "delta_strip": delta_strip,
            "trajectory": None,
            "weekly_mistakes": [],
            "weekly_pr_bugs": [],
            "pr_bug_repos": [],
            "pr_bugs_mode": None,
            "bucket_granularity": "checkpoint",
            "fixes_timeline": [],
        }

    start_snap = deduped[0]
    now_snap = deduped[-1]

    fixes_timeline = _build_fixes_timeline(deduped, agg)
    fixes_verified = sum(1 for f in fixes_timeline if f.get("status_pill") == "Helped")

    trajectory = {
        "tracking_since": format_human_date(start_snap.get("recorded_at")) or "Start",
        "latest_date": format_human_date(now_snap.get("recorded_at")) or "Now",
        "checkpoints": len(deduped),
        "errors_per_chat": _measured_trajectory_metric(
            deduped, _snap_errors_per_chat, lower_is_better=True, decimals=2
        ),
        "redirects_per_chat": _measured_trajectory_metric(
            deduped, _snap_redirects_per_chat, lower_is_better=True, decimals=2
        ),
        "clean_prs_pct": _measured_trajectory_metric(
            deduped, _snap_clean_prs_pct, lower_is_better=False, decimals=1
        ),
        "skills_self_loaded_pct": _measured_trajectory_metric(
            deduped, _snap_skills_self_loaded_pct, lower_is_better=False, decimals=1
        ),
        "fixes_verified": fixes_verified,
    }

    weekly_mistakes, weekly_pr_bugs, pr_bug_repos, bucket_granularity, pr_bugs_mode = _build_weekly_buckets(deduped)

    return {
        "has_history": True,
        "checkpoints": len(deduped),
        "collapsed_noop_runs": collapsed_noop_runs,
        "delta_strip": delta_strip,
        "trajectory": trajectory,
        "weekly_mistakes": weekly_mistakes,
        "weekly_pr_bugs": weekly_pr_bugs,
        "pr_bug_repos": pr_bug_repos,
        "pr_bugs_mode": pr_bugs_mode,
        "bucket_granularity": bucket_granularity,
        "fixes_timeline": fixes_timeline,
    }
