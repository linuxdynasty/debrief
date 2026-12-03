#!/usr/bin/env python3
"""Git change-point / post-edit attribution for skills and hooks in /debrief.

Prevents long-window (30d / --all-time) averages from firing stale MODIFY
recommendations for skills or hooks the user already improved mid-window.
"""
import datetime
import math
import os
import subprocess

from debrief_common import canon_skill, safe_float, safe_int, ts_to_epoch
from debrief_format import html_escape as _e
from debrief_hook_health import session_hook_problems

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
    target = os.path.abspath(path)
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


def _git_pre_edit_bytes(file_path, full_sha):
    """Read byte length of file_path at <full_sha>^ via git show; return None on failure."""
    if not (file_path and full_sha):
        return None
    fdir = os.path.dirname(os.path.abspath(file_path))
    if not os.path.isdir(fdir):
        return None
    try:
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


def _edit_info(path, skill_md_path=None):
    ep, sha, full_sha = _git_last_edit(path)
    if ep is not None:
        info = {"edited_epoch": ep, "edited_at": _iso_utc(ep), "edited_sha": sha, "source": "git"}
        if skill_md_path and full_sha:
            pre_bytes = _git_pre_edit_bytes(skill_md_path, full_sha)
            if pre_bytes is not None:
                info["pre_edit_bytes"] = pre_bytes
        return info
    try:
        mt = _latest_mtime(path)
        if mt is not None:
            return {"edited_epoch": mt, "edited_at": _iso_utc(mt), "edited_sha": None, "source": "mtime"}
    except OSError:
        pass
    return None


def _scan_skill_files(skills_dirs, repo_paths):
    """Discover canonical skill -> SKILL.md path across explicit skills_dirs and repos."""
    found = {}
    roots = list(skills_dirs or [])
    env_dirs = os.environ.get("DEBRIEF_SKILLS_DIRS", "")
    if env_dirs and not roots:
        roots.extend(p for p in env_dirs.split(os.pathsep) if p)
    for rp in repo_paths or []:
        if rp and os.path.isdir(os.path.join(rp, "skills")):
            roots.append(os.path.join(rp, "skills"))
    if not roots:
        kit_skills = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..", "skills"))
        if os.path.isdir(kit_skills):
            roots.append(kit_skills)

    for root in roots:
        if not os.path.isdir(root):
            continue
        for dirpath, _, filenames in os.walk(root):
            if "SKILL.md" not in filenames:
                continue
            sk_name = canon_skill(os.path.basename(dirpath))
            if sk_name and sk_name not in found:
                found[sk_name] = os.path.join(dirpath, "SKILL.md")
    return found


def discover_changepoints(skills_dirs=None, repo_paths=None):
    """Discover last-edit timestamps/SHAs for each skill directory and for hooks/."""
    skill_files = _scan_skill_files(skills_dirs, repo_paths)
    skills_cp = {}
    for sk, fp in sorted(skill_files.items()):
        skill_dir = os.path.dirname(fp)
        info = _edit_info(skill_dir, skill_md_path=fp)
        if info:
            skills_cp[sk] = info

    hooks_cp = None
    hook_candidates = []
    for rp in repo_paths or []:
        hd = os.path.join(rp, "hooks")
        if os.path.isdir(hd):
            hook_candidates.append(hd)
    if not hook_candidates:
        kit_hooks = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..", "hooks"))
        if os.path.isdir(kit_hooks):
            hook_candidates.append(kit_hooks)
    for hd in hook_candidates:
        info = _edit_info(hd)
        if info and (hooks_cp is None or info["edited_epoch"] > hooks_cp["edited_epoch"]):
            hooks_cp = info

    return {"skills": skills_cp, "hooks": hooks_cp}


def latest_changepoint_epoch(changepoints, loaded_skills=None):
    """Return the most recent edited_epoch across relevant loaded skills and hooks, or None."""
    if not isinstance(changepoints, dict):
        return None
    skills_map = changepoints.get("skills") or {}
    if loaded_skills is not None:
        relevant = {canon_skill(s) for s in loaded_skills if canon_skill(s)}
        eps = [v["edited_epoch"] for sk, v in skills_map.items() if sk in relevant and v.get("edited_epoch")]
    else:
        eps = [v["edited_epoch"] for v in skills_map.values() if v.get("edited_epoch")]
    hc = changepoints.get("hooks")
    if isinstance(hc, dict) and hc.get("edited_epoch"):
        eps.append(hc["edited_epoch"])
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


def compute_changepoint_impact(metas_values, hook_events, skill_sizes, changepoints, since_epoch=0.0):
    """Split each edited skill (and hooks/) into pre-edit vs post-edit buckets."""
    metas_list = list(metas_values or [])
    if not metas_list or not isinstance(changepoints, dict):
        return {
            "skills": {},
            "hooks": None,
            "summary": {
                "skills_edited_in_window": 0, "improved": 0, "awaiting_data": 0,
                "insufficient_baseline": 0, "unchanged": 0, "regressed": 0,
            },
        }

    epochs = [_session_epoch(m) for m in metas_list if _session_epoch(m) > 0]
    min_ep = min(epochs) if epochs else 0.0
    max_ep = max(epochs) if epochs else 0.0

    # Group sessions & hook events per canonical skill
    by_skill = {}
    for m in metas_list:
        ep = _session_epoch(m)
        for raw_sk in set(m.get("skill_loads") or []):
            sk = canon_skill(raw_sk)
            if sk:
                by_skill.setdefault(sk, []).append((ep, m))

    # Index hook skill-load & nudge-block by skill + timestamp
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
                hook_by_skill.setdefault(sk, []).append((ts_ep, forced))

    skills_out = {}
    counts = {"improved": 0, "awaiting_data": 0, "insufficient_baseline": 0, "unchanged": 0, "regressed": 0}
    for sk, cp in sorted((changepoints.get("skills") or {}).items()):
        ed = cp.get("edited_epoch") or 0.0
        sess_pairs = by_skill.get(sk) or []
        if not sess_pairs:
            continue
        has_pre = any(ep > 0 and ep < ed for ep, _ in sess_pairs)
        has_post = any(ep >= ed for ep, _ in sess_pairs)
        in_window = (ed >= min_ep and ed <= max_ep + 86400) or (since_epoch and ed >= since_epoch)
        if cp.get("source") != "git" and not has_post:
            continue
        if not (has_pre and in_window):
            continue
        pre_s = [m for ep, m in sess_pairs if ep < ed]
        post_s = [m for ep, m in sess_pairs if ep >= ed]
        h_ev = hook_by_skill.get(sk) or []
        pre_hl = sum(1 for t, _ in h_ev if t < ed)
        pre_hf = sum(1 for t, f in h_ev if t < ed and f)
        post_hl = sum(1 for t, _ in h_ev if t >= ed)
        post_hf = sum(1 for t, f in h_ev if t >= ed and f)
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
        counts[verdict] = counts.get(verdict, 0) + 1
        skills_out[sk] = {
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

    hooks_out = None
    hcp = changepoints.get("hooks")
    if isinstance(hcp, dict) and hcp.get("edited_epoch"):
        hed = hcp["edited_epoch"]
        pre_m = [m for m in metas_list if _session_epoch(m) < hed]
        post_m = [m for m in metas_list if _session_epoch(m) >= hed]
        if pre_m and (hed >= min_ep and hed <= max_ep + 86400):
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
            hooks_out = {
                "edited_epoch": hed,
                "edited_at": hcp.get("edited_at"),
                "edited_sha": hcp.get("edited_sha"),
                "harnesses": matched_harnesses,
                "pre": {"sessions": len(pre_matched), "hook_problems_per_session": pre_hb},
                "post": {"sessions": len(post_matched), "hook_problems_per_session": post_hb},
                "verdict": h_verdict,
            }

    return {
        "skills": skills_out,
        "hooks": hooks_out,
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
    if not skills and not hooks:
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
    if hooks:
        lbl, fg = badges.get(hooks["verdict"], (hooks["verdict"].upper(), "var(--ink)"))
        sha = hooks.get("edited_sha") or "mtime"
        dt = str(hooks.get("edited_at") or "")[:10]
        # "prob/s" = hook failures + timeouts + retry loops per session; guard blocks are not counted.
        pre_blk = hooks["pre"].get("hook_problems_per_session")
        post_blk = hooks["post"].get("hook_problems_per_session")
        pre_s = f'{hooks["pre"]["sessions"]:,} sessions · {pre_blk} hook issues/sess' if pre_blk is not None else f'{hooks["pre"]["sessions"]:,} sessions'
        post_s = f'{hooks["post"]["sessions"]:,} sessions · {post_blk} hook issues/sess' if post_blk is not None else f'{hooks["post"]["sessions"]:,} sessions (none yet)'
        h_harnesses = [str(h) for h in (hooks.get("harnesses") or []) if str(h).strip()]
        all_harnesses = {str(h) for h in (agg.get("by_harness") or {}) if str(h).strip()}
        h_scope = (
            f' <span class="meta-sub">({_e(", ".join(h_harnesses))} only)</span>'
            if h_harnesses and (not all_harnesses or set(h_harnesses) < all_harnesses)
            else ""
        )
        rows.append(
            f'<tr><td><strong>hooks/</strong>{h_scope}</td>'
            f'<td><code>{_e(sha)}</code> ({_e(dt)})</td>'
            f'<td class="mono">{_e(pre_s)}</td>'
            f'<td class="mono">{_e(post_s)}</td>'
            f'<td><span class="verdict" style="color:{fg}">{_e(lbl)}</span></td></tr>'
        )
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
