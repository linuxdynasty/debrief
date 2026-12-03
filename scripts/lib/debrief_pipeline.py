#!/usr/bin/env python3
"""Debrief v2 pipeline CLI: prepare (Stage 1+digests), cache-write (Stage 2), aggregate."""
import argparse
import json
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from debrief_aggregate import (  # noqa: E402
    cmd_aggregate,
    inherit_parent_projects,
    project_match,
)
from debrief_common import (  # noqa: E402
    META_SCHEMA_VERSION,
    VALID_HARNESSES,
    atomic_write_json,
    configure_aliases,
    default_cache_dir,
    read_json,
    safe_key,
    validate_facet,
)
from debrief_diff import (  # noqa: E402
    build_snapshot,
    diff_snapshots,
)
from debrief_github import (  # noqa: E402
    cmd_sync_github,
    discover_cached_github_files_for_resolved,
)
from debrief_repos import (  # noqa: E402
    DEFAULT_MAX_REPOS,
    DEFAULT_MIN_REPO_SESSIONS,
    repo_paths_from_aggregate,
    resolve_repos,
)
from debrief_meta_index import (  # noqa: E402
    SourceSniffCache,
    compute_cache_config_hash,
    delete_by_meta_path,
    load_metas_for_window,
    load_source_index,
    lookup_by_source,
    norm_source_path,
    open_meta_index,
    upsert_meta,
)
from debrief_reviews import review_escape_stats  # noqa: E402
from debrief_routing_audit import (  # noqa: E402
    VALID_SAMPLE_TIERS,
    sample_clean_cheap_sessions,
)
from debrief_scope import (  # noqa: E402
    build_scope_meta,
    filter_metas_by_sessions,
    parse_harnesses_strict,
    parse_session_specs,
    resolve_current_session,
    resolve_window,
    session_detail_rows,
)
from debrief_topology import (  # noqa: E402
    build_session_tree,
    rollup_skills_for_root,
)
import debrief_extract_agy as EX_AGY  # noqa: E402
import debrief_extract_claude as EX_CLAUDE  # noqa: E402
import debrief_extract_codex as EX_CODEX  # noqa: E402
import debrief_extract_cursor as EX_CURSOR  # noqa: E402
import debrief_extract_muse as EX_MUSE  # noqa: E402
import debrief_extract_opencode as EX_OPENCODE  # noqa: E402
import debrief_extract_pi as EX_PI  # noqa: E402


def _source_file_size(harness, path):
    if harness == "opencode" and "#" in str(path):
        return -1
    try:
        return os.path.getsize(path)
    except OSError:
        return -1


def _cached_meta_is_valid(cm, mtime, file_size, config_hash):
    if not isinstance(cm, dict) or not cm.get("id"):
        return False
    if cm.get("meta_version") != META_SCHEMA_VERSION:
        return False
    if cm.get("cache_config_hash") != config_hash:
        return False
    try:
        cached_mt = float(cm.get("source_mtime") or 0)
    except (TypeError, ValueError):
        return False
    if abs(cached_mt - float(mtime or 0)) >= 1e-3:
        return False
    if file_size >= 0:
        cached_size = cm.get("source_size")
        if cached_size is None:
            return False
        try:
            if int(cached_size) != file_size:
                return False
        except (TypeError, ValueError):
            return False
    return True


def _cleanup_stale_alias(meta_dir, dig_dir, harness, cand_id, canon_id, index_conn=None, commit_index=True):
    """Remove legacy duplicate alias meta/digest files when cand_id != meta['id']."""
    if not cand_id or not canon_id or cand_id == canon_id:
        return
    alias_key = safe_key(harness, cand_id)
    canon_key = safe_key(harness, canon_id)
    if alias_key == canon_key:
        return
    alias_mpath = os.path.join(meta_dir, alias_key + ".json")
    alias_dpath = os.path.join(dig_dir, alias_key + ".json")
    if os.path.isfile(alias_mpath):
        existing = read_json(alias_mpath)
        if not isinstance(existing, dict) or existing.get("id") != canon_id:
            return
        try:
            os.unlink(alias_mpath)
        except OSError:
            pass
        if index_conn is not None:
            delete_by_meta_path(index_conn, alias_mpath, commit=commit_index)
        if os.path.isfile(alias_dpath):
            try:
                os.unlink(alias_dpath)
            except OSError:
                pass


def _extract_raw(harness, path, mtime, agy_db_cache=None, opencode_db_cache=None):
    """Run the harness-specific Stage 1 extractor and return (meta, digest)."""
    if harness == "muse":
        return EX_MUSE.extract_session(path, mtime)
    if harness == "agy":
        return EX_AGY.extract_session(path, mtime, agy_db_cache if agy_db_cache is not None else {})
    if harness == "codex":
        return EX_CODEX.extract_session(path, mtime)
    if harness == "opencode":
        return EX_OPENCODE.extract_session(path, mtime, opencode_db_cache)
    if harness == "pi":
        return EX_PI.extract_session(path, mtime)
    if harness == "cursor":
        return EX_CURSOR.extract_session(path, mtime)
    return EX_CLAUDE.extract_session(path, mtime)


def _load_or_extract(
    harness, path, mtime, cache_dir, agy_db_cache, opencode_db_cache=None,
    index_conn=None, config_hash=None, commit_index=True,
    source_index=None, load_digest=True,
):
    meta_dir = os.path.join(cache_dir, "meta")
    dig_dir = os.path.join(cache_dir, "digests")
    if config_hash is None:
        config_hash = compute_cache_config_hash()
    file_size = _source_file_size(harness, path)
    owns_conn = False
    if index_conn is None and source_index is None:
        index_conn = open_meta_index(cache_dir)
        owns_conn = index_conn is not None

    cand_id = None
    if harness == "agy":
        cand_id = EX_AGY.conversation_id(path)
    elif harness == "claude":
        cand_id = os.path.splitext(os.path.basename(path))[0]
    elif harness == "muse":
        cand_id = os.path.basename(os.path.dirname(path))
    elif harness == "codex":
        cand_id = EX_CODEX.session_id_from_path(path)
    elif harness == "opencode":
        cand_id = EX_OPENCODE.session_id_from_ref(path)
    elif harness == "pi":
        cand_id = EX_PI.session_id_from_path(path)
    elif harness == "cursor":
        cand_id = EX_CURSOR.session_id_from_path(path)

    norm_sp = norm_source_path(path)

    def _update_source_index(meta_obj, mpath_val):
        if source_index is not None and norm_sp:
            source_index[(str(harness), norm_sp)] = {
                "session_id": str(meta_obj.get("id") or ""),
                "meta_path": os.path.abspath(mpath_val),
                "source_mtime": float(mtime or 0.0),
                "source_size": int(file_size),
                "meta_version": int(meta_obj.get("meta_version") or 0),
                "config_hash": str(config_hash or ""),
            }

    try:
        if source_index is not None:
            row = source_index.get((str(harness), norm_sp))
        elif index_conn is not None:
            row = lookup_by_source(index_conn, harness, path)
        else:
            row = None

        if row:
            idx_size_ok = (file_size < 0) or (row["source_size"] == file_size)
            if (
                row["meta_version"] == META_SCHEMA_VERSION
                and row["config_hash"] == config_hash
                and abs(row["source_mtime"] - float(mtime or 0)) < 1e-3
                and idx_size_ok
            ):
                cm = read_json(row["meta_path"])
                cd = (
                    read_json(os.path.join(dig_dir, safe_key(harness, row["session_id"]) + ".json"))
                    if load_digest
                    else None
                )
                if cm and (cd if load_digest else True) and _cached_meta_is_valid(cm, mtime, file_size, config_hash):
                    _cleanup_stale_alias(
                        meta_dir, dig_dir, harness, cand_id, cm["id"],
                        index_conn=index_conn, commit_index=commit_index,
                    )
                    return cm, cd

        if cand_id:
            key = safe_key(harness, cand_id)
            mpath = os.path.join(meta_dir, key + ".json")
            cm = read_json(mpath)
            cd = read_json(os.path.join(dig_dir, key + ".json")) if load_digest else None
            if cm and (cd if load_digest else True) and _cached_meta_is_valid(cm, mtime, file_size, config_hash):
                if cm.get("id") == cand_id:
                    if index_conn is not None:
                        upsert_meta(
                            index_conn, cm, mpath,
                            source_path=path, source_mtime=mtime, source_size=file_size,
                            config_hash=config_hash, commit=commit_index,
                        )
                    _update_source_index(cm, mpath)
                    return cm, cd
                canon_key = safe_key(harness, cm["id"])
                canon_mpath = os.path.join(meta_dir, canon_key + ".json")
                canon_dpath = os.path.join(dig_dir, canon_key + ".json")
                if os.path.isfile(canon_mpath) and (not load_digest or os.path.isfile(canon_dpath)):
                    _cleanup_stale_alias(
                        meta_dir, dig_dir, harness, cand_id, cm["id"],
                        index_conn=index_conn, commit_index=commit_index,
                    )
                    if index_conn is not None:
                        upsert_meta(
                            index_conn, cm, canon_mpath,
                            source_path=path, source_mtime=mtime, source_size=file_size,
                            config_hash=config_hash, commit=commit_index,
                        )
                    _update_source_index(cm, canon_mpath)
                    return cm, cd

        meta, dig = _extract_raw(harness, path, mtime, agy_db_cache, opencode_db_cache)
        meta["cache_config_hash"] = config_hash
        if file_size >= 0:
            meta["source_size"] = file_size

        key = safe_key(harness, meta["id"])
        mpath = os.path.join(meta_dir, key + ".json")
        dpath = os.path.join(dig_dir, key + ".json")
        atomic_write_json(mpath, meta)
        atomic_write_json(dpath, dig)
        _cleanup_stale_alias(
            meta_dir, dig_dir, harness, cand_id, meta["id"],
            index_conn=index_conn, commit_index=commit_index,
        )
        if index_conn is not None:
            upsert_meta(
                index_conn, meta, mpath,
                source_path=path, source_mtime=mtime, source_size=file_size,
                config_hash=config_hash, commit=commit_index,
            )
        _update_source_index(meta, mpath)
        return meta, dig
    finally:
        if owns_conn and index_conn is not None:
            try:
                index_conn.close()
            except Exception:
                pass


def _discover_all(harnesses, since_epoch, roots_override=None, sniff_cache=None):
    """Return list of (harness, path, mtime) across requested harnesses."""
    items = []
    valid_dirs = [r for r in (roots_override or []) if os.path.isdir(r)] if roots_override else None
    valid_paths = [r for r in (roots_override or []) if os.path.exists(r)] if roots_override else None
    if "muse" in harnesses:
        roots = valid_dirs if valid_dirs is not None else EX_MUSE.default_roots()
        for p, mt in EX_MUSE.discover(roots, since_epoch):
            items.append(("muse", p, mt))
    if "agy" in harnesses:
        roots = valid_dirs if valid_dirs is not None else EX_AGY.default_roots()
        for p, mt in EX_AGY.discover(roots, since_epoch):
            items.append(("agy", p, mt))
    if "claude" in harnesses:
        roots = valid_dirs if valid_dirs is not None else EX_CLAUDE.default_roots()
        for p, mt in EX_CLAUDE.discover(roots, since_epoch):
            items.append(("claude", p, mt))
    if "codex" in harnesses:
        roots = valid_dirs if valid_dirs is not None else EX_CODEX.default_roots()
        for p, mt in EX_CODEX.discover(roots, since_epoch, sniff_cache=sniff_cache):
            items.append(("codex", p, mt))
    if "opencode" in harnesses:
        roots = valid_paths if valid_paths is not None else EX_OPENCODE.default_roots()
        for p, mt in EX_OPENCODE.discover(roots, since_epoch):
            items.append(("opencode", p, mt))
    if "pi" in harnesses:
        roots = valid_dirs if valid_dirs is not None else EX_PI.default_roots()
        for p, mt in EX_PI.discover(roots, since_epoch, sniff_cache=sniff_cache):
            items.append(("pi", p, mt))
    if "cursor" in harnesses:
        roots = valid_dirs if valid_dirs is not None else EX_CURSOR.default_roots()
        for p, mt in EX_CURSOR.discover(roots, since_epoch, sniff_cache=sniff_cache):
            items.append(("cursor", p, mt))
    items.sort(key=lambda x: x[2], reverse=True)
    return items


def _rollup_children(metas_by_key, digests_by_key):
    """Attach child subagent summaries and skills into parent digests; return rolled-up keys."""
    tree = build_session_tree(metas_by_key)
    rolled_up = set()
    for rk in tree["roots"]:
        desc_keys = tree["descendants_of"].get(rk) or []
        if not desc_keys:
            continue
        pdig = digests_by_key.get(rk)
        if not pdig:
            continue
        rollup = rollup_skills_for_root(rk, metas_by_key, tree=tree)
        summaries = []
        for ck in desc_keys:
            rolled_up.add(ck)
            cm = metas_by_key[ck]
            cd = digests_by_key.get(ck) or {}
            if len(summaries) < 10:
                summaries.append({
                    "child_id": cm["id"][:16],
                    "tool_calls": cm.get("tool_calls", 0),
                    "skills": rollup["by_child_key"].get(ck, []),
                    "error_categories": cm.get("error_categories") or {},
                    "error_samples": (cd.get("error_samples") or [])[:2],
                    "final_note": (cd.get("final_assistant_notes") or [""])[-1][:180],
                })
        pdig["child_summaries"] = summaries
        pdig["rolled_up_children"] = len(desc_keys)
        pdig["subagent_skills"] = rollup["subagent_skills"]
    return rolled_up


def _sync_claude_facets(cache_dir, claude_facets_dir=None):
    facets_dir = os.path.join(cache_dir, "facets")
    imported = EX_CLAUDE.import_native_claude_facets(claude_facets_dir)
    count = 0
    for sid, facet in imported.items():
        fpath = os.path.join(facets_dir, safe_key("claude", sid) + ".json")
        existing = read_json(fpath)
        if not existing or (
            existing.get("imported_from") == "claude-native-facets"
            and float(facet.get("source_mtime") or 0) > float(existing.get("source_mtime") or 0) + 1.0
        ):
            atomic_write_json(fpath, facet)
            count += 1
    return count


def _facet_is_fresh(cache_dir, harness, sid, source_mtime, meta=None):
    fpath = os.path.join(cache_dir, "facets", safe_key(harness, sid) + ".json")
    cf = read_json(fpath)
    if not cf:
        return False
    cached_mt = float(cf.get("source_mtime") or 0)
    src_mt = float(source_mtime or 0)
    if cf.get("imported_from") == "claude-native-facets":
        if cached_mt <= 0:
            return False
        if src_mt > cached_mt + 1.0:
            return False
        if isinstance(meta, dict):
            if cf.get("last_epoch") is not None and float(meta.get("last_epoch") or 0) > float(cf["last_epoch"]) + 1.0:
                return False
            if cf.get("prompts") is not None and int(meta.get("prompts") or 0) > int(cf["prompts"]):
                return False
        return True
    return abs(cached_mt - src_mt) < 1.0


def _extract_metas_and_digests(harnesses, since_ep, cache_dir, roots_override=None, load_digests=True):
    config_hash = compute_cache_config_hash()
    index_conn = open_meta_index(cache_dir)
    sniff_cache = SourceSniffCache(index_conn)
    agy_db_cache = {}
    opencode_db_cache = {}
    metas_by_key = {}
    digests_by_key = {}
    try:
        discovered = _discover_all(harnesses, since_ep, roots_override, sniff_cache=sniff_cache)
        sniff_cache.flush()
        source_index = load_source_index(index_conn, harnesses=harnesses) if index_conn is not None else None
        for h, p, mt in discovered:
            m, d = _load_or_extract(
                h, p, mt, cache_dir, agy_db_cache, opencode_db_cache,
                index_conn=index_conn, config_hash=config_hash, commit_index=False,
                source_index=source_index, load_digest=load_digests,
            )
            k = safe_key(h, m["id"])
            if k not in metas_by_key or mt > float(metas_by_key[k].get("source_mtime") or 0):
                metas_by_key[k] = m
                if d is not None:
                    digests_by_key[k] = d
                else:
                    digests_by_key.pop(k, None)
        if index_conn is not None:
            try:
                index_conn.commit()
            except Exception:
                pass
    finally:
        if index_conn is not None:
            try:
                index_conn.close()
            except Exception:
                pass
        for con in opencode_db_cache.values():
            try:
                con.close()
            except Exception:
                pass
    inherit_parent_projects(metas_by_key)
    return metas_by_key, digests_by_key


def _load_digest_lazy(cache_dir, key, metas_by_key, digests_by_key, agy_db_cache, opencode_db_cache):
    """Load digests/<key>.json on demand (falling back to single-session re-extract if missing)."""
    dig = digests_by_key.get(key)
    if dig is not None:
        return dig
    dpath = os.path.join(cache_dir, "digests", key + ".json")
    dig = read_json(dpath)
    if isinstance(dig, dict) and dig:
        digests_by_key[key] = dig
        return dig
    m = metas_by_key.get(key)
    if isinstance(m, dict) and m.get("source_path") and m.get("harness"):
        try:
            _, dig = _extract_raw(
                m["harness"], m["source_path"], float(m.get("source_mtime") or 0),
                agy_db_cache, opencode_db_cache,
            )
            try:
                atomic_write_json(dpath, dig)
            except OSError:
                pass
            digests_by_key[key] = dig
            return dig
        except Exception:
            return None
    return None


def _attach_child_rollups_for_root(
    rk, pdig, metas_by_key, digests_by_key, tree, cache_dir, agy_db_cache, opencode_db_cache
):
    """Attach child subagent summaries and skills onto one selected parent digest lazily."""
    desc_keys = tree["descendants_of"].get(rk) or []
    if not desc_keys or not isinstance(pdig, dict):
        return pdig
    rollup = rollup_skills_for_root(rk, metas_by_key, tree=tree)
    summaries = []
    for ck in desc_keys[:10]:
        cm = metas_by_key[ck]
        cd = _load_digest_lazy(cache_dir, ck, metas_by_key, digests_by_key, agy_db_cache, opencode_db_cache) or {}
        summaries.append({
            "child_id": cm["id"][:16],
            "tool_calls": cm.get("tool_calls", 0),
            "skills": rollup["by_child_key"].get(ck, []),
            "error_categories": cm.get("error_categories") or {},
            "error_samples": (cd.get("error_samples") or [])[:2],
            "final_note": (cd.get("final_assistant_notes") or [""])[-1][:180],
        })
    out_dig = dict(pdig)
    out_dig["child_summaries"] = summaries
    out_dig["rolled_up_children"] = len(desc_keys)
    out_dig["subagent_skills"] = rollup["subagent_skills"]
    return out_dig


def cmd_sessions(args):
    harnesses = parse_harnesses_strict(args.harness)
    days_explicit = args.days is not None
    since_str, since_ep = resolve_window(
        args.since, args.days, all_time=args.all_time, days_explicit=days_explicit
    )
    cache_dir = args.cache_dir or default_cache_dir()
    metas_by_key, _ = _extract_metas_and_digests(
        harnesses, since_ep, cache_dir, args.transcript_root, load_digests=False
    )
    if args.project:
        metas_by_key = {k: m for k, m in metas_by_key.items() if project_match(m, args.project)}
    children = build_session_tree(metas_by_key)["children"]
    facets_dir = os.path.join(cache_dir, "facets")
    facets = {}
    if os.path.isdir(facets_dir):
        for k in metas_by_key:
            f = read_json(os.path.join(facets_dir, k + ".json"))
            if f:
                facets[k] = f
    rows = session_detail_rows(metas_by_key, children, facets, limit=max(1, int(args.limit)))
    if args.json:
        out = {
            "since": since_str or None,
            "all_time": bool(args.all_time),
            "harnesses": harnesses,
            "project": args.project or None,
            "total_top_sessions": len([k for k in metas_by_key if k not in children]),
            "sessions": rows,
        }
        sys.stdout.write(json.dumps(out, indent=2, sort_keys=True) + "\n")
        return
    if not rows:
        sys.stdout.write("No sessions found.\n")
        return
    sys.stdout.write(f"{'HARNESS':<9} {'SESSION_ID':<20} {'PROJECT':<20} {'PROMPTS':>7} {'TOOLS':>6} {'ERRS':>5}  LAST_TS\n")
    for r in rows:
        sys.stdout.write(
            f"{r['harness']:<9} {r['session_id'][:20]:<20} {r['project'][:20]:<20} "
            f"{r['prompts']:>7} {r['tool_calls']:>6} {r['errors']:>5}  {str(r['last_ts'])[:19]}\n"
        )


def cmd_prepare(args):
    harnesses = parse_harnesses_strict(args.harness)
    specs = parse_session_specs(args.session, args.sessions_file)
    explicit_sessions = bool(args.current or specs)
    days_explicit = args.days is not None
    since_str, since_ep = resolve_window(
        args.since,
        args.days,
        all_time=args.all_time,
        explicit_sessions=explicit_sessions,
        days_explicit=days_explicit,
    )
    cache_dir = args.cache_dir or default_cache_dir()
    out_dir = args.out_dir or os.path.join(cache_dir, "work-batches")
    os.makedirs(out_dir, exist_ok=True)
    for fn in os.listdir(out_dir):
        if fn.startswith("batch-") and fn.endswith(".json"):
            try:
                os.unlink(os.path.join(out_dir, fn))
            except OSError:
                pass

    imported_claude = 0
    if not args.no_claude_import and "claude" in harnesses:
        imported_claude = _sync_claude_facets(cache_dir, args.claude_facets_dir)

    metas_by_key, digests_by_key = _extract_metas_and_digests(
        harnesses, since_ep, cache_dir, args.transcript_root, load_digests=False
    )
    if args.project:
        metas_by_key = {k: m for k, m in metas_by_key.items() if project_match(m, args.project)}
        digests_by_key = {k: d for k, d in digests_by_key.items() if k in metas_by_key}

    matched_sids = []
    missing_specs = []
    if args.current:
        specs = resolve_current_session(metas_by_key, harnesses, cwd=args.current_cwd or None) + specs
    if specs:
        metas_by_key, matched_keys, missing_specs = filter_metas_by_sessions(
            metas_by_key, specs, include_children=not args.no_children
        )
        digests_by_key = {k: d for k, d in digests_by_key.items() if k in metas_by_key}
        matched_sids = [metas_by_key[k]["id"] for k in matched_keys]

    tree = build_session_tree(metas_by_key)
    rolled_up = set(tree["children"])

    candidates = []
    cached_ok = 0
    skipped_trivial = 0
    for k, m in metas_by_key.items():
        if k in rolled_up:
            continue
        if not explicit_sessions and (m.get("prompts", 0) < 2) and (m.get("tool_calls", 0) < 3):
            skipped_trivial += 1
            continue
        if _facet_is_fresh(cache_dir, m["harness"], m["id"], m.get("source_mtime"), meta=m):
            cached_ok += 1
            continue
        candidates.append((float(m.get("source_mtime") or 0), k))

    candidates.sort(key=lambda x: x[0], reverse=True)
    max_new = max(0, int(args.max_new))
    selected = candidates[:max_new]
    deferred = max(0, len(candidates) - len(selected))

    # Lazily read digests/*.json ONLY for sessions actually selected for Stage 2 batch emission.
    selected_digests = []
    if selected:
        lazy_agy_db = {}
        lazy_oc_db = {}
        try:
            for _, rk in selected:
                pdig = _load_digest_lazy(cache_dir, rk, metas_by_key, digests_by_key, lazy_agy_db, lazy_oc_db)
                if pdig is None:
                    continue
                pdig = _attach_child_rollups_for_root(
                    rk, pdig, metas_by_key, digests_by_key, tree, cache_dir, lazy_agy_db, lazy_oc_db
                )
                selected_digests.append(pdig)
        finally:
            for con in lazy_oc_db.values():
                try:
                    con.close()
                except Exception:
                    pass

    bsize = max(1, int(args.batch_size))
    batch_files = []
    for i in range(0, len(selected_digests), bsize):
        chunk = selected_digests[i : i + bsize]
        bpath = os.path.join(out_dir, f"batch-{len(batch_files) + 1:02d}.json")
        atomic_write_json(bpath, {"batch_index": len(batch_files) + 1, "digests": chunk})
        batch_files.append(bpath)

    scope = build_scope_meta(
        harnesses,
        args.project,
        since_str,
        args.days if days_explicit else 30,
        args.all_time,
        session_ids=matched_sids,
        missing_sessions=missing_specs,
    )
    manifest = {
        "since": since_str or None,
        "harnesses": harnesses,
        "project": args.project or None,
        "scope": scope,
        "cache_dir": cache_dir,
        "sessions_discovered": len(metas_by_key),
        "rolled_up_children": len(rolled_up),
        "skipped_trivial": skipped_trivial,
        "facets_already_cached": cached_ok,
        "claude_native_imported": imported_claude,
        "facets_queued": len(selected_digests),
        "facets_deferred_by_cap": deferred,
        "batch_files": batch_files,
    }
    atomic_write_json(os.path.join(out_dir, "prepare-manifest.json"), manifest)
    sys.stdout.write(json.dumps(manifest, indent=2, sort_keys=True) + "\n")


def cmd_cache_write(args):
    cache_dir = args.cache_dir or default_cache_dir()
    if args.input == "-":
        raw_txt = sys.stdin.read()
    else:
        with open(args.input, encoding="utf-8") as fh:
            raw_txt = fh.read()
    parsed = json.loads(raw_txt)
    if isinstance(parsed, dict) and isinstance(parsed.get("facets"), list):
        items = parsed["facets"]
    elif isinstance(parsed, list):
        items = parsed
    elif isinstance(parsed, dict):
        items = [parsed]
    else:
        raise SystemExit('cache-write: input must be JSON object, list, or {"facets": [...]}')

    written = 0
    errors = []
    for idx, item in enumerate(items):
        norm, err = validate_facet(item)
        if err:
            errors.append({"index": idx, "error": err})
            continue
        key = safe_key(norm["harness"], norm["session_id"])
        if not norm.get("source_mtime"):
            cm = read_json(os.path.join(cache_dir, "meta", key + ".json"))
            if cm:
                norm["source_mtime"] = float(cm.get("source_mtime") or 0)
        atomic_write_json(os.path.join(cache_dir, "facets", key + ".json"), norm)
        written += 1

    res = {"written": written, "rejected": len(errors), "errors": errors}
    sys.stdout.write(json.dumps(res, indent=2, sort_keys=True) + "\n")
    if errors and written == 0:
        raise SystemExit(1)


def cmd_diff(args):
    prev_obj = read_json(args.prev)
    curr_obj = read_json(args.curr)
    if not isinstance(prev_obj, dict):
        sys.stderr.write(f"debrief diff: invalid or missing --prev JSON: {args.prev}\n")
        raise SystemExit(2)
    if not isinstance(curr_obj, dict):
        sys.stderr.write(f"debrief diff: invalid or missing --curr JSON: {args.curr}\n")
        raise SystemExit(2)
    eff_repos = repo_paths_from_aggregate(curr_obj, explicit_repos=args.repo)
    prev_snap = prev_obj if prev_obj.get("schema_version") and "kpis" in prev_obj else build_snapshot(prev_obj, repo_paths=repo_paths_from_aggregate(prev_obj, explicit_repos=args.repo), skills_dirs=args.skills_dir)
    curr_snap = curr_obj if curr_obj.get("schema_version") and "kpis" in curr_obj else build_snapshot(curr_obj, repo_paths=eff_repos, skills_dirs=args.skills_dir)
    res = diff_snapshots(prev_snap, curr_snap, repo_paths=eff_repos, skills_dirs=args.skills_dir)
    if args.out:
        atomic_write_json(args.out, res)
    sys.stdout.write(json.dumps(res, indent=2, sort_keys=True) + "\n")


def cmd_sample_routing(args):
    harnesses = parse_harnesses_strict(args.harness)
    days_explicit = args.days is not None
    since_str, since_ep = resolve_window(
        args.since, args.days, all_time=args.all_time, days_explicit=days_explicit
    )
    tiers = [t.strip().lower() for t in (args.tier or "fast,standard").split(",") if t.strip()]
    bad_tiers = [t for t in tiers if t not in VALID_SAMPLE_TIERS]
    if bad_tiers or not tiers:
        sys.stderr.write(f"debrief sample-routing: invalid --tier {args.tier!r}\n")
        raise SystemExit(2)
    shapes = [
        s.strip()
        for raw in (args.shape or [])
        for s in str(raw).split(",")
        if s.strip()
    ] or None

    cache_dir = args.cache_dir or default_cache_dir()
    facets_dir = os.path.join(cache_dir, "facets")
    metas = load_metas_for_window(cache_dir, harnesses, since_ep=since_ep)
    inherit_parent_projects(metas)
    if args.project:
        metas = {k: m for k, m in metas.items() if project_match(m, args.project)}
    facets = {}
    if os.path.isdir(facets_dir):
        for k in metas:
            f = read_json(os.path.join(facets_dir, k + ".json"))
            if f:
                facets[k] = f
    has_narrowing_scope = bool(len(harnesses) < len(VALID_HARNESSES))
    repo_res = resolve_repos(
        metas=metas,
        explicit_repos=args.repo or [],
        no_auto_repos=bool(getattr(args, "no_auto_repos", False)),
        min_repo_sessions=getattr(args, "min_repo_sessions", DEFAULT_MIN_REPO_SESSIONS),
        max_repos=getattr(args, "max_repos", DEFAULT_MAX_REPOS),
        has_narrowing_scope=has_narrowing_scope,
        project_filter=args.project or "",
    )
    cached_rev, _ = ([], []) if args.no_github_cache else discover_cached_github_files_for_resolved(repo_res, cache_dir=cache_dir)
    rev_paths = list(dict.fromkeys([p for p in (args.pr_reviews or []) if p] + cached_rev))
    review_escapes = review_escape_stats(rev_paths, metas=metas, since_epoch=since_ep)
    samples = sample_clean_cheap_sessions(
        metas,
        facets=facets,
        review_escapes=review_escapes,
        tiers=tiers,
        shapes=shapes,
        harnesses=harnesses,
        limit=max(1, int(args.limit)),
    )
    out = {
        "schema_version": 1,
        "since": since_str or None,
        "harnesses": harnesses,
        "project": args.project or None,
        "tiers": tiers,
        "shapes": shapes,
        "sampled_count": len(samples),
        "samples": samples,
    }
    if args.out:
        atomic_write_json(args.out, out)
    sys.stdout.write(json.dumps(out, indent=2, sort_keys=True) + "\n")


def _add_repo_args(parser):
    parser.add_argument(
        "--no-auto-repos",
        action="store_true",
        help="Disable auto-discovery of active repos from in-window sessions",
    )
    parser.add_argument(
        "--min-repo-sessions",
        type=int,
        default=DEFAULT_MIN_REPO_SESSIONS,
        help="Minimum in-window sessions for auto-discovered repos (default: 2; falls back to 1 if none qualify)",
    )
    parser.add_argument(
        "--max-repos",
        type=int,
        default=DEFAULT_MAX_REPOS,
        help="Maximum number of auto-discovered repos (default: 10)",
    )


def _add_scope_args(parser):
    parser.add_argument("--since", default="")
    parser.add_argument("--days", type=int, default=None)
    parser.add_argument("--all-time", action="store_true", help="Include all available sessions with no time cutoff")
    parser.add_argument("--project", default="")
    parser.add_argument("--harness", default="", help="Comma-separated harnesses (muse,agy,claude,codex,opencode,pi,cursor) or all")
    parser.add_argument("--current", action="store_true", help="Scope to the active session (env var or CWD recency)")
    parser.add_argument("--current-cwd", default="", help="Workspace path override for --current fallback resolution")
    parser.add_argument("--session", action="append", default=[], help="Target session ID or prefix (repeatable, comma-separated, optional harness:id)")
    parser.add_argument("--sessions-file", default="", help="File containing target session IDs (newline-delimited or JSON array)")
    parser.add_argument("--no-children", action="store_true", help="Do not auto-include child subagent sessions for targeted --session/--current")


def main(argv=None):
    ap = argparse.ArgumentParser(prog="debrief")
    sub = ap.add_subparsers(dest="cmd", required=True)

    p_sess = sub.add_parser("sessions")
    p_sess.add_argument("--since", default="")
    p_sess.add_argument("--days", type=int, default=None)
    p_sess.add_argument("--all-time", action="store_true")
    p_sess.add_argument("--project", default="")
    p_sess.add_argument("--harness", default="")
    p_sess.add_argument("--limit", type=int, default=30)
    p_sess.add_argument("--json", action="store_true")
    p_sess.add_argument("--cache-dir", default="")
    p_sess.add_argument("--transcript-root", action="append", default=[])
    p_sess.add_argument("--aliases", default="")

    p_prep = sub.add_parser("prepare")
    _add_scope_args(p_prep)
    p_prep.add_argument("--max-new", type=int, default=100)
    p_prep.add_argument("--batch-size", type=int, default=10)
    p_prep.add_argument("--cache-dir", default="")
    p_prep.add_argument("--out-dir", default="")
    p_prep.add_argument("--transcript-root", action="append", default=[])
    p_prep.add_argument("--claude-facets-dir", default="")
    p_prep.add_argument("--no-claude-import", action="store_true")
    p_prep.add_argument("--aliases", default="", help="Optional TSV skill alias map (default: kit overlay or none)")

    p_gh = sub.add_parser("sync-github")
    _add_scope_args(p_gh)
    _add_repo_args(p_gh)
    p_gh.add_argument("--repo", action="append", default=[], help="Local git repo checkout (resolves GitHub origin; strictly overrides auto-discovery)")
    p_gh.add_argument("--gh-repo", action="append", default=[], help="Explicit GitHub owner/name slug (repeatable; strictly overrides auto-discovery)")
    p_gh.add_argument("--limit", type=int, default=100, help="Max PRs to fetch per repo (default: 100)")
    p_gh.add_argument("--cache-dir", default="")
    p_gh.add_argument("--out-reviews", default="", help="Optional explicit output path for reviews JSON (single repo)")
    p_gh.add_argument("--out-papercuts", default="", help="Optional explicit output path for papercuts JSON (single repo)")
    p_gh.add_argument("--force", action="store_true", help="Bypass the 15-minute freshness TTL and force remote fetch")
    p_gh.add_argument("--best-effort", action="store_true", help="Exit 0 with skipped=true if gh is absent, unauth, or offline; isolate per-repo errors")

    p_cw = sub.add_parser("cache-write")
    p_cw.add_argument("--cache-dir", default="")
    p_cw.add_argument("input", nargs="?", default="-")

    p_agg = sub.add_parser("aggregate")
    _add_scope_args(p_agg)
    _add_repo_args(p_agg)
    p_agg.add_argument("--cache-dir", default="")
    p_agg.add_argument("--log", action="append", default=[])
    p_agg.add_argument("--repo", action="append", default=[])
    p_agg.add_argument("--aliases", default="", help="Optional TSV skill alias map (default: kit overlay or none)")
    p_agg.add_argument("--skills-dir", action="append", default=[],
                       help="Skill directory to scan for SKILL.md byte sizes (repeatable; strictly overrides auto-discovery)")
    p_agg.add_argument("--papercuts", default="",
                       help="JSON snapshot of papercut issues (array or {\"issues\": [...]}) joined on the skill: body line; no live gh calls")
    p_agg.add_argument("--pr-reviews", action="append", default=[],
                       help="JSON snapshot of GitHub PR reviews (from debrief sync-github or GraphQL export); offline only")
    p_agg.add_argument("--no-github-cache", action="store_true",
                       help="Do not auto-load cached sync-github PR review or papercut files for --repo checkouts")
    p_agg.add_argument("--evals", action="append", default=[],
                       help="JSON file or directory of *.json replay-eval summaries joined per skill; offline only")
    p_agg.add_argument("--eval-history", action="append", nargs="?", const=None, default=[],
                       help="replay-eval.sh report --history JSONL ledger (repeatable); bare flag reads the default ledger; "
                            "feeds the Skill Quality Trends card together with --evals")
    p_agg.add_argument("--trigger-evals", action="append", default=[],
                       help="JSON file or directory of trigger-eval summaries (replay-eval.sh trigger --json-out); never use --evals")
    p_agg.add_argument("--routing-evals", action="append", default=[],
                       help="JSON/JSONL file or directory of shadow-rerun model routing eval comparisons; offline only")
    p_agg.add_argument("--compare-prev", action="store_true", help="Diff against the most recent saved snapshot for this scope")
    p_agg.add_argument("--compare", default="", help="Diff against an explicit previous snapshot JSON file")
    p_agg.add_argument("--reports-dir", default="", help="Override debrief reports dir (for --compare-prev snapshot lookup)")
    p_agg.add_argument("--ignore-changepoints", action="store_true", help="Evaluate recommendations on full window without post-edit splitting")
    p_agg.add_argument("--since-last-edit", action="store_true", help="Restrict aggregate sessions to those after the latest skill/hook edit")
    p_agg.add_argument("--out", default="")

    p_sr = sub.add_parser("sample-routing")
    _add_repo_args(p_sr)
    p_sr.add_argument("--since", default="")
    p_sr.add_argument("--days", type=int, default=None)
    p_sr.add_argument("--all-time", action="store_true")
    p_sr.add_argument("--harness", default="")
    p_sr.add_argument("--project", default="")
    p_sr.add_argument("--tier", default="fast,standard", help="Comma-separated tiers to sample (default: fast,standard)")
    p_sr.add_argument("--shape", action="append", default=[], help="Task shape(s) to sample (repeatable or comma-separated)")
    p_sr.add_argument("--limit", type=int, default=10)
    p_sr.add_argument("--cache-dir", default="")
    p_sr.add_argument("--repo", action="append", default=[])
    p_sr.add_argument("--pr-reviews", action="append", default=[])
    p_sr.add_argument("--no-github-cache", action="store_true")
    p_sr.add_argument("--out", default="")

    p_diff = sub.add_parser("diff")
    p_diff.add_argument("--prev", required=True, help="Previous snapshot or aggregate JSON")
    p_diff.add_argument("--curr", required=True, help="Current snapshot or aggregate JSON")
    p_diff.add_argument("--repo", action="append", default=[])
    p_diff.add_argument("--skills-dir", action="append", default=[])
    p_diff.add_argument("--out", default="")

    args = ap.parse_args(argv)
    if getattr(args, "aliases", ""):
        configure_aliases(args.aliases)
    if args.cmd == "sessions":
        cmd_sessions(args)
    elif args.cmd == "prepare":
        cmd_prepare(args)
    elif args.cmd == "sync-github":
        cmd_sync_github(args)
    elif args.cmd == "cache-write":
        cmd_cache_write(args)
    elif args.cmd == "aggregate":
        cmd_aggregate(args)
    elif args.cmd == "sample-routing":
        cmd_sample_routing(args)
    elif args.cmd == "diff":
        cmd_diff(args)


if __name__ == "__main__":
    main()
