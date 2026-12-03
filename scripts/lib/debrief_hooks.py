#!/usr/bin/env python3
"""Hook telemetry aggregation for the /debrief v2 pipeline.

Moved out of ``debrief_aggregate.py`` to keep that module under the 500-line
limit. Joins hook ``skill-load`` windows with mined skill loads and folds
per-skill attributed cost fields (issue #80) into each skill-table row.
"""
import json
import os
import re
import subprocess
from collections import Counter, defaultdict
from concurrent.futures import ThreadPoolExecutor

from debrief_common import (  # noqa: E402
    canon_skill,
    is_fixture_session,
    load_json_lines,
    safe_int,
    safe_key,
    ts_to_epoch,
)
from debrief_meta_index import (  # noqa: E402
    get_git_cache,
    open_meta_index,
    put_git_cache,
    resolve_git_identity,
)
from debrief_repos import (  # noqa: E402
    _redact_home_path,
    resolve_git_repo,
    resolve_github_slug,
)


def _iter_hook_log_paths(log_paths):
    """Yield rotated (``.1``) then current log files for each path, deduplicated."""
    seen_files = set()
    for p in log_paths or ():
        if not p:
            continue
        candidates = (p,) if str(p).endswith(".1") else (f"{p}.1", p)
        for fp in candidates:
            if not os.path.isfile(fp):
                continue
            real = os.path.realpath(fp)
            if real in seen_files:
                continue
            seen_files.add(real)
            yield fp


def _read_hook_events(log_paths, since_str):
    events = []
    dropped = 0
    prior_files_seen = set()
    for fp in _iter_hook_log_paths(log_paths):
        current_file_keys = set()
        for ev in load_json_lines(fp):
            ts = str(ev.get("ts") or "")
            if since_str and ts < since_str:
                continue
            sid = str(ev.get("session") or "").strip()
            if not sid:
                continue
            harness = str(ev.get("harness") or "").strip().lower()
            etype = str(ev.get("type") or "")
            det = ev.get("detail") if isinstance(ev.get("detail"), dict) else {}
            rec_key = (
                ts,
                harness,
                sid,
                etype,
                json.dumps(det, sort_keys=True, separators=(",", ":")),
            )
            if rec_key in prior_files_seen:
                continue
            current_file_keys.add(rec_key)
            if is_fixture_session(sid):
                dropped += 1
                continue
            events.append(ev)
        prior_files_seen.update(current_file_keys)
    return events, dropped


def _session_key(ev):
    """Per-session hook state key: ``(harness, full_sid)``."""
    return (
        str(ev.get("harness") or "").strip().lower(),
        str(ev.get("session") or "").strip(),
    )


def _was_forced_before(nudge_events, load_ep, load_idx):
    """True iff a matching nudge-block occurred before the load (or earlier in the same second)."""
    for nudge_ep, nudge_idx in nudge_events:
        if nudge_ep is not None and load_ep is not None:
            if nudge_ep < load_ep or (nudge_ep == load_ep and nudge_idx < load_idx):
                return True
        elif nudge_idx < load_idx:
            return True
    return False


def _aggregate_hooks(
    hook_events,
    mined_skills,
    skill_costs_by_skill=None,
    metas=None,
    main_loads=None,
    subagent_loads=None,
):
    """Join hook loads with mined loads; each row also carries cost fields.

    ``mined_skills`` maps canonical skill to mined load count (Counter or
    dict). ``main_loads`` and ``subagent_loads`` partition ``mined_skills``
    across top-level vs child/subagent sessions (defaulting to all main when
    omitted). ``skill_costs_by_skill`` maps canonical skill to its
    ``attribute_skill_costs`` per-skill row (attributed_tokens_in/out/total,
    attributed_errors, token_bearing_sessions); skills absent from it report
    zeros. ``metas`` (session metas) feeds ``hooks_summary["agy"]``. Returns
    ``(skill_table, hooks_summary)``.
    """
    hook_loads = Counter()
    hook_forced = Counter()
    nudge_blocked = Counter()
    model_failures = Counter()
    sessions = defaultdict(
        lambda: {
            "skills": set(),
            "blocked_events": defaultdict(list),
            "generic_blocked_events": [],
            "goal": False,
            "progressed": False,
            "outcome": None,
        }
    )
    goal_done = goal_released = goal_blocked_watcher = 0

    for idx, ev in enumerate(hook_events):
        skey = _session_key(ev)
        etype = str(ev.get("type") or "")
        det = ev.get("detail") if isinstance(ev.get("detail"), dict) else {}
        st = sessions[skey]
        if etype == "nudge-block":
            ep = ts_to_epoch(ev.get("ts"))
            skills = [c for sk in (det.get("skills") or []) for c in (canon_skill(sk),) if c]
            if skills:
                for c in skills:
                    st["blocked_events"][c].append((ep, idx))
                    nudge_blocked[c] += 1
            else:
                st["generic_blocked_events"].append((ep, idx))
        elif etype == "goal-continued":
            st["goal"] = True
            if safe_int(det.get("progress"), 0) > 0:
                st["progressed"] = True
        elif etype == "goal-done":
            st["goal"] = True
            st["outcome"] = "done"
            goal_done += 1
        elif etype == "goal-released":
            st["goal"] = True
            st["outcome"] = "released"
            goal_released += 1
        elif etype == "goal-blocked-watcher":
            st["goal"] = True
            goal_blocked_watcher += 1
        elif etype == "model-failure":
            cat = str(det.get("category") or "unknown")
            model_failures[cat] += 1

    for idx, ev in enumerate(hook_events):
        if ev.get("type") == "skill-load":
            skey = _session_key(ev)
            det = ev.get("detail") if isinstance(ev.get("detail"), dict) else {}
            sk = canon_skill(det.get("skill") or "")
            if sk:
                hook_loads[sk] += 1
                st = sessions[skey]
                st["skills"].add(sk)
                load_ep = ts_to_epoch(ev.get("ts"))
                candidates = st["blocked_events"].get(sk, ())
                if _was_forced_before(candidates, load_ep, idx) or _was_forced_before(
                    st["generic_blocked_events"], load_ep, idx
                ):
                    hook_forced[sk] += 1

    if isinstance(mined_skills, Counter):
        mined_counts = mined_skills
    else:
        mined_counts = Counter(dict(mined_skills or {}))
    if main_loads is None and subagent_loads is None:
        main_counts = mined_counts
        sub_counts = Counter()
    else:
        main_counts = main_loads if isinstance(main_loads, Counter) else Counter(dict(main_loads or {}))
        sub_counts = subagent_loads if isinstance(subagent_loads, Counter) else Counter(dict(subagent_loads or {}))
    costs = skill_costs_by_skill or {}
    all_sk = sorted(set(hook_loads) | set(mined_counts),
                    key=lambda s: (-(mined_counts[s] + hook_loads[s]), s))
    active_skills = [s for s in all_sk if (mined_counts[s] + hook_loads[s]) > 0]
    skill_table = []
    for s in all_sk[:25]:
        goal_s = [st for st in sessions.values() if s in st["skills"] and st["goal"]]
        no_prog = sum(1 for st in goal_s if not st["progressed"] and st["outcome"] != "done")
        cost = costs.get(s) or {}
        skill_table.append({
            "skill": s,
            "hook_loads": hook_loads[s],
            "forced": hook_forced[s],
            "forced_pct": round(100 * hook_forced[s] / hook_loads[s]) if hook_loads[s] else None,
            "mined_loads": mined_counts[s],
            "main_loads": main_counts[s],
            "subagent_loads": sub_counts[s],
            "goal_sessions": len(goal_s),
            "no_progress_share_pct": round(100 * no_prog / len(goal_s)) if goal_s else None,
            "attributed_tokens_in": cost.get("attributed_tokens_in", 0.0),
            "attributed_tokens_out": cost.get("attributed_tokens_out", 0.0),
            "attributed_tokens_total": cost.get("attributed_tokens_total", 0.0),
            "attributed_cache_read": cost.get("attributed_cache_read", 0.0),
            "attributed_cache_write": cost.get("attributed_cache_write", 0.0),
            "attributed_errors": cost.get("attributed_errors", 0.0),
            "error_rate_per_session": cost.get("error_rate_per_session", 0.0),
            "median_errors_per_session": cost.get("median_errors_per_session", 0.0),
            "affected_error_sessions": cost.get("affected_error_sessions", 0),
            "max_session_error_share_pct": cost.get("max_session_error_share_pct", 0.0),
            "token_bearing_sessions": cost.get("token_bearing_sessions", 0),
            "median_gap_s": cost.get("median_gap_s"),
            "median_duration_min": cost.get("median_duration_min"),
            "estimated_context_tax_tokens": cost.get("estimated_context_tax_tokens", 0.0),
        })

    by_h = by_harness_hook_joins(metas or {}, hook_events)
    hooks_summary = {
        "events": len(hook_events),
        "sessions": len(sessions),
        "active_skills": active_skills,
        "goal_done": goal_done,
        "goal_released": goal_released,
        "goal_blocked_watcher": goal_blocked_watcher,
        "nudge_blocked": dict(nudge_blocked.most_common(12)),
        "model_failures": dict(model_failures.most_common(12)),
        "agy": by_h.get("agy") or agy_hook_join(metas or {}, hook_events),
        "by_harness": by_h,
    }
    return skill_table, hooks_summary


_HARNESS_LABELS = {
    "agy": "Antigravity (agy)",
    "claude": "Claude Code (claude)",
    "codex": "Codex (codex)",
    "cursor": "Cursor (cursor)",
    "muse": "Muse (muse)",
    "opencode": "OpenCode (opencode)",
    "pi": "Pi (pi)",
}


def _hook_sid_key(sid, max_len=64):
    return re.sub(r"[^A-Za-z0-9._-]", "-", str(sid or ""))[:max_len]


def harness_hook_join(metas, hook_events, harness):
    """Join hook telemetry events to mined sessions for a single harness."""
    h = str(harness or "").strip().lower()
    if not h:
        return {"sessions": 0, "hook_events": 0, "sessions_with_hook_events": 0}
    sess_ids = {
        k
        for m in (metas or {}).values()
        if isinstance(m, dict) and str(m.get("harness") or "").strip().lower() == h
        for k in (_hook_sid_key(m.get("id")),)
        if k
    }
    prefix12 = defaultdict(set)
    for sid in sess_ids:
        if len(sid) >= 12:
            prefix12[sid[:12]].add(sid)
    h_events = []
    for ev in hook_events or []:
        if not isinstance(ev, dict):
            continue
        raw_h = str(ev.get("harness") or "").strip().lower()
        ev_h = raw_h or ("claude" if h == "claude" else "")
        if ev_h == h:
            h_events.append(ev)
    joined = set()
    for e in h_events:
        ev_sid = _hook_sid_key(e.get("session"))
        if not ev_sid:
            continue
        if ev_sid in sess_ids:
            joined.add(ev_sid)
        elif len(ev_sid) == 12 and len(prefix12.get(ev_sid, ())) == 1:
            joined.update(prefix12[ev_sid])
    return {
        "sessions": len(sess_ids),
        "hook_events": len(h_events),
        "sessions_with_hook_events": len(joined),
    }


def by_harness_hook_joins(metas, hook_events):
    """Compute per-harness hook-to-session join stats for all observed harnesses."""
    seen = set()
    for m in (metas or {}).values():
        if isinstance(m, dict):
            h = str(m.get("harness") or "").strip().lower()
            if h:
                seen.add(h)
    for ev in hook_events or []:
        if isinstance(ev, dict):
            h = str(ev.get("harness") or "").strip().lower()
            if h:
                seen.add(h)
    return {h: harness_hook_join(metas, hook_events, h) for h in sorted(seen)}


def agy_hook_join(metas, hook_events):
    """Join agy hook events to mined agy sessions.

    Matches sanitized full session IDs (up to 64 characters) with unambiguous
    12-character prefix fallback for legacy hook telemetry logs.
    """
    return harness_hook_join(metas, hook_events, "agy")


def agy_hook_caveats(join):
    """``not_tracked`` line when agy sessions exist but no agy hook event does."""
    if not isinstance(join, dict) or not join.get("sessions") or join.get("hook_events"):
        return []
    return [
        "Antigravity (agy) hook telemetry is absent from this window (agy hooks are opt-in: "
        "debrief install --harness agy --with-hooks, or ./install.sh --harness agy --with-hooks); "
        "agy skill loads come from transcript mining."
    ]


def harness_hook_caveats(by_harness_or_summary):
    """``not_tracked`` caveats for every harness with mined sessions but zero hook events."""
    if not isinstance(by_harness_or_summary, dict):
        return []
    if isinstance(by_harness_or_summary.get("by_harness"), dict):
        joins = by_harness_or_summary["by_harness"]
    elif "sessions" in by_harness_or_summary and "hook_events" in by_harness_or_summary:
        joins = {"agy": by_harness_or_summary}
    else:
        joins = by_harness_or_summary
    caveats = []
    for h in sorted(joins):
        join = joins.get(h)
        if not isinstance(join, dict):
            continue
        if not safe_int(join.get("sessions"), 0) or safe_int(join.get("hook_events"), 0):
            continue
        if h == "agy":
            caveats.extend(agy_hook_caveats(join))
            continue
        label = _HARNESS_LABELS.get(h, h)
        caveats.append(
            f"{label} hook telemetry is absent from this window ({h} hooks are opt-in: "
            f"debrief install --harness {h} --with-hooks, or ./install.sh --harness {h} --with-hooks); "
            f"{h} skill loads come from transcript mining."
        )
    return caveats


PAPERCUT_SKILL_RE = re.compile(r"^\s*skill\s*:\s*[`'\"]?([A-Za-z0-9_.:-]+)", re.IGNORECASE | re.MULTILINE)


def papercut_stats(path):
    """Per-skill papercut filed, open, and fixed counts from one or more snapshot files.

    Accepts a single JSON file path or a list/tuple of paths. Each snapshot is
    JSON exported out of band (or cached by ``debrief sync-github``), either a
    bare array or ``{"issues": [...]}``. Offline only: no network calls.
    """
    if not path:
        return None
    paths = [p for p in path if p] if isinstance(path, (list, tuple)) else [path]
    if not paths:
        return None
    per_skill = {}
    unmatched = 0
    seen_ids = set()
    repos_seen = set()
    for p in paths:
        try:
            with open(p, encoding="utf-8") as fh:
                raw = json.load(fh)
        except (OSError, ValueError) as exc:
            raise SystemExit(f"aggregate: cannot read --papercuts snapshot {p!r}: {exc}")
        if isinstance(raw, dict):
            if str(raw.get("repo") or "").strip():
                repos_seen.add(str(raw["repo"]).strip())
            for key in ("issues", "papercuts"):
                if isinstance(raw.get(key), list):
                    raw = raw[key]
                    break
        if not isinstance(raw, list):
            raise SystemExit(f"aggregate: --papercuts snapshot {p!r} must be a JSON array or {{\"issues\": [...]}}")
        for rec in raw:
            if not isinstance(rec, dict):
                unmatched += 1
                continue
            num = rec.get("number")
            dedup_key = (p, num) if num is not None else None
            if dedup_key and dedup_key in seen_ids:
                continue
            if dedup_key:
                seen_ids.add(dedup_key)
            pre_skill = str(rec.get("skill") or "").strip()
            if pre_skill:
                skill = canon_skill(pre_skill.rstrip("."))
            else:
                match = PAPERCUT_SKILL_RE.search(str(rec.get("body") or ""))
                # Sentence-final periods are prose, not part of the name ("skill: debrief." joins debrief).
                skill = canon_skill(match.group(1).rstrip(".")) if match else ""
            if not skill:
                unmatched += 1
                continue
            entry = per_skill.setdefault(skill, {"filed": 0, "open": 0, "fixed": 0})
            entry["filed"] += 1
            state = str(rec.get("state") or "").upper()
            reason = str(rec.get("stateReason") or "").upper()
            if state == "OPEN":
                entry["open"] += 1
            elif state == "CLOSED" and reason != "NOT_PLANNED":
                entry["fixed"] += 1
    return {
        "snapshot": paths[0] if len(paths) == 1 else paths,
        "repos": sorted(repos_seen),
        "total_filed": sum(e["filed"] for e in per_skill.values()),
        "total_open": sum(e["open"] for e in per_skill.values()),
        "total_fixed": sum(e["fixed"] for e in per_skill.values()),
        "unmatched_without_skill": unmatched,
        "per_skill": dict(sorted(per_skill.items())),
    }


_GIT_STATS_KEYS = ("commits", "merges", "reverts", "files", "added", "deleted")


def _git_stats_scope(since_str):
    w = ""
    if since_str:
        w = since_str + "T00:00:00Z" if re.fullmatch(r"\d{4}-\d{2}-\d{2}", since_str) else str(since_str)
    cacheable = (not w) or bool(re.match(r"^\d{4}-\d{2}-\d{2}", w))
    scope_key = f"since={w}" if cacheable else ""
    return w, cacheable, scope_key


def _parse_git_stats_cache(cached):
    if not isinstance(cached, dict) or not all(k in cached for k in _GIT_STATS_KEYS):
        return None
    try:
        return {k: int(cached[k]) for k in _GIT_STATS_KEYS}
    except (TypeError, ValueError):
        return None


def _repo_meta_from_identity(common_dir, toplevel, fallback_path):
    """Derive repo name / canonical_id / github_slug from already-resolved git identity."""
    if not common_dir:
        return None
    is_standard = os.path.basename(common_dir) == ".git"
    if is_standard:
        main_root = os.path.dirname(common_dir)
        canonical_root = main_root if os.path.isdir(main_root) else (toplevel or fallback_path)
        short_name = os.path.basename(canonical_root.rstrip(os.sep)) or canonical_root
    else:
        canonical_root = toplevel or common_dir
        base_common = os.path.basename(common_dir.rstrip(os.sep))
        if base_common.endswith(".git") and len(base_common) > 4:
            short_name = base_common[:-4]
        elif base_common == ".bare":
            short_name = os.path.basename(os.path.dirname(common_dir).rstrip(os.sep)) or base_common
        else:
            short_name = base_common or os.path.basename(canonical_root.rstrip(os.sep))
    slug = resolve_github_slug(canonical_root)
    if slug:
        short_name = slug.split("/")[-1]
        canon_id = slug
    elif is_standard:
        canon_id = _redact_home_path(canonical_root)
    else:
        canon_id = _redact_home_path(common_dir)
    return {
        "path": canonical_root,
        "common_dir": common_dir,
        "name": short_name,
        "github_slug": slug,
        "canonical_id": canon_id,
    }


def _build_git_stats_row(path, repo_name, counts, ginfo=None):
    row = {
        "path": path,
        "name": repo_name,
        "commits": int(counts["commits"]),
        "merges": int(counts["merges"]),
        "reverts": int(counts["reverts"]),
        "files": int(counts["files"]),
        "added": int(counts["added"]),
        "deleted": int(counts["deleted"]),
    }
    if isinstance(ginfo, dict):
        if ginfo.get("canonical_id"):
            row["canonical_id"] = ginfo["canonical_id"]
        if ginfo.get("github_slug"):
            row["github_slug"] = ginfo["github_slug"]
    return row


def _collect_git_stats(path, since_str, timeout=20, cache_dir=None, index_conn=None, git_memo=None):
    fallback_name = os.path.basename(os.path.normpath(str(path or ""))) or str(path or "")
    if not path or not os.path.isdir(path):
        return {"path": path, "name": fallback_name, "unreadable": True}

    common_dir, head_sha, toplevel = resolve_git_identity(path, memo=git_memo)
    if not (common_dir and head_sha and toplevel):
        return {"path": path, "name": fallback_name, "unreadable": True}

    ginfo = _repo_meta_from_identity(common_dir, toplevel, path)
    repo_name = (ginfo.get("name") if isinstance(ginfo, dict) else "") or fallback_name
    w, cacheable, scope_key = _git_stats_scope(since_str)

    owns_conn = False
    conn = None
    if cacheable:
        conn = index_conn
        if conn is None and cache_dir:
            conn = open_meta_index(cache_dir)
            owns_conn = conn is not None

    try:
        if conn is not None:
            cached = _parse_git_stats_cache(
                get_git_cache(conn, common_dir, head_sha, "git_stats", scope_key)
            )
            if cached is not None:
                return _build_git_stats_row(path, repo_name, cached, ginfo)

        cmd = ["git", "-C", path, "log", "--pretty=%H %P %s", "--numstat"]
        if w:
            cmd += ["--since=" + w]
        try:
            out = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        except (OSError, ValueError, subprocess.TimeoutExpired):
            return {"path": path, "name": repo_name, "unreadable": True}
        if out.returncode != 0:
            return {"path": path, "name": repo_name, "unreadable": True}
        commits = merges = reverts = files = added = deleted = 0
        for line in out.stdout.splitlines():
            parts = line.split("\t")
            if len(parts) == 3 and parts[0].strip().isdigit() and parts[1].strip().isdigit():
                added += int(parts[0].strip())
                deleted += int(parts[1].strip())
                files += 1
            elif line and not line[0].isspace():
                m = re.match(r"^[0-9a-f]{40}((?: [0-9a-f]{40})*) (.*)$", line)
                if not m:
                    continue
                commits += 1
                if len(m.group(1).split()) >= 2:
                    merges += 1
                if m.group(2).lower().startswith("revert"):
                    reverts += 1
        counts = {
            "commits": commits,
            "merges": merges,
            "reverts": reverts,
            "files": files,
            "added": added,
            "deleted": deleted,
        }
        if conn is not None:
            put_git_cache(conn, common_dir, head_sha, "git_stats", scope_key, counts, commit=True)
        return _build_git_stats_row(path, repo_name, counts, ginfo)
    finally:
        if owns_conn and conn is not None:
            try:
                conn.close()
            except Exception:
                pass


def collect_git_stats_batch(
    repo_paths,
    since_str,
    max_workers=6,
    timeout=20,
    cache_dir=None,
    index_conn=None,
    git_memo=None,
):
    """Deduplicate repos by git common dir, check warm SQLite cache on main thread, and collect misses concurrently."""
    _, cacheable, scope_key = _git_stats_scope(since_str)
    owns_conn = False
    conn = None
    if cacheable:
        conn = index_conn
        if conn is None and cache_dir:
            conn = open_meta_index(cache_dir)
            owns_conn = conn is not None

    memo = git_memo if git_memo is not None else {}
    entries = []
    seen_common = set()
    seen_unreadable = set()
    try:
        for raw in repo_paths or []:
            p = str(raw or "").strip()
            if not p:
                continue
            common_dir = head_sha = toplevel = None
            ginfo = None
            if os.path.isdir(p):
                common_dir, head_sha, toplevel = resolve_git_identity(p, memo=memo)
                if common_dir and head_sha and toplevel:
                    ginfo = _repo_meta_from_identity(common_dir, toplevel, p)
                else:
                    ginfo = resolve_git_repo(p)
                    if ginfo and ginfo.get("common_dir"):
                        common_dir = ginfo["common_dir"]
            if common_dir:
                if common_dir in seen_common:
                    continue
                seen_common.add(common_dir)
                entries.append((p, common_dir, head_sha, ginfo))
            else:
                key = os.path.abspath(p)
                if key in seen_unreadable:
                    continue
                seen_unreadable.add(key)
                entries.append((p, None, None, None))

        if not entries:
            return []

        results = [None] * len(entries)
        misses = []
        for idx, (p, common_dir, head_sha, ginfo) in enumerate(entries):
            if conn is not None and common_dir and head_sha:
                cached = _parse_git_stats_cache(
                    get_git_cache(conn, common_dir, head_sha, "git_stats", scope_key)
                )
                if cached is not None:
                    fallback_name = os.path.basename(os.path.normpath(p)) or p
                    repo_name = (ginfo.get("name") if isinstance(ginfo, dict) else "") or fallback_name
                    results[idx] = _build_git_stats_row(p, repo_name, cached, ginfo)
                    continue
            misses.append((idx, p, common_dir, head_sha, ginfo))

        def _safe_collect(item):
            rp, ginfo = item
            try:
                return _collect_git_stats(rp, since_str, timeout=timeout)
            except Exception:
                fallback_name = os.path.basename(os.path.normpath(str(rp or ""))) or str(rp or "")
                repo_name = (ginfo.get("name") if isinstance(ginfo, dict) else "") or fallback_name
                return {"path": rp, "name": repo_name, "unreadable": True}

        if len(misses) == 1:
            idx, p, _, _, ginfo = misses[0]
            results[idx] = _safe_collect((p, ginfo))
        elif len(misses) > 1:
            workers = max(1, min(int(max_workers or 1), len(misses)))
            miss_items = [(m[1], m[4]) for m in misses]
            with ThreadPoolExecutor(max_workers=workers) as pool:
                collected = list(pool.map(_safe_collect, miss_items))
            for (idx, _, _, _, _), row in zip(misses, collected):
                results[idx] = row

        if conn is not None and misses:
            wrote_any = False
            for idx, _, common_dir, head_sha, _ in misses:
                row = results[idx]
                if (
                    common_dir
                    and head_sha
                    and isinstance(row, dict)
                    and not row.get("unreadable")
                    and all(k in row for k in _GIT_STATS_KEYS)
                ):
                    counts = {k: int(row[k]) for k in _GIT_STATS_KEYS}
                    if put_git_cache(conn, common_dir, head_sha, "git_stats", scope_key, counts, commit=False):
                        wrote_any = True
            if wrote_any:
                try:
                    conn.commit()
                except Exception:
                    pass

        return results
    finally:
        if owns_conn and conn is not None:
            try:
                conn.close()
            except Exception:
                pass


def _compute_overlap(metas):
    """Detect parallel overlapping top-level sessions (Multi-Agenting)."""
    intervals = []
    for m in metas:
        s, e = m.get("first_epoch"), m.get("last_epoch")
        if isinstance(s, (int, float)) and isinstance(e, (int, float)) and e > s + 10:
            intervals.append((s, e, safe_key(m["harness"], m["id"])))
    intervals.sort()
    involved = set()
    overlap_events = 0
    active = []
    for s, e, k in intervals:
        active = [(ae, ak) for ae, ak in active if ae > s]
        if active:
            overlap_events += 1
            involved.add(k)
            for _, ak in active:
                involved.add(ak)
        active.append((e, k))
    total_msgs = sum(m.get("prompts", 0) for m in metas) or 1
    ov_msgs = sum(m.get("prompts", 0) for m in metas if safe_key(m["harness"], m["id"]) in involved)
    return {
        "overlap_events": overlap_events,
        "sessions_involved": len(involved),
        "pct_of_messages": round(100.0 * ov_msgs / total_msgs),
    }
