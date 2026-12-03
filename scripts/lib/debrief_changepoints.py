#!/usr/bin/env python3
"""Git change-point / post-edit attribution for skills and hooks in /debrief.

Prevents long-window (30d / --all-time) averages from firing stale MODIFY
recommendations for skills or hooks the user already improved mid-window.
"""
import datetime
import hashlib
import json
import math
import os
import subprocess

from debrief_common import canon_skill, safe_float, safe_int, ts_to_epoch
from debrief_format import html_escape as _e
from debrief_hook_health import session_hook_problems
from debrief_meta_index import (
    get_git_cache,
    open_meta_index,
    put_git_cache,
    resolve_git_identity,
)
from debrief_repos import (
    _redact_home_path,
    resolve_git_repo,
    resolve_github_slug,
    session_repo_identity,
)

MIN_CHANGEPOINT_LOADS = 5

# Two-sided alpha=0.05 Student-t critical values keyed by degrees of freedom.
_T_CRIT_95_TABLE = (
    (1.0, 12.706), (2.0, 4.303), (3.0, 3.182), (4.0, 2.776),
    (5.0, 2.571), (6.0, 2.447), (7.0, 2.365), (8.0, 2.306),
    (9.0, 2.262), (10.0, 2.228), (12.0, 2.179), (15.0, 2.131),
    (20.0, 2.086), (30.0, 2.042), (60.0, 2.000), (120.0, 1.980),
)


def _t_critical_95(df):
    """Two-sided 95% Student-t critical value for df >= 1 (linear interpolation on 1/df)."""
    if not math.isfinite(df) or df <= 1.0:
        return _T_CRIT_95_TABLE[0][1]
    if df >= 120.0:
        return 1.960
    for idx in range(len(_T_CRIT_95_TABLE) - 1):
        d0, t0 = _T_CRIT_95_TABLE[idx]
        d1, t1 = _T_CRIT_95_TABLE[idx + 1]
        if d0 <= df <= d1:
            inv0, inv1, inv = 1.0 / d0, 1.0 / d1, 1.0 / df
            frac = (inv - inv0) / (inv1 - inv0)
            return t0 + frac * (t1 - t0)
    return 1.960


def _welch_significant(pre_vals, post_vals, min_delta):
    """Return +1 (improved), -1 (regressed), or 0 (not significant) via Welch's t + practical delta."""
    n1, n2 = len(pre_vals), len(post_vals)
    if n1 < MIN_CHANGEPOINT_LOADS or n2 < MIN_CHANGEPOINT_LOADS:
        return 0
    m1 = sum(pre_vals) / float(n1)
    m2 = sum(post_vals) / float(n2)
    diff = m1 - m2  # positive = lower in post (improved)
    if diff == 0.0 or abs(diff) < min_delta:
        return 0
    v1 = sum((x - m1) ** 2 for x in pre_vals) / float(n1 - 1)
    v2 = sum((y - m2) ** 2 for y in post_vals) / float(n2 - 1)
    s1 = v1 / float(n1)
    s2 = v2 / float(n2)
    se = math.sqrt(s1 + s2)
    if se == 0.0:
        return 1 if diff > 0 else -1
    denom = ((s1 ** 2) / float(n1 - 1)) + ((s2 ** 2) / float(n2 - 1))
    df = ((s1 + s2) ** 2) / denom if denom > 0 else float(min(n1, n2) - 1)
    t_stat = abs(diff) / se
    if t_stat >= _t_critical_95(df):
        return 1 if diff > 0 else -1
    return 0


def _fisher_exact_two_sided(k1, n1, k2, n2):
    """Two-sided Fisher's exact p-value for a 2x2 table using math.comb."""
    total = n1 + n2
    col_hits = k1 + k2
    denom = math.comb(total, col_hits)
    if denom == 0:
        return 1.0
    p_obs = (math.comb(n1, k1) * math.comb(n2, k2)) / denom
    lo = max(0, col_hits - n2)
    hi = min(n1, col_hits)
    eps = 1e-12
    p_val = 0.0
    for x in range(lo, hi + 1):
        px = (math.comb(n1, x) * math.comb(n2, col_hits - x)) / denom
        if px <= p_obs + eps:
            p_val += px
    return min(1.0, p_val)


def _prop_z_significant(pre_hits, pre_n, post_hits, post_n, min_delta_pct=10.0):
    """Exact Fisher (sparse/small samples) or two-proportion z-test (alpha=0.05) + practical delta."""
    n1, n2 = int(pre_n), int(post_n)
    k1, k2 = int(pre_hits), int(post_hits)
    if n1 < MIN_CHANGEPOINT_LOADS or n2 < MIN_CHANGEPOINT_LOADS:
        return 0
    if k1 < 0 or k1 > n1 or k2 < 0 or k2 > n2:
        return 0
    p1 = float(k1) / float(n1)
    p2 = float(k2) / float(n2)
    diff_pct = (p1 - p2) * 100.0  # positive = forced_pct dropped (improved)
    if diff_pct == 0.0 or abs(diff_pct) < min_delta_pct:
        return 0
    total = n1 + n2
    col_hits = k1 + k2
    col_miss = total - col_hits
    min_expected = min(n1 * col_hits, n1 * col_miss, n2 * col_hits, n2 * col_miss) / float(total)
    if min(n1, n2) < 30 or min_expected < 5.0:
        if _fisher_exact_two_sided(k1, n1, k2, n2) < 0.05:
            return 1 if diff_pct > 0 else -1
        return 0
    p_pool = float(col_hits) / float(total)
    se = math.sqrt(max(0.0, p_pool * (1.0 - p_pool) * (1.0 / float(n1) + 1.0 / float(n2))))
    if se == 0.0:
        return 0
    if abs(p1 - p2) / se >= 1.96:
        return 1 if diff_pct > 0 else -1
    return 0


def _git_has_non_ws_diff(cwd, full_sha, target):
    """Return True if commit full_sha changed non-whitespace content under target."""
    try:
        patch = subprocess.check_output(
            [
                "git", "-C", cwd, "diff-tree", "-r", "--no-commit-id", "--root",
                "-m", "--first-parent", "-w", "--ignore-blank-lines", "--patch",
                full_sha, "--", target,
            ],
            stderr=subprocess.DEVNULL,
            text=True,
            timeout=5,
        ).strip()
        return bool(patch)
    except Exception:
        return True


def _git_last_edit(path):
    """Return (epoch, short_sha, full_sha) for latest non-whitespace commit touching path."""
    target = os.path.realpath(path)
    cwd = target if os.path.isdir(target) else os.path.dirname(target)
    if not os.path.isdir(cwd):
        return None, None, None
    try:
        out = subprocess.check_output(
            ["git", "-C", cwd, "log", "-n", "20", "-w", "--format=%ct,%H,%h", "--", target],
            stderr=subprocess.DEVNULL,
            text=True,
            timeout=5,
        ).strip()
        fallback = None
        for line in out.splitlines():
            parts = line.strip().split(",", 2)
            if len(parts) != 3:
                continue
            ep_s, full_sha, short_sha = parts[0], parts[1].strip(), parts[2].strip()
            try:
                ep = float(ep_s)
            except ValueError:
                continue
            if fallback is None:
                fallback = (ep, short_sha or None, full_sha or None)
            if full_sha and _git_has_non_ws_diff(cwd, full_sha, target):
                return ep, short_sha or None, full_sha
        if fallback is not None:
            return fallback
    except Exception:
        pass
    return None, None, None


def _git_pre_edit_bytes(file_path, full_sha, toplevel=None):
    """Read byte length of file_path at <full_sha>^ via git show; return None on failure."""
    if not (file_path and full_sha):
        return None
    fdir = os.path.dirname(os.path.realpath(file_path))
    if not os.path.isdir(fdir):
        return None
    try:
        top = toplevel
        if not top:
            top = subprocess.check_output(
                ["git", "-C", fdir, "rev-parse", "--show-toplevel"],
                stderr=subprocess.DEVNULL,
                text=True,
                timeout=5,
            ).strip()
        if not top:
            return None
        rel = os.path.relpath(os.path.realpath(file_path), os.path.realpath(top)).replace(os.sep, "/")
        if rel.startswith(".."):
            return None
        raw = subprocess.check_output(
            ["git", "-C", top, "show", f"{full_sha}^:{rel}"],
            stderr=subprocess.DEVNULL,
            timeout=5,
        )
        return len(raw)
    except Exception:
        return None


def _iso_utc(epoch):
    if not epoch:
        return None
    return datetime.datetime.fromtimestamp(float(epoch), tz=datetime.timezone.utc).isoformat(timespec="seconds")


def _latest_mtime(path):
    """Latest file mtime for a file or recursively within a directory."""
    if os.path.isfile(path):
        return float(os.path.getmtime(path))
    best = None
    if os.path.isdir(path):
        for dp, _, fns in os.walk(path):
            for fn in fns:
                try:
                    mt = float(os.path.getmtime(os.path.join(dp, fn)))
                    if best is None or mt > best:
                        best = mt
                except OSError:
                    continue
    return best


def _git_edit_info(path, skill_md_path=None, toplevel=None):
    """Return git-HEAD-deterministic edit info dict (source='git') or None if untracked/non-git."""
    ep, sha, full_sha = _git_last_edit(path)
    if ep is None:
        return None
    info = {"edited_epoch": ep, "edited_at": _iso_utc(ep), "edited_sha": sha, "source": "git"}
    if skill_md_path and full_sha:
        pre_bytes = _git_pre_edit_bytes(skill_md_path, full_sha, toplevel=toplevel)
        if pre_bytes is not None:
            info["pre_edit_bytes"] = pre_bytes
    return info


def _mtime_edit_info(path):
    """Return live filesystem mtime edit info dict (source='mtime') or None."""
    try:
        mt = _latest_mtime(path)
        if mt is not None:
            return {"edited_epoch": mt, "edited_at": _iso_utc(mt), "edited_sha": None, "source": "mtime"}
    except OSError:
        pass
    return None


def _edit_info(path, skill_md_path=None, toplevel=None):
    info = _git_edit_info(path, skill_md_path=skill_md_path, toplevel=toplevel)
    if info is not None:
        return info
    return _mtime_edit_info(path)


def _repo_meta_for_path(rp, git_memo=None):
    """Build canonical repo descriptor for scoping repo-level changepoints."""
    real = os.path.realpath(os.path.expanduser(str(rp or "").strip()))
    if os.path.isdir(real):
        common_dir, _, toplevel = resolve_git_identity(real, memo=git_memo)
        if common_dir and toplevel:
            is_standard = os.path.basename(common_dir) == ".git"
            if is_standard:
                main_root = os.path.dirname(common_dir)
                canonical_root = main_root if os.path.isdir(main_root) else toplevel
                short_name = os.path.basename(canonical_root.rstrip(os.sep)) or canonical_root
            else:
                canonical_root = toplevel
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
                "repo_id": canon_id,
                "repo_name": short_name,
                "repo_path": canonical_root,
                "scan_root": toplevel,
                "common_dir": common_dir,
            }
        ginfo = resolve_git_repo(real)
        if isinstance(ginfo, dict):
            return {
                "repo_id": ginfo["canonical_id"],
                "repo_name": ginfo["name"],
                "repo_path": ginfo["path"],
                "scan_root": real,
                "common_dir": ginfo["common_dir"],
            }
    return {
        "repo_id": real,
        "repo_name": os.path.basename(real.rstrip(os.sep)) or real,
        "repo_path": real,
        "scan_root": real,
        "common_dir": "",
    }


def _global_skill_roots():
    xdg_cfg = (os.environ.get("XDG_CONFIG_HOME") or "").strip() or os.path.expanduser("~/.config")
    return [
        os.path.expanduser("~/.claude/skills"),
        os.path.expanduser("~/.codex/skills"),
        os.path.join(os.path.expanduser(xdg_cfg), "opencode", "skill"),
        os.path.expanduser("~/.gemini/config/skills"),
        os.path.expanduser("~/.agents/skills"),
        os.path.expanduser("~/.cursor/skills"),
        os.path.expanduser("~/.pi/agent/skills"),
    ]


def _global_hook_roots():
    return [
        os.path.expanduser("~/.claude/hooks"),
        os.path.expanduser("~/.codex/hooks"),
        os.path.expanduser("~/.gemini/hooks"),
        os.path.expanduser("~/.cursor/hooks"),
        os.path.expanduser("~/.agents/hooks"),
    ]


def _walk_skill_root(root):
    """Yield (canonical_skill_name, skill_md_path) under root in sorted deterministic order."""
    if not root or not os.path.isdir(root):
        return
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames.sort()
        if "SKILL.md" not in filenames:
            continue
        sk_name = canon_skill(os.path.basename(dirpath))
        if sk_name:
            yield sk_name, os.path.join(dirpath, "SKILL.md")


def _scan_skill_files(skills_dirs, repo_paths, git_memo=None):
    """Discover canonical skill -> SKILL.md entries with explicit global vs repo provenance."""
    found_global = {}
    found_by_repo = {}
    repo_metas = []
    seen_repo_ids = set()

    for rp in repo_paths or []:
        if not rp or not os.path.isdir(rp):
            continue
        rm = _repo_meta_for_path(rp, git_memo=git_memo)
        if rm["repo_id"] in seen_repo_ids:
            continue
        seen_repo_ids.add(rm["repo_id"])
        repo_metas.append(rm)
        r_entries = {}
        scan_root = rm.get("scan_root") or rm["repo_path"]
        for rel in (".claude/skills", ".agents/skills", ".cursor/skills", "skills"):
            sdir = os.path.join(scan_root, rel)
            if not os.path.isdir(sdir):
                continue
            for sk_name, fp in _walk_skill_root(sdir):
                if sk_name not in r_entries:
                    r_entries[sk_name] = fp
        if r_entries:
            found_by_repo[rm["repo_id"]] = (rm, r_entries)

    explicit_roots = [os.path.expanduser(str(d)) for d in (skills_dirs or []) if str(d or "").strip()]
    if not explicit_roots:
        env_dirs = os.environ.get("DEBRIEF_SKILLS_DIRS", "")
        if env_dirs:
            explicit_roots = [os.path.expanduser(p) for p in env_dirs.split(os.pathsep) if p.strip()]

    global_roots = list(explicit_roots) if explicit_roots else _global_skill_roots()
    if not explicit_roots and not repo_metas:
        kit_skills = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..", "skills"))
        if os.path.isdir(kit_skills):
            global_roots.append(kit_skills)

    seen_real_roots = set()
    for root in global_roots:
        if not root or not os.path.isdir(root):
            continue
        real_r = os.path.realpath(root)
        if real_r in seen_real_roots:
            continue
        seen_real_roots.add(real_r)
        # Skip if this global root is actually inside one of the scanned repos
        owner_rm = None
        for rm in repo_metas:
            for cand_root in (rm.get("scan_root") or rm["repo_path"], rm["repo_path"]):
                try:
                    if os.path.commonpath([real_r, cand_root]) == cand_root:
                        owner_rm = rm
                        break
                except ValueError:
                    continue
            if owner_rm is not None:
                break
        for sk_name, fp in _walk_skill_root(root):
            if owner_rm is not None:
                _, r_entries = found_by_repo.setdefault(owner_rm["repo_id"], (owner_rm, {}))
                if sk_name not in r_entries:
                    r_entries[sk_name] = fp
            elif sk_name not in found_global:
                found_global[sk_name] = fp

    return found_global, found_by_repo, repo_metas


def discover_changepoints(skills_dirs=None, repo_paths=None, cache_dir=None, index_conn=None, git_memo=None):
    """Discover last-edit timestamps/SHAs for repo-local and user-global skills and hooks/.

    When ``index_conn`` or ``cache_dir`` is supplied, git-HEAD-deterministic edit info
    is cached in ``meta_index.db`` (``git_cache`` table) keyed by
    ``(repo_common_dir, head_sha, 'changepoints', scope_key)``. Untracked / non-git
    targets always evaluate live filesystem mtimes.
    """
    memo = git_memo if git_memo is not None else {}
    found_global, found_by_repo, repo_metas = _scan_skill_files(skills_dirs, repo_paths, git_memo=memo)

    repo_hook_candidates = []  # list of (rm, hd)
    for rm in repo_metas:
        scan_root = rm.get("scan_root") or rm["repo_path"]
        for rel in ("hooks", ".claude/hooks"):
            hd = os.path.join(scan_root, rel)
            if os.path.isdir(hd):
                repo_hook_candidates.append((rm, hd))

    global_hook_candidates = [hd for hd in _global_hook_roots() if os.path.isdir(hd)]
    if not repo_hook_candidates and not global_hook_candidates and not repo_metas:
        kit_hooks = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..", "hooks"))
        if os.path.isdir(kit_hooks):
            global_hook_candidates.append(kit_hooks)

    owns_conn = False
    conn = index_conn
    if conn is None and cache_dir:
        conn = open_meta_index(cache_dir)
        owns_conn = conn is not None

    git_buckets = {}
    non_git_targets = []

    def _enqueue(kind, payload, target_dir, skill_md_path=None):
        common_dir, head_sha, toplevel = resolve_git_identity(target_dir, memo=memo)
        if common_dir and head_sha and toplevel:
            real_dir = os.path.realpath(target_dir)
            rel_dir = os.path.relpath(real_dir, toplevel).replace(os.sep, "/")
            if skill_md_path is not None:
                real_fp = os.path.realpath(skill_md_path)
                rel_md = os.path.relpath(real_fp, toplevel).replace(os.sep, "/")
                if not rel_dir.startswith("..") and not rel_md.startswith(".."):
                    tkey = f"skill:{rel_dir}:{rel_md}"
                    git_buckets.setdefault((common_dir, head_sha, toplevel), []).append(
                        (kind, payload, real_dir, real_fp, tkey)
                    )
                    return
            elif not rel_dir.startswith(".."):
                tkey = f"hook:{rel_dir}"
                git_buckets.setdefault((common_dir, head_sha, toplevel), []).append(
                    (kind, payload, real_dir, None, tkey)
                )
                return
        non_git_targets.append((kind, payload, target_dir))

    try:
        for rid, (rm, entries) in sorted(found_by_repo.items()):
            for sk, fp in sorted(entries.items()):
                _enqueue("repo_skill", (rid, rm, sk), os.path.dirname(fp), skill_md_path=fp)

        for sk, fp in sorted(found_global.items()):
            _enqueue("global_skill", sk, os.path.dirname(fp), skill_md_path=fp)

        for rm, hd in repo_hook_candidates:
            _enqueue("repo_hook", (rm, hd), hd)

        for hd in global_hook_candidates:
            _enqueue("global_hook", hd, hd)

        resolved_repo_skills = {}   # (rid, sk) -> (rm, info)
        resolved_global_skills = {} # sk -> info
        resolved_repo_hooks = {}    # (rid, hd) -> (rm, info)
        resolved_global_hooks = {}  # hd -> info

        def _store(kind, payload, info):
            if not info:
                return
            if kind == "repo_skill":
                rid, rm, sk = payload
                resolved_repo_skills[(rid, sk)] = (rm, info)
            elif kind == "global_skill":
                resolved_global_skills[payload] = info
            elif kind == "repo_hook":
                rm, hd = payload
                resolved_repo_hooks[(rm["repo_id"], hd)] = (rm, info)
            elif kind == "global_hook":
                resolved_global_hooks[payload] = info

        for (common_dir, head_sha, toplevel), targets in git_buckets.items():
            tkeys = sorted({t[4] for t in targets})
            scope_key = hashlib.sha256(
                json.dumps(tkeys, separators=(",", ":")).encode("utf-8")
            ).hexdigest()[:24]
            cached_map = (
                get_git_cache(conn, common_dir, head_sha, "changepoints", scope_key)
                if conn is not None
                else None
            )
            if isinstance(cached_map, dict):
                git_map = cached_map
            else:
                git_map = {}
                for _, _, tdir, smd, tkey in targets:
                    if tkey not in git_map:
                        git_map[tkey] = _git_edit_info(tdir, skill_md_path=smd, toplevel=toplevel)
                if conn is not None:
                    put_git_cache(conn, common_dir, head_sha, "changepoints", scope_key, git_map, commit=True)

            for kind, payload, tdir, _, tkey in targets:
                raw_info = git_map.get(tkey)
                info = dict(raw_info) if isinstance(raw_info, dict) else _mtime_edit_info(tdir)
                _store(kind, payload, info)

        for kind, payload, tdir in non_git_targets:
            _store(kind, payload, _mtime_edit_info(tdir))

        skills_cp = {}
        skills_by_repo = {}
        for rid, (rm, entries) in sorted(found_by_repo.items()):
            r_cp = {}
            for sk in sorted(entries):
                entry = resolved_repo_skills.get((rid, sk))
                if not entry:
                    continue
                _, info = entry
                tagged = {
                    **info,
                    "scope": "repo",
                    "repo_id": rm["repo_id"],
                    "repo_name": rm["repo_name"],
                    "repo_path": rm["repo_path"],
                    "common_dir": rm["common_dir"],
                }
                r_cp[sk] = tagged
                if sk not in skills_cp:
                    skills_cp[sk] = tagged
            if r_cp:
                skills_by_repo[rid] = r_cp

        for sk in sorted(found_global):
            info = resolved_global_skills.get(sk)
            if info:
                tagged = {**info, "scope": "global", "repo_id": None, "repo_name": None}
                skills_cp[sk] = tagged

        hooks_by_repo = {}
        for rm, hd in repo_hook_candidates:
            entry = resolved_repo_hooks.get((rm["repo_id"], hd))
            if not entry:
                continue
            _, info = entry
            best_r = hooks_by_repo.get(rm["repo_id"])
            if best_r is None or info["edited_epoch"] > best_r["edited_epoch"]:
                hooks_by_repo[rm["repo_id"]] = {
                    **info,
                    "scope": "repo",
                    "repo_id": rm["repo_id"],
                    "repo_name": rm["repo_name"],
                    "repo_path": rm["repo_path"],
                    "common_dir": rm["common_dir"],
                }

        global_hooks_cp = None
        for hd in global_hook_candidates:
            info = resolved_global_hooks.get(hd)
            if info and (global_hooks_cp is None or info["edited_epoch"] > global_hooks_cp["edited_epoch"]):
                global_hooks_cp = {**info, "scope": "global", "repo_id": None, "repo_name": None}

        hooks_cp = global_hooks_cp
        for hinfo in hooks_by_repo.values():
            if hooks_cp is None or hinfo["edited_epoch"] > hooks_cp["edited_epoch"]:
                hooks_cp = hinfo

        return {
            "skills": dict(sorted(skills_cp.items())),
            "skills_by_repo": skills_by_repo,
            "hooks": hooks_cp,
            "hooks_by_repo": hooks_by_repo,
            "global_hooks": global_hooks_cp,
        }
    finally:
        if owns_conn and conn is not None:
            try:
                conn.close()
            except Exception:
                pass


def latest_changepoint_epoch(changepoints, loaded_skills=None):
    """Return the most recent edited_epoch across relevant loaded skills and hooks, or None."""
    if not isinstance(changepoints, dict):
        return None
    skills_map = changepoints.get("skills") or {}
    eps = []
    if loaded_skills is not None:
        relevant = {canon_skill(s) for s in loaded_skills if canon_skill(s)}
        eps.extend(v["edited_epoch"] for sk, v in skills_map.items() if sk in relevant and v.get("edited_epoch"))
        for rmap in (changepoints.get("skills_by_repo") or {}).values():
            if isinstance(rmap, dict):
                eps.extend(v["edited_epoch"] for sk, v in rmap.items() if sk in relevant and v.get("edited_epoch"))
    else:
        eps.extend(v["edited_epoch"] for v in skills_map.values() if v.get("edited_epoch"))
        for rmap in (changepoints.get("skills_by_repo") or {}).values():
            if isinstance(rmap, dict):
                eps.extend(v["edited_epoch"] for v in rmap.values() if v.get("edited_epoch"))
    hc = changepoints.get("hooks")
    if isinstance(hc, dict) and hc.get("edited_epoch"):
        eps.append(hc["edited_epoch"])
    for r_hc in (changepoints.get("hooks_by_repo") or {}).values():
        if isinstance(r_hc, dict) and r_hc.get("edited_epoch"):
            eps.append(r_hc["edited_epoch"])
    ghc = changepoints.get("global_hooks")
    if isinstance(ghc, dict) and ghc.get("edited_epoch"):
        eps.append(ghc["edited_epoch"])
    return max(eps) if eps else None


def _session_epoch(meta):
    for k in ("first_epoch", "last_epoch", "source_mtime"):
        v = meta.get(k)
        if isinstance(v, (int, float)) and v > 0:
            return float(v)
    return 0.0


def _session_skill_turns(meta, skill_name):
    """Post-load turns for skill_name (prefers turns_after_skill_load, then assistant_messages, then prompts)."""
    raw_tasl = meta.get("turns_after_skill_load")
    if isinstance(raw_tasl, dict) and skill_name:
        for k, v in raw_tasl.items():
            if canon_skill(k) == skill_name:
                return max(1, safe_int(v, 1))
    asst = safe_int(meta.get("assistant_messages"), 0)
    if asst > 0:
        return asst
    return max(1, safe_int(meta.get("prompts"), 1))


def _session_skill_redirects(meta, skill_name):
    """Post-load split redirect_goal share for skill_name (equal-split fallback on legacy metas)."""
    by_sk = meta.get("interjection_reasons_by_skill")
    target = canon_skill(skill_name) if skill_name else ""
    if isinstance(by_sk, dict) and target:
        total = 0.0
        for raw_sk, rmap in by_sk.items():
            if canon_skill(raw_sk) == target and isinstance(rmap, dict):
                share = safe_float(rmap.get("redirect_goal"), 0.0)
                if share > 0:
                    total += share
        return total
    raw_red = safe_float((meta.get("interjection_reasons") or {}).get("redirect_goal"), 0.0)
    if raw_red <= 0:
        return 0.0
    if not target:
        return raw_red
    canonical_skills = {canon_skill(s) for s in (meta.get("skill_loads") or []) if canon_skill(s)}
    return raw_red / float(max(1, len(canonical_skills)))


def _bucket_stats(sess_list, hook_loads, hook_forced, skill_bytes, skill_name=None):
    n = len(sess_list)
    if n == 0:
        return {
            "loads": 0, "errors_per_session": None, "redirects_per_session": None,
            "forced_pct": None, "overhead_per_load": None,
        }
    err_vals = [float(sum((m.get("errors") or {}).values())) for m in sess_list]
    red_vals = [_session_skill_redirects(m, skill_name) for m in sess_list]
    forced_pct = round(100.0 * hook_forced / hook_loads, 1) if hook_loads > 0 else None
    ov = None
    if skill_bytes and skill_bytes > 0:
        tok_sz = skill_bytes / 4.0
        turns = sum(_session_skill_turns(m, skill_name) for m in sess_list)
        ov = round((tok_sz * turns) / n, 1)
    return {
        "loads": n,
        "errors_per_session": round(sum(err_vals) / n, 2),
        "redirects_per_session": round(sum(red_vals) / n, 2),
        "forced_pct": forced_pct,
        "overhead_per_load": ov,
    }


def _classify_verdict(pre, post, pre_samples=None, post_samples=None):
    if safe_int(post.get("loads"), 0) < MIN_CHANGEPOINT_LOADS:
        return "awaiting_data"
    if safe_int(pre.get("loads"), 0) < MIN_CHANGEPOINT_LOADS:
        return "insufficient_baseline"
    improved = 0
    regressed = 0
    if pre_samples is not None and post_samples is not None:
        checks = (
            _welch_significant(pre_samples["errors"], post_samples["errors"], 0.3),
            _welch_significant(pre_samples["redirects"], post_samples["redirects"], 0.15),
            _prop_z_significant(
                pre_samples["hook_forced"], pre_samples["hook_loads"],
                post_samples["hook_forced"], post_samples["hook_loads"],
                10.0,
            ),
        )
        for sig in checks:
            if sig > 0:
                improved += 1
            elif sig < 0:
                regressed += 1
    else:
        for key, tol in (("errors_per_session", 0.3), ("redirects_per_session", 0.15), ("forced_pct", 10.0)):
            pv, cv = pre.get(key), post.get(key)
            if pv is None or cv is None:
                continue
            if pv - cv >= tol:
                improved += 1
            elif cv - pv >= tol:
                regressed += 1
    if improved > 0 and regressed == 0:
        return "improved"
    if regressed > 0 and improved == 0:
        return "regressed"
    return "unchanged"


def _meta_matches_cp_repo_strict(ident, cp):
    """Strict repo match between a session's repo identity and a repo-scoped changepoint."""
    cp_cdir = str(cp.get("common_dir") or "").strip()
    if cp_cdir and ident["common_dir"] and cp_cdir == ident["common_dir"]:
        return True
    cp_rpath = str(cp.get("repo_path") or "").strip()
    if cp_rpath:
        for raw_p in ident["raw_paths"]:
            if not raw_p or "/" not in raw_p:
                continue
            try:
                rp = os.path.realpath(raw_p)
            except OSError:
                continue
            if rp == cp_rpath or rp.startswith(cp_rpath + os.sep):
                return True
    cp_rid = str(cp.get("repo_id") or "").strip().lower()
    if cp_rid and ident["canonical_id"] and cp_rid == ident["canonical_id"].lower():
        return True
    cp_rname = str(cp.get("repo_name") or "").strip().lower()
    if (
        not ident["is_synthetic"]
        and not ident["common_dir"]
        and cp_rname
        and ident["short_name"]
        and cp_rname == ident["short_name"].lower()
    ):
        return True
    return False


def _filter_metas_for_cp(metas_with_ident, cp, all_repo_ids, all_sessions_synthetic):
    """Scope sessions to cp's repository when cp is repo-scoped; global CPs see all sessions."""
    if cp.get("scope") != "repo":
        return [m for m, _ in metas_with_ident]
    matched = [m for m, ident in metas_with_ident if _meta_matches_cp_repo_strict(ident, cp)]
    if matched:
        return matched
    # Legacy single-repo fixture compatibility (all sessions have synthetic paths like /tmp/p).
    if len(all_repo_ids) <= 1 and all_sessions_synthetic:
        return [m for m, _ in metas_with_ident]
    return []


def _eval_hooks_cp(hcp, scoped_metas, min_ep, max_ep):
    if not isinstance(hcp, dict) or not hcp.get("edited_epoch") or not scoped_metas:
        return None
    hed = hcp["edited_epoch"]
    pre_m = [m for m in scoped_metas if _session_epoch(m) < hed]
    post_m = [m for m in scoped_metas if _session_epoch(m) >= hed]
    if not pre_m or not (hed >= min_ep and hed <= max_ep + 86400):
        return None
    pre_harnesses = {str(m.get("harness") or "").strip() for m in pre_m if str(m.get("harness") or "").strip()}
    post_harnesses = {str(m.get("harness") or "").strip() for m in post_m if str(m.get("harness") or "").strip()}
    if pre_harnesses and post_harnesses:
        shared_harnesses = pre_harnesses & post_harnesses
        pre_matched = [m for m in pre_m if str(m.get("harness") or "").strip() in shared_harnesses]
        post_matched = [m for m in post_m if str(m.get("harness") or "").strip() in shared_harnesses]
        matched_harnesses = sorted(shared_harnesses)
    else:
        pre_matched = list(pre_m)
        post_matched = list(post_m)
        matched_harnesses = sorted(post_harnesses) if post_harnesses else None
    pre_vals = [float(session_hook_problems(m)) for m in pre_matched]
    post_vals = [float(session_hook_problems(m)) for m in post_matched]
    pre_hb = round(sum(pre_vals) / len(pre_vals), 3) if pre_vals else None
    post_hb = round(sum(post_vals) / len(post_vals), 3) if post_vals else None
    if len(post_m) < MIN_CHANGEPOINT_LOADS:
        h_verdict = "awaiting_data"
    elif len(pre_matched) < MIN_CHANGEPOINT_LOADS:
        h_verdict = "insufficient_baseline"
    elif len(post_matched) < MIN_CHANGEPOINT_LOADS:
        h_verdict = "awaiting_data"
    elif pre_hb == 0.0 and post_hb == 0.0:
        h_verdict = "unchanged"
    else:
        hsig = _welch_significant(pre_vals, post_vals, 0.1)
        h_verdict = "improved" if hsig > 0 else ("regressed" if hsig < 0 else "unchanged")
    out = {
        "edited_epoch": hed,
        "edited_at": hcp.get("edited_at"),
        "edited_sha": hcp.get("edited_sha"),
        "harnesses": matched_harnesses,
        "pre": {"sessions": len(pre_matched), "hook_problems_per_session": pre_hb},
        "post": {"sessions": len(post_matched), "hook_problems_per_session": post_hb},
        "verdict": h_verdict,
    }
    if hcp.get("scope") == "repo" and hcp.get("repo_name"):
        out["scope"] = "repo"
        out["repo"] = hcp.get("repo_name")
        if hcp.get("repo_id"):
            out["repo_id"] = hcp.get("repo_id")
    elif hcp.get("scope"):
        out["scope"] = hcp.get("scope")
    return out


def compute_changepoint_impact(metas_values, hook_events, skill_sizes, changepoints, since_epoch=0.0):
    """Split each edited skill (and hooks/) into pre-edit vs post-edit buckets with strict repo scoping."""
    metas_list = list(metas_values or [])
    if not metas_list or not isinstance(changepoints, dict):
        return {
            "skills": {},
            "hooks": None,
            "hooks_by_repo": {},
            "global_hooks": None,
            "summary": {
                "skills_edited_in_window": 0, "improved": 0, "awaiting_data": 0,
                "insufficient_baseline": 0, "unchanged": 0, "regressed": 0,
            },
        }

    metas_with_ident = [(m, session_repo_identity(m)) for m in metas_list]
    all_sessions_synthetic = all(ident["is_synthetic"] for _, ident in metas_with_ident)
    all_cp_repo_ids = set()
    for rmap in (changepoints.get("skills_by_repo") or {}).values():
        if isinstance(rmap, dict):
            for v in rmap.values():
                if isinstance(v, dict) and v.get("repo_id"):
                    all_cp_repo_ids.add(v["repo_id"])
    for rid in (changepoints.get("hooks_by_repo") or {}):
        if rid:
            all_cp_repo_ids.add(rid)
    for v in (changepoints.get("skills") or {}).values():
        if isinstance(v, dict) and v.get("scope") == "repo" and v.get("repo_id"):
            all_cp_repo_ids.add(v["repo_id"])
    hc0 = changepoints.get("hooks")
    if isinstance(hc0, dict) and hc0.get("scope") == "repo" and hc0.get("repo_id"):
        all_cp_repo_ids.add(hc0["repo_id"])

    epochs = [_session_epoch(m) for m in metas_list if _session_epoch(m) > 0]
    min_ep = min(epochs) if epochs else 0.0
    max_ep = max(epochs) if epochs else 0.0

    # Index hook skill-load & nudge-block by skill + (session_id, timestamp, forced)
    hook_by_skill = {}
    blocked_by_sess_sk = {}
    for ev in hook_events or []:
        ts_ep = ts_to_epoch(str(ev.get("ts") or "")) or 0.0
        et = str(ev.get("type") or "")
        sid = str(ev.get("session") or "")
        det = ev.get("detail") if isinstance(ev.get("detail"), dict) else {}
        if et == "nudge-block":
            for raw_sk in det.get("skills") or []:
                sk = canon_skill(raw_sk)
                if sk:
                    blocked_by_sess_sk.setdefault((sid, sk), []).append(ts_ep)
        elif et == "skill-load":
            sk = canon_skill(det.get("skill") or "")
            if sk:
                forced = any(b <= ts_ep for b in blocked_by_sess_sk.get((sid, sk), []))
                hook_by_skill.setdefault(sk, []).append((sid, ts_ep, forced))

    def _eval_skill_cp(sk, cp, scoped_metas):
        ed = cp.get("edited_epoch") or 0.0
        sess_pairs = []
        allowed_sids = set()
        for m in scoped_metas:
            loads = {canon_skill(raw_sk) for raw_sk in (m.get("skill_loads") or []) if canon_skill(raw_sk)}
            if sk in loads:
                sess_pairs.append((_session_epoch(m), m))
                msid = str(m.get("id") or "")
                if msid:
                    allowed_sids.add(msid)
                    allowed_sids.add(msid[:12])
        if not sess_pairs:
            return None
        has_pre = any(ep > 0 and ep < ed for ep, _ in sess_pairs)
        has_post = any(ep >= ed for ep, _ in sess_pairs)
        in_window = (ed >= min_ep and ed <= max_ep + 86400) or (since_epoch and ed >= since_epoch)
        if cp.get("source") != "git" and not has_post:
            return None
        if not (has_pre and in_window):
            return None
        pre_s = [m for ep, m in sess_pairs if ep < ed]
        post_s = [m for ep, m in sess_pairs if ep >= ed]
        h_ev = hook_by_skill.get(sk) or []
        if cp.get("scope") == "repo" and allowed_sids:
            h_ev = [(sid, t, f) for sid, t, f in h_ev if (sid in allowed_sids or sid[:12] in allowed_sids)]
        pre_hl = sum(1 for _, t, _ in h_ev if t < ed)
        pre_hf = sum(1 for _, t, f in h_ev if t < ed and f)
        post_hl = sum(1 for _, t, _ in h_ev if t >= ed)
        post_hf = sum(1 for _, t, f in h_ev if t >= ed and f)
        post_sz = safe_int((skill_sizes or {}).get(sk), 0)
        pre_raw = cp.get("pre_edit_bytes")
        pre_sz = safe_int(pre_raw, 0) if pre_raw is not None else post_sz
        pre_st = _bucket_stats(pre_s, pre_hl, pre_hf, pre_sz, skill_name=sk)
        post_st = _bucket_stats(post_s, post_hl, post_hf, post_sz, skill_name=sk)
        pre_samples = {
            "errors": [float(sum((m.get("errors") or {}).values())) for m in pre_s],
            "redirects": [_session_skill_redirects(m, sk) for m in pre_s],
            "hook_loads": pre_hl,
            "hook_forced": pre_hf,
        }
        post_samples = {
            "errors": [float(sum((m.get("errors") or {}).values())) for m in post_s],
            "redirects": [_session_skill_redirects(m, sk) for m in post_s],
            "hook_loads": post_hl,
            "hook_forced": post_hf,
        }
        verdict = _classify_verdict(pre_st, post_st, pre_samples=pre_samples, post_samples=post_samples)
        entry = {
            "edited_epoch": ed,
            "edited_at": cp.get("edited_at"),
            "edited_sha": cp.get("edited_sha"),
            "source": cp.get("source"),
            "pre_edit_bytes": pre_sz if pre_sz > 0 else None,
            "post_edit_bytes": post_sz if post_sz > 0 else None,
            "pre": pre_st,
            "post": post_st,
            "verdict": verdict,
        }
        if cp.get("scope") == "repo" and cp.get("repo_name"):
            entry["scope"] = "repo"
            entry["repo"] = cp.get("repo_name")
            if cp.get("repo_id"):
                entry["repo_id"] = cp.get("repo_id")
        elif cp.get("scope"):
            entry["scope"] = cp.get("scope")
        return entry

    skills_out = {}
    counts = {"improved": 0, "awaiting_data": 0, "insufficient_baseline": 0, "unchanged": 0, "regressed": 0}
    skills_by_repo_raw = changepoints.get("skills_by_repo") if isinstance(changepoints.get("skills_by_repo"), dict) else {}

    # Evaluate repo-local skills strictly within their owning repository's sessions.
    repo_results_by_sk = {}
    for rid, rmap in sorted(skills_by_repo_raw.items()):
        if not isinstance(rmap, dict):
            continue
        for sk, cp in sorted(rmap.items()):
            scoped = _filter_metas_for_cp(metas_with_ident, cp, all_cp_repo_ids, all_sessions_synthetic)
            res = _eval_skill_cp(sk, cp, scoped)
            if res is not None:
                repo_results_by_sk.setdefault(sk, []).append(res)

    for sk, res_list in sorted(repo_results_by_sk.items()):
        if len(res_list) == 1:
            skills_out[sk] = res_list[0]
            counts[res_list[0]["verdict"]] = counts.get(res_list[0]["verdict"], 0) + 1
        else:
            for res in res_list:
                rlabel = res.get("repo") or res.get("repo_id") or "repo"
                key = f"{sk} ({rlabel})"
                skills_out[key] = res
                counts[res["verdict"]] = counts.get(res["verdict"], 0) + 1

    # Evaluate global skills (and legacy flat changepoints["skills"] inputs without skills_by_repo).
    for sk, cp in sorted((changepoints.get("skills") or {}).items()):
        if sk in repo_results_by_sk and cp.get("scope") == "repo":
            continue
        if sk in skills_out:
            continue
        scoped = _filter_metas_for_cp(metas_with_ident, cp, all_cp_repo_ids, all_sessions_synthetic)
        res = _eval_skill_cp(sk, cp, scoped)
        if res is not None:
            skills_out[sk] = res
            counts[res["verdict"]] = counts.get(res["verdict"], 0) + 1

    hooks_by_repo_out = {}
    hooks_by_repo_raw = changepoints.get("hooks_by_repo") if isinstance(changepoints.get("hooks_by_repo"), dict) else {}
    for rid, hcp in sorted(hooks_by_repo_raw.items()):
        scoped = _filter_metas_for_cp(metas_with_ident, hcp, all_cp_repo_ids, all_sessions_synthetic)
        res = _eval_hooks_cp(hcp, scoped, min_ep, max_ep)
        if res is not None:
            hkey = str(hcp.get("repo_name") or rid)
            if hkey in hooks_by_repo_out:
                hkey = str(rid)
            hooks_by_repo_out[hkey] = res

    global_hcp = changepoints.get("global_hooks")
    global_hooks_out = _eval_hooks_cp(global_hcp, metas_list, min_ep, max_ep) if isinstance(global_hcp, dict) else None

    hooks_out = None
    if hooks_by_repo_out:
        best_h = max(hooks_by_repo_out.values(), key=lambda x: (x.get("edited_epoch") or 0.0, str(x.get("repo") or "")))
        hooks_out = best_h
        if global_hooks_out is not None and (global_hooks_out.get("edited_epoch") or 0.0) > (best_h.get("edited_epoch") or 0.0):
            hooks_out = global_hooks_out
    elif global_hooks_out is not None:
        hooks_out = global_hooks_out
    elif isinstance(changepoints.get("hooks"), dict) and not hooks_by_repo_raw:
        legacy_hcp = changepoints["hooks"]
        scoped = _filter_metas_for_cp(metas_with_ident, legacy_hcp, all_cp_repo_ids, all_sessions_synthetic)
        hooks_out = _eval_hooks_cp(legacy_hcp, scoped, min_ep, max_ep)

    return {
        "skills": skills_out,
        "hooks": hooks_out,
        "hooks_by_repo": hooks_by_repo_out,
        "global_hooks": global_hooks_out,
        "summary": {
            "skills_edited_in_window": len(skills_out),
            "improved": counts["improved"],
            "awaiting_data": counts["awaiting_data"],
            "insufficient_baseline": counts["insufficient_baseline"],
            "unchanged": counts["unchanged"],
            "regressed": counts["regressed"],
        },
    }


def render_changepoint_card(agg):
    """Render Post-Edit Impact (Since Last Skill & Hook Change) HTML card."""
    cp = agg.get("changepoints")
    if not isinstance(cp, dict):
        return ""
    skills = cp.get("skills") or {}
    hooks = cp.get("hooks")
    hooks_by_repo = cp.get("hooks_by_repo") if isinstance(cp.get("hooks_by_repo"), dict) else {}
    global_hooks = cp.get("global_hooks") if isinstance(cp.get("global_hooks"), dict) else None
    if not skills and not hooks and not hooks_by_repo and not global_hooks:
        return ""
    # Verdicts are mono uppercase text with a colour, never a filled pill.
    badges = {
        "improved": ("IMPROVED", "var(--evidence-ink)"),
        "awaiting_data": ("AWAITING DATA", "var(--muted)"),
        "insufficient_baseline": ("INSUFFICIENT BASELINE", "var(--muted)"),
        "unchanged": ("UNCHANGED", "var(--direction)"),
        "regressed": ("REGRESSED", "var(--adverse-ink)"),
    }
    rows = []
    all_harnesses = {str(h) for h in (agg.get("by_harness") or {}) if str(h).strip()}

    def _append_hook_row(hinfo, show_repo=False):
        lbl, fg = badges.get(hinfo["verdict"], (hinfo["verdict"].upper(), "var(--ink)"))
        sha = hinfo.get("edited_sha") or "mtime"
        dt = str(hinfo.get("edited_at") or "")[:10]
        # "prob/s" = hook failures + timeouts + retry loops per session; guard blocks are not counted.
        pre_blk = hinfo["pre"].get("hook_problems_per_session")
        post_blk = hinfo["post"].get("hook_problems_per_session")
        pre_s = f'{hinfo["pre"]["sessions"]:,} sessions · {pre_blk} hook issues/sess' if pre_blk is not None else f'{hinfo["pre"]["sessions"]:,} sessions'
        post_s = f'{hinfo["post"]["sessions"]:,} sessions · {post_blk} hook issues/sess' if post_blk is not None else f'{hinfo["post"]["sessions"]:,} sessions (none yet)'
        h_harnesses = [str(h) for h in (hinfo.get("harnesses") or []) if str(h).strip()]
        scope_bits = []
        if h_harnesses and (not all_harnesses or set(h_harnesses) < all_harnesses):
            scope_bits.append(f'{", ".join(h_harnesses)} only')
        if show_repo:
            if hinfo.get("repo"):
                scope_bits.append(str(hinfo["repo"]))
            elif hinfo.get("scope") == "global":
                scope_bits.append("global")
        h_scope = f' <span class="meta-sub">({_e(" · ".join(scope_bits))})</span>' if scope_bits else ""
        rows.append(
            f'<tr><td><strong>hooks/</strong>{h_scope}</td>'
            f'<td><code>{_e(sha)}</code> ({_e(dt)})</td>'
            f'<td class="mono">{_e(pre_s)}</td>'
            f'<td class="mono">{_e(post_s)}</td>'
            f'<td><span class="verdict" style="color:{fg}">{_e(lbl)}</span></td></tr>'
        )

    if len(hooks_by_repo) > 1 or (hooks_by_repo and global_hooks):
        for rname in sorted(hooks_by_repo):
            _append_hook_row(hooks_by_repo[rname], show_repo=True)
        if global_hooks:
            _append_hook_row(global_hooks, show_repo=True)
    elif hooks:
        _append_hook_row(hooks, show_repo=False)
    for sk, info in sorted(skills.items()):
        lbl, fg = badges.get(info["verdict"], (info["verdict"].upper(), "var(--ink)"))
        sha = info.get("edited_sha") or "mtime"
        dt = str(info.get("edited_at") or "")[:10]
        pr, po = info["pre"], info["post"]
        pre_s = f"{pr['loads']:,} loads · {pr['errors_per_session']} errors/sess · {pr['redirects_per_session']} redirects/sess"
        post_s = f"{po['loads']:,} loads" + (f" · {po['errors_per_session']} errors/sess · {po['redirects_per_session']} redirects/sess" if po["loads"] else " (none yet)")
        rows.append(
            f'<tr><td><strong>{_e(sk)}</strong></td>'
            f'<td><code>{_e(sha)}</code> ({_e(dt)})</td>'
            f'<td class="mono">{_e(pre_s)}</td>'
            f'<td class="mono">{_e(post_s)}</td>'
            f'<td><span class="verdict" style="color:{fg}">{_e(lbl)}</span></td></tr>'
        )
    return (
        '<div class="chart-card" id="section-changepoints">'
        '<div class="chart-title">Post-Edit Impact (Since Last Skill &amp; Hook Change)</div>'
        '<div class="card-hint">'
        'Compares sessions before and after each skill or hook edit so already-fixed issues do not keep triggering warnings.'
        '</div>'
        '<div class="table-scroll"><table class="skill-table">'
        '<thead><tr><th>Skill / Surface</th><th>Last Edit</th><th>Before Edit</th><th>After Edit</th><th>Verdict</th></tr></thead>'
        f'<tbody>{"".join(rows)}</tbody></table></div></div>'
    )
