#!/usr/bin/env python3
"""Offline PR-review escape aggregation and session/skill joins for /debrief."""
import datetime
import os
import sys
from collections import Counter, defaultdict

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from debrief_common import canon_skill, read_json, safe_float, safe_int, safe_key  # noqa: E402
from debrief_github import extract_first_review_at, normalize_pr_node, parse_iso_epoch  # noqa: E402
from debrief_repos import session_matches_repo_slug  # noqa: E402

CATEGORY_HINTS = {
    "evidence-overclaim": "PR descriptions or docs overstated what the code or tests actually proved — re-check every count, path, and test claim against HEAD before pushing",
    "false-green-proof": "tests passed even when the fix was broken — add negative/mutation checks that fail if reverted and exercise the real production path",
    "runtime-proof-gap": "separate CI-pending review timing from true missing local proof; attach executed local run output",
    "missing-proof": "PR shipped without local execution evidence — run focused tests locally and attach exact pass counts before pushing",
    "generated-drift-risk": "committed generated files drifted from their generators — add a sync/drift guard test and regenerate before pushing",
    "contract-mismatch": "published docs, schemas, or CLI contracts drifted from the code — diff contract files against your implementation before pushing",
    "missing-coverage": "new branches or edge cases shipped without tests — add a focused unit test for every new branch and guard before pushing",
    "rollback-risk": "verify backward-compatible deploy/rollback guards when changing schema or DDL",
    "wrong-aggregation": "pin multi-label/partition aggregation semantics with adversarial unit fixtures",
    "scope-smuggling": "PR diff included files or changes missing from the PR summary — compare git diff --stat against the PR description at HEAD",
    "wording-loophole": "review rule/doc changes for silent skip or fail-open loopholes",
    "redaction-bypass": "secrets, tokens, or local user paths bypassed sanitization — route all untrusted error/path text through the shared sanitizer and add regression tests",
    "misclassification": "classifier mislabeled edge-case inputs — pin positive and negative boundary fixtures in unit tests before pushing",
    "security-bypass": "injection, path-traversal, or secret-leak checks had a gap — add negative security tests covering untrusted inputs",
    "correctness-boundary": "off-by-one, rounding, or clock-skew edge cases slipped through — add boundary-value unit tests around every threshold",
}


def session_has_pr_join_signal(meta):
    """Return True when a session has any branch, commit, or PR-ref signal joinable to PRs."""
    if not isinstance(meta, dict):
        return False
    for raw_br in [meta.get("branch")] + list(meta.get("branches") or []):
        br = str(raw_br or "").strip()
        if br and br not in ("main", "master", "HEAD"):
            return True
    for raw_cm in [meta.get("commit")] + list(meta.get("commits") or []):
        cm = str(raw_cm or "").strip()
        if len(cm) >= 7:
            return True
    for pref in (meta.get("pr_refs") or []):
        if isinstance(pref, dict) and safe_int(pref.get("number"), 0) > 0:
            return True
    return False


def _pr_first_review_epoch(pr):
    ts = str(pr.get("first_review_at") or "").strip()
    ep = parse_iso_epoch(ts) if ts else 0.0
    if ep > 0.0:
        return ep
    derived = extract_first_review_at(pr.get("reviews"), pr.get("threads"))
    return parse_iso_epoch(derived) if derived else 0.0


def _iso_week_from_ts(raw):
    """Return UTC ISO week key 'YYYY-Www' from an ISO timestamp or YYYY-MM-DD date string, or ''."""
    s = str(raw or "").strip()
    if not s:
        return ""
    if len(s) == 10 and s[4:5] == "-" and s[7:8] == "-":
        try:
            d = datetime.date.fromisoformat(s)
            iso_y, iso_w, _ = d.isocalendar()
            return f"{iso_y:04d}-W{iso_w:02d}"
        except ValueError:
            return ""
    try:
        dt = datetime.datetime.fromisoformat(s.replace("Z", "+00:00"))
        if dt.tzinfo is None:
            dt = dt.replace(tzinfo=datetime.timezone.utc)
        else:
            dt = dt.astimezone(datetime.timezone.utc)
        iso_y, iso_w, _ = dt.isocalendar()
        return f"{iso_y:04d}-W{iso_w:02d}"
    except ValueError:
        pass
    ep = parse_iso_epoch(s)
    if ep > 0.0:
        dt = datetime.datetime.fromtimestamp(ep, tz=datetime.timezone.utc)
        iso_y, iso_w, _ = dt.isocalendar()
        return f"{iso_y:04d}-W{iso_w:02d}"
    return ""


def _pr_event_iso_week(pr):
    """Return ISO week key 'YYYY-Www' for a PR from merged_at, created_at, or updated_at."""
    for field in ("merged_at", "created_at", "updated_at"):
        wk = _iso_week_from_ts(pr.get(field))
        if wk:
            return wk
    return ""


def _session_first_epoch(meta):
    if not isinstance(meta, dict):
        return 0.0
    ep = safe_float(meta.get("first_epoch"), 0.0)
    if ep > 0.0:
        return ep
    return parse_iso_epoch(meta.get("first_ts"))


def _canon_pr_key(pr):
    repo = str(pr.get("repo") or "").strip().lower()
    num = safe_int(pr.get("number"), 0)
    return f"{repo}#{num}" if repo else f"#{num}"


def _session_matches_repo(meta, repo_slug, require_project=False, ambiguous_repo_names=None):
    """Return True when session project/workspaces match the PR's repository name."""
    return session_matches_repo_slug(
        meta,
        repo_slug,
        require_project=require_project,
        ambiguous_repo_names=ambiguous_repo_names,
    )


def _format_pr_refs(pr_entries, multi_repo=False, short_counts=None, limit=8):
    """Format sorted PR references as 'short_repo#N' (multi-repo) or '#N' (single-repo)."""
    sc = short_counts or {}
    ordered = sorted(pr_entries, key=lambda x: (x[1], x[0].lower()))
    out = []
    seen = set()
    for repo_slug, num in ordered:
        r = str(repo_slug or "").strip()
        if multi_repo and r:
            short = r.split("/")[-1].strip() or r
            prefix = r if sc.get(short.lower(), 0) > 1 else short
            lbl = f"{prefix}#{num}"
        else:
            lbl = f"#{num}"
        if lbl not in seen:
            seen.add(lbl)
            out.append(lbl)
        if len(out) >= limit:
            break
    return out


def _finalize_category_rows(by_cat, multi_repo=False, short_counts=None, limit=15):
    rows = []
    for cat, d in sorted(
        by_cat.items(),
        key=lambda kv: (-(kv[1]["p0"] * 5 + kv[1]["p1"] * 3 + kv[1]["p2"]), -kv[1]["ungraded"], kv[0]),
    ):
        repo_counts = d.get("repo_counts") or {}
        rows.append({
            "category": cat,
            "p0": d["p0"],
            "p1": d["p1"],
            "p2": d["p2"],
            "ungraded": d["ungraded"],
            "repeat": d["repeat"],
            "prs": sorted(d["prs"])[:8],
            "pr_refs": _format_pr_refs(d["pr_entries"], multi_repo=multi_repo, short_counts=short_counts, limit=8),
            "files": [p for p, _ in d["paths"].most_common(3)],
            "repos": sorted(d["repos"], key=lambda r: (-safe_int(repo_counts.get(r), 0), r)),
            "hint": CATEGORY_HINTS.get(cat, "add a pre-push check or skill rule targeting this defect class"),
        })
    return rows[:limit]


def _finalize_per_skill(by_skill_prs):
    out = {}
    for sk, pr_map in sorted(by_skill_prs.items()):
        cats_ctr = Counter()
        for v in pr_map.values():
            cats_ctr.update(v["cats"])
        p0_sum = sum(v["p0"] for v in pr_map.values())
        p1_sum = sum(v["p1"] for v in pr_map.values())
        p2_sum = sum(v["p2"] for v in pr_map.values())
        out[sk] = {
            "prs": len(pr_map),
            "real_p0": p0_sum,
            "real_p1": p1_sum,
            "real_p2": p2_sum,
            "escaped_p0": p0_sum,
            "escaped_p1": p1_sum,
            "timing_p1": sum(v["timing_p1"] for v in pr_map.values()),
            "top_categories": dict(cats_ctr.most_common(4)),
        }
    return out


def _match_pr_sessions(
    pr,
    metas_by_branch,
    metas_by_commit8,
    metas_by_commit7=None,
    metas_by_repo_pr=None,
    metas_by_pr_num=None,
    ambiguous_repo_names=None,
):
    """Join a PR record to local Stage 1 sessions by branch, commit SHA, or PR ref."""
    matched = {}
    repo_slug = str(pr.get("repo") or "").strip()
    br = str(pr.get("branch") or "").strip()
    if br and br not in ("main", "master", "HEAD"):
        for m in metas_by_branch.get(br, []):
            if _session_matches_repo(
                m,
                repo_slug,
                require_project=bool(repo_slug),
                ambiguous_repo_names=ambiguous_repo_names,
            ):
                matched[(m["harness"], m["id"])] = m
    for sha in pr.get("commits") or []:
        s = str(sha or "").strip().lower()
        if len(s) >= 8:
            for m in metas_by_commit8.get(s[:8], []):
                matched[(m["harness"], m["id"])] = m
        if metas_by_commit7 and len(s) >= 7:
            for m in metas_by_commit7.get(s[:7], []):
                matched[(m["harness"], m["id"])] = m
    pr_num = safe_int(pr.get("number"), 0)
    if pr_num > 0:
        if repo_slug and metas_by_repo_pr:
            for m in metas_by_repo_pr.get((repo_slug.lower(), pr_num), []):
                matched[(m["harness"], m["id"])] = m
        if metas_by_pr_num:
            for m in metas_by_pr_num.get(pr_num, []):
                if _session_matches_repo(
                    m,
                    repo_slug,
                    require_project=bool(repo_slug),
                    ambiguous_repo_names=ambiguous_repo_names,
                ):
                    matched[(m["harness"], m["id"])] = m
    return list(matched.values())


def review_escape_stats(paths, metas=None, since_epoch=0.0, active_github_repos=None, since_str=""):
    """Aggregate offline PR-review snapshots and join to local sessions/skills."""
    valid_paths = [p for p in (paths or []) if p and os.path.isfile(p)]
    if not valid_paths:
        return None
    min_week = _iso_week_from_ts(since_str)

    prs, sources, seen_pr_keys = [], [], set()
    synced_repos_all = set()
    for path in valid_paths:
        raw = read_json(path)
        if not raw:
            continue
        sources.append(path)
        items = raw.get("prs") if isinstance(raw, dict) else (raw if isinstance(raw, list) else [])
        repo_hint = str(raw.get("repo") or "").strip() if isinstance(raw, dict) else ""
        if repo_hint:
            synced_repos_all.add(repo_hint)
        for pr in items or []:
            if not isinstance(pr, dict):
                continue
            if "reviewThreads" in pr or "headRefName" in pr:
                pr = normalize_pr_node(pr, repo_slug=pr.get("repo") or repo_hint)
            if repo_hint and not pr.get("repo"):
                pr = {**pr, "repo": repo_hint}
            pr_repo = str(pr.get("repo") or repo_hint).strip()
            if pr_repo:
                synced_repos_all.add(pr_repo)
            upd = parse_iso_epoch(pr.get("updated_at") or pr.get("created_at"))
            if since_epoch and upd and upd < since_epoch:
                continue
            key = (pr_repo.lower(), safe_int(pr.get("number"), 0))
            if key in seen_pr_keys:
                continue
            seen_pr_keys.add(key)
            prs.append(pr)

    if not prs and not sources:
        return None

    # Compute short repo names shared across >=2 distinct slugs/orgs so
    # deleted/unresolved paths fail closed rather than joining to the wrong org.
    short_to_slugs = defaultdict(set)
    for raw_slug in list(synced_repos_all) + list(active_github_repos or ()):
        sl = str(raw_slug or "").strip().lower()
        if not sl:
            continue
        short = sl.split("/")[-1].strip()
        if short:
            short_to_slugs[short].add(sl)
    ambiguous_repo_names = {short for short, slugs in short_to_slugs.items() if len(slugs) >= 2}

    metas_by_branch = defaultdict(list)
    metas_by_commit8 = defaultdict(list)
    metas_by_commit7 = defaultdict(list)
    metas_by_repo_pr = defaultdict(list)
    metas_by_pr_num = defaultdict(list)
    harness_total_sessions = Counter()
    harness_joinable_sessions = Counter()
    for m in (metas or {}).values():
        if not isinstance(m, dict):
            continue
        h = str(m.get("harness") or "unknown")
        harness_total_sessions[h] += 1
        if session_has_pr_join_signal(m):
            harness_joinable_sessions[h] += 1
        seen_br = set()
        for raw_br in [m.get("branch")] + list(m.get("branches") or []):
            br = str(raw_br or "").strip()
            if br and br not in ("main", "master", "HEAD") and br not in seen_br:
                seen_br.add(br)
                metas_by_branch[br].append(m)
        seen_c8, seen_c7 = set(), set()
        for raw_cm in [m.get("commit")] + list(m.get("commits") or []):
            cm = str(raw_cm or "").strip().lower()
            if len(cm) >= 8:
                c8 = cm[:8]
                if c8 not in seen_c8:
                    seen_c8.add(c8)
                    metas_by_commit8[c8].append(m)
            elif len(cm) == 7:
                if cm not in seen_c7:
                    seen_c7.add(cm)
                    metas_by_commit7[cm].append(m)
        seen_rpr, seen_pnum = set(), set()
        for pref in (m.get("pr_refs") or []):
            if not isinstance(pref, dict):
                continue
            pnum = safe_int(pref.get("number"), 0)
            if pnum <= 0:
                continue
            prepo = str(pref.get("repo") or "").strip().lower()
            if prepo:
                rk = (prepo, pnum)
                if rk not in seen_rpr:
                    seen_rpr.add(rk)
                    metas_by_repo_pr[rk].append(m)
            elif pnum not in seen_pnum:
                seen_pnum.add(pnum)
                metas_by_pr_num[pnum].append(m)

    prs_reviewed = prs_real_escape = prs_serious_escape = prs_multi_round = prs_repeat_p1 = 0
    prs_repeat_p1_real = prs_repeat_p1_timing = 0
    real_p0 = real_p1 = real_p2 = real_ungraded = timing_p1 = 0
    repeat_p1_real = repeat_p1_timing = 0
    threads_total = threads_unanswered = threads_unresolved_merged = 0
    joined_prs = unjoined_prs = unblamed_escape_prs = post_review_sessions_excluded = 0

    def _new_cat_bucket():
        return {"p0": 0, "p1": 0, "p2": 0, "ungraded": 0, "repeat": 0, "prs": set(), "pr_entries": set(), "paths": Counter(), "repos": set(), "repo_counts": Counter()}

    def _new_repo_bucket():
        return {
            "prs_total": 0,
            "prs_reviewed": 0,
            "prs_real_escape": 0,
            "prs_serious_escape": 0,
            "prs_multi_round": 0,
            "prs_repeat_p1": 0,
            "prs_repeat_p1_real": 0,
            "prs_repeat_p1_timing": 0,
            "real_p0": 0,
            "real_p1": 0,
            "real_p2": 0,
            "real_ungraded": 0,
            "timing_p1": 0,
            "repeat_p1_real": 0,
            "repeat_p1_timing": 0,
            "threads_total": 0,
            "threads_unanswered": 0,
            "threads_unresolved_merged": 0,
            "joined_prs": 0,
            "unjoined_prs": 0,
            "by_reviewer": Counter(),
            "by_cat": defaultdict(_new_cat_bucket),
            "by_skill_prs": defaultdict(dict),
        }

    by_reviewer = Counter()
    by_cat = defaultdict(_new_cat_bucket)
    by_repo_acc = defaultdict(_new_repo_bucket)
    by_timing_cat = Counter()
    by_harness_prs = defaultdict(dict)
    by_skill_prs = defaultdict(dict)
    harness_joined_prs = defaultdict(set)
    per_session = defaultdict(lambda: {
        "joined_prs": set(),
        "blamed_prs": set(),
        "post_review_prs": set(),
        "pr_escapes": {},
    })
    top_repeat = []
    reviewed_repos = set()
    weekly_serious_by_repo = defaultdict(lambda: defaultdict(int))
    weekly_timing_noise = Counter()

    for pr in prs:
        rslug = str(pr.get("repo") or "").strip()
        r_acc = by_repo_acc[rslug] if rslug else None
        if r_acc is not None:
            r_acc["prs_total"] += 1
        revs = pr.get("reviews") or []
        threads = pr.get("threads") or []
        if not revs and not threads:
            continue
        prs_reviewed += 1
        if rslug:
            reviewed_repos.add(rslug)
            r_acc["prs_reviewed"] += 1
        if len(revs) >= 2:
            prs_multi_round += 1
            if r_acc is not None:
                r_acc["prs_multi_round"] += 1
        for r in revs:
            rsrc = r.get("reviewer_source") or "human"
            by_reviewer[rsrc] += 1
            if r_acc is not None:
                r_acc["by_reviewer"][rsrc] += 1

        pr_real_p0 = pr_real_p1 = pr_real_p2 = pr_real_ungraded = pr_timing_p1 = 0
        pr_rep_real = pr_rep_timing = 0
        pr_real_cats = Counter()
        has_changes_requested = any(str(r.get("state") or "").upper() == "CHANGES_REQUESTED" for r in revs)

        def _rec_cat(bucket, cat_key, field_key, t_path, is_rep_flag):
            cb = bucket[cat_key]
            cb[field_key] += 1
            cb["prs"].add(pr["number"])
            cb["pr_entries"].add((rslug, pr["number"]))
            if t_path:
                cb["paths"][t_path] += 1
            if rslug:
                cb["repos"].add(rslug)
                if field_key in ("p0", "p1", "p2"):
                    cb["repo_counts"][rslug] += 1
            if is_rep_flag:
                cb["repeat"] += 1

        for t in threads:
            threads_total += 1
            if r_acc is not None:
                r_acc["threads_total"] += 1
            if safe_int(t.get("reply_count"), 0) == 0:
                threads_unanswered += 1
                if r_acc is not None:
                    r_acc["threads_unanswered"] += 1
            if str(pr.get("state") or "").upper() == "MERGED" and not t.get("is_resolved"):
                threads_unresolved_merged += 1
                if r_acc is not None:
                    r_acc["threads_unresolved_merged"] += 1
            sev = str(t.get("severity") or "ungraded").upper()
            cat = str(t.get("category") or "general").lower()
            is_noise = bool(t.get("is_timing_noise"))
            is_rep = bool(t.get("is_repeat"))
            is_adv = bool(t.get("is_advisory"))
            if not revs:
                tsrc = t.get("reviewer_source") or "human"
                by_reviewer[tsrc] += 1
                if r_acc is not None:
                    r_acc["by_reviewer"][tsrc] += 1

            if is_noise:
                timing_p1 += 1
                pr_timing_p1 += 1
                if r_acc is not None:
                    r_acc["timing_p1"] += 1
                by_timing_cat[cat] += 1
                if is_rep:
                    repeat_p1_timing += 1
                    pr_rep_timing += 1
                    if r_acc is not None:
                        r_acc["repeat_p1_timing"] += 1
                continue

            t_path = os.path.basename(str(t.get("path") or "").strip().rstrip("/"))
            if sev == "P0":
                real_p0 += 1
                pr_real_p0 += 1
                if r_acc is not None:
                    r_acc["real_p0"] += 1
                    _rec_cat(r_acc["by_cat"], cat, "p0", t_path, is_rep)
                _rec_cat(by_cat, cat, "p0", t_path, is_rep)
                pr_real_cats[cat] += 1
                if is_rep:
                    repeat_p1_real += 1
                    pr_rep_real += 1
                    if r_acc is not None:
                        r_acc["repeat_p1_real"] += 1
            elif sev == "P1":
                real_p1 += 1
                pr_real_p1 += 1
                if r_acc is not None:
                    r_acc["real_p1"] += 1
                    _rec_cat(r_acc["by_cat"], cat, "p1", t_path, is_rep)
                _rec_cat(by_cat, cat, "p1", t_path, is_rep)
                pr_real_cats[cat] += 1
                if is_rep:
                    repeat_p1_real += 1
                    pr_rep_real += 1
                    if r_acc is not None:
                        r_acc["repeat_p1_real"] += 1
            elif sev == "P2" and not is_adv:
                real_p2 += 1
                pr_real_p2 += 1
                if r_acc is not None:
                    r_acc["real_p2"] += 1
                    _rec_cat(r_acc["by_cat"], cat, "p2", t_path, is_rep)
                _rec_cat(by_cat, cat, "p2", t_path, is_rep)
                pr_real_cats[cat] += 1
            elif sev == "UNGRADED" and not is_adv:
                real_ungraded += 1
                pr_real_ungraded += 1
                if r_acc is not None:
                    r_acc["real_ungraded"] += 1
                    _rec_cat(r_acc["by_cat"], cat, "ungraded", t_path, is_rep)
                _rec_cat(by_cat, cat, "ungraded", t_path, is_rep)
                pr_real_cats[cat] += 1

        rev_p1_rounds = sum(1 for r in revs if safe_int((r.get("counts") or {}).get("P1"), 0) > 0)
        has_rep_p1 = (pr_rep_real + pr_rep_timing) > 0 or rev_p1_rounds >= 2
        if pr_real_p0 + pr_real_p1 + pr_real_p2 + pr_real_ungraded > 0 or has_changes_requested:
            prs_real_escape += 1
            if r_acc is not None:
                r_acc["prs_real_escape"] += 1
        if pr_real_p0 + pr_real_p1 > 0:
            prs_serious_escape += 1
            if r_acc is not None:
                r_acc["prs_serious_escape"] += 1
        pr_week = _pr_event_iso_week(pr)
        if pr_week and (not min_week or pr_week >= min_week):
            pr_serious = pr_real_p0 + pr_real_p1
            w_repo = rslug or ("workspace" if pr_serious > 0 else "")
            if w_repo:
                weekly_serious_by_repo[pr_week][w_repo] += pr_serious
            if pr_timing_p1 > 0:
                weekly_timing_noise[pr_week] += pr_timing_p1
            elif pr_week not in weekly_timing_noise:
                weekly_timing_noise[pr_week] = 0
        if has_rep_p1:
            prs_repeat_p1 += 1
            if r_acc is not None:
                r_acc["prs_repeat_p1"] += 1
            if pr_rep_real > 0:
                prs_repeat_p1_real += 1
                if r_acc is not None:
                    r_acc["prs_repeat_p1_real"] += 1
            elif pr_rep_timing > 0:
                prs_repeat_p1_timing += 1
                if r_acc is not None:
                    r_acc["prs_repeat_p1_timing"] += 1
            top_repeat.append({
                "repo": pr.get("repo") or "",
                "number": pr["number"],
                "state": pr.get("state") or "",
                "review_rounds": len(revs),
                "real_p1": pr_real_p1,
                "timing_p1": pr_timing_p1,
                "repeat_real": pr_rep_real,
                "repeat_timing": pr_rep_timing,
                "categories": [c for c, _ in pr_real_cats.most_common(3)],
            })

        matched = _match_pr_sessions(
            pr,
            metas_by_branch,
            metas_by_commit8,
            metas_by_commit7=metas_by_commit7,
            metas_by_repo_pr=metas_by_repo_pr,
            metas_by_pr_num=metas_by_pr_num,
            ambiguous_repo_names=ambiguous_repo_names,
        )
        if matched:
            joined_prs += 1
            if r_acc is not None:
                r_acc["joined_prs"] += 1
            pr_key = _canon_pr_key(pr)
            pr_has_escape = pr_real_p0 + pr_real_p1 + pr_real_p2 + pr_real_ungraded > 0 or has_changes_requested
            first_rev_ep = _pr_first_review_epoch(pr)
            blame_sessions, post_review_sessions = [], []
            for m in matched:
                sess_ep = _session_first_epoch(m)
                if first_rev_ep > 0.0 and sess_ep > 0.0 and sess_ep > first_rev_ep:
                    post_review_sessions.append(m)
                else:
                    blame_sessions.append(m)

            post_review_sessions_excluded += len(post_review_sessions)
            if pr_has_escape and not blame_sessions:
                unblamed_escape_prs += 1

            for m in post_review_sessions:
                h = str(m.get("harness") or "unknown")
                skey = safe_key(h, m.get("id"))
                ps_row = per_session[skey]
                ps_row["joined_prs"].add(pr_key)
                ps_row["post_review_prs"].add(pr_key)
                harness_joined_prs[h].add(pr_key)

            pr_escape_rec = {
                "pr_key": pr_key,
                "p0": pr_real_p0,
                "p1": pr_real_p1,
                "p2": pr_real_p2,
                "has_escape": pr_has_escape,
                "cats": dict(pr_real_cats),
            }
            for m in blame_sessions:
                h = str(m.get("harness") or "unknown")
                skey = safe_key(h, m.get("id"))
                ps_row = per_session[skey]
                ps_row["joined_prs"].add(pr_key)
                ps_row["blamed_prs"].add(pr_key)
                harness_joined_prs[h].add(pr_key)
                if pr_has_escape or (pr_real_p0 + pr_real_p1 + pr_real_p2 > 0):
                    ps_row["pr_escapes"][pr_key] = pr_escape_rec
                by_harness_prs[h][pr_key] = {
                    "p0": pr_real_p0,
                    "p1": pr_real_p1,
                    "p2": pr_real_p2,
                    "has_escape": pr_has_escape,
                    "has_rep_p1": has_rep_p1,
                }
                for sk in (m.get("skill_loads") or m.get("skills") or []):
                    csk = canon_skill(sk)
                    if csk:
                        sk_rec = {
                            "p0": pr_real_p0,
                            "p1": pr_real_p1,
                            "p2": pr_real_p2,
                            "timing_p1": pr_timing_p1,
                            "cats": pr_real_cats,
                        }
                        by_skill_prs[csk][pr_key] = sk_rec
                        if r_acc is not None:
                            r_acc["by_skill_prs"][csk][pr_key] = sk_rec
        else:
            unjoined_prs += 1
            if r_acc is not None:
                r_acc["unjoined_prs"] += 1

    sorted_rev_repos = sorted(reviewed_repos)
    unanswered_repos = sorted(
        (
            rslug
            for rslug in sorted_rev_repos
            if by_repo_acc[rslug]["threads_unanswered"] > 0
            or by_repo_acc[rslug]["threads_unresolved_merged"] > 0
        ),
        key=lambda r: (
            -by_repo_acc[r]["threads_unanswered"],
            -by_repo_acc[r]["threads_unresolved_merged"],
            r,
        ),
    )
    multi_repo = len(sorted_rev_repos) > 1
    short_counts = Counter(r.split("/")[-1].strip().lower() for r in sorted_rev_repos)
    cat_rows = _finalize_category_rows(by_cat, multi_repo=multi_repo, short_counts=short_counts, limit=15)

    by_harness_out = {}
    for h, pr_map in sorted(by_harness_prs.items()):
        p0_sum = sum(v["p0"] for v in pr_map.values())
        p1_sum = sum(v["p1"] for v in pr_map.values())
        p2_sum = sum(v["p2"] for v in pr_map.values())
        by_harness_out[h] = {
            "prs": len(pr_map),
            "real_escape_prs": sum(1 for v in pr_map.values() if v["has_escape"]),
            "real_p0": p0_sum,
            "real_p1": p1_sum,
            "real_p2": p2_sum,
            "escaped_p0": p0_sum,
            "escaped_p1": p1_sum,
            "repeat_p1_prs": sum(1 for v in pr_map.values() if v["has_rep_p1"]),
            "joinable_sessions": harness_joinable_sessions.get(h, 0),
            "pr_join_coverage": "available",
        }

    per_skill_out = _finalize_per_skill(by_skill_prs)

    by_repo_out = {}
    for rslug in sorted_rev_repos:
        ra = by_repo_acc[rslug]
        r_rev = ra["prs_reviewed"]
        r_multi = ra["prs_multi_round"]
        r_th = ra["threads_total"]
        by_repo_out[rslug] = {
            "repo": rslug,
            "short_name": rslug.split("/")[-1].strip() or rslug,
            "kpis": {
                "prs_total": ra["prs_total"],
                "prs_reviewed": r_rev,
                "prs_with_real_escapes": ra["prs_real_escape"],
                "prs_with_serious_escapes": ra["prs_serious_escape"],
                "clean_prs_pct": round(100.0 * (r_rev - ra["prs_serious_escape"]) / r_rev, 1) if r_rev else None,
                "escape_rate_pct": round(100.0 * ra["prs_real_escape"] / r_rev, 1) if r_rev else None,
                "prs_multi_round": r_multi,
                "prs_with_repeat_p1": ra["prs_repeat_p1"],
                "prs_with_repeat_p1_real": ra["prs_repeat_p1_real"],
                "prs_with_repeat_p1_timing": ra["prs_repeat_p1_timing"],
                "repeat_p1_rate_pct": round(100.0 * ra["prs_repeat_p1"] / r_multi, 1) if r_multi else None,
                "real_p0": ra["real_p0"],
                "real_p1": ra["real_p1"],
                "real_p2": ra["real_p2"],
                "real_ungraded": ra["real_ungraded"],
                "timing_noise_p1": ra["timing_p1"],
                "repeat_p1_real": ra["repeat_p1_real"],
                "repeat_p1_timing": ra["repeat_p1_timing"],
                "threads_total": r_th,
                "threads_unanswered": ra["threads_unanswered"],
                "unanswered_pct": round(100.0 * ra["threads_unanswered"] / r_th, 1) if r_th else None,
                "threads_unresolved_on_merged": ra["threads_unresolved_merged"],
                "joined_prs": ra["joined_prs"],
                "unjoined_prs": ra["unjoined_prs"],
            },
            "by_reviewer_source": dict(ra["by_reviewer"].most_common()),
            "by_category": _finalize_category_rows(ra["by_cat"], multi_repo=False, limit=15),
            "per_skill": _finalize_per_skill(ra["by_skill_prs"]),
        }

    # Build explicit coverage metadata for active vs synced GitHub repos
    if active_github_repos is not None:
        active_list = sorted({str(r).strip() for r in active_github_repos if str(r or "").strip()})
        synced_low = {s.lower() for s in synced_repos_all}
        synced_active = [r for r in active_list if r.lower() in synced_low]
        missing_active = [r for r in active_list if r.lower() not in synced_low]
    else:
        active_list = sorted(synced_repos_all)
        synced_active = list(active_list)
        missing_active = []
    coverage = {
        "active_github_repos": active_list,
        "synced_github_repos": synced_active,
        "missing_github_repos": missing_active,
        "synced_count": len(synced_active),
        "active_count": len(active_list),
    }

    per_session_out = {}
    for skey, ps in sorted(per_session.items()):
        pe_list = [ps["pr_escapes"][k] for k in sorted(ps["pr_escapes"])]
        p0_sum = sum(v["p0"] for v in pe_list)
        p1_sum = sum(v["p1"] for v in pe_list)
        p2_sum = sum(v["p2"] for v in pe_list)
        per_session_out[skey] = {
            "prs": len(ps["joined_prs"]),
            "blamed_prs": len(ps["blamed_prs"]),
            "post_review_prs": len(ps["post_review_prs"]),
            "real_escape_prs": sum(1 for v in pe_list if v["has_escape"]),
            "real_p0": p0_sum,
            "real_p1": p1_sum,
            "real_p2": p2_sum,
            "escaped_p0": p0_sum,
            "escaped_p1": p1_sum,
            "pr_escapes": pe_list,
            "escaped_pr_keys": [v["pr_key"] for v in pe_list],
        }

    all_harnesses = set(harness_total_sessions) | set(by_harness_out) | set(harness_joined_prs)
    harness_join_coverage = {}
    for h in sorted(all_harnesses):
        total_s = harness_total_sessions.get(h, 0)
        joinable_s = harness_joinable_sessions.get(h, 0)
        joined_pr_n = len(harness_joined_prs.get(h, ()))
        avail = (joinable_s > 0) or (joined_pr_n > 0)
        bh = by_harness_out.get(h)
        harness_join_coverage[h] = {
            "total_sessions": total_s,
            "joinable_sessions": joinable_s,
            "joined_prs": joined_pr_n,
            "pr_join_coverage": "available" if avail else "unavailable",
            "escaped_p0": (bh["escaped_p0"] if bh else 0) if avail else None,
            "escaped_p1": (bh["escaped_p1"] if bh else 0) if avail else None,
        }

    top_repeat.sort(key=lambda r: (-(r["repeat_real"] * 3 + r["repeat_timing"] + r["review_rounds"]), -r["number"]))
    weekly_serious_out = {
        wk: {r: int(cnt) for r, cnt in sorted(repo_map.items())}
        for wk, repo_map in sorted(weekly_serious_by_repo.items())
    }
    weekly_timing_out = {
        wk: int(cnt)
        for wk, cnt in sorted(weekly_timing_noise.items())
        if wk in weekly_serious_out
    }
    return {
        "sources": sources,
        "repos": sorted_rev_repos,
        "unanswered_repos": unanswered_repos,
        "by_repo": by_repo_out,
        "weekly_serious_by_repo": weekly_serious_out,
        "weekly_timing_noise_p1": weekly_timing_out,
        "coverage": coverage,
        "prs_total": len(prs),
        "prs_reviewed": prs_reviewed,
        "prs_with_real_escapes": prs_real_escape,
        "prs_with_serious_escapes": prs_serious_escape,
        "clean_prs_pct": round(100.0 * (prs_reviewed - prs_serious_escape) / prs_reviewed, 1) if prs_reviewed else None,
        "escape_rate_pct": round(100.0 * prs_real_escape / prs_reviewed, 1) if prs_reviewed else None,
        "prs_multi_round": prs_multi_round,
        "prs_with_repeat_p1": prs_repeat_p1,
        "prs_with_repeat_p1_real": prs_repeat_p1_real,
        "prs_with_repeat_p1_timing": prs_repeat_p1_timing,
        "repeat_p1_rate_pct": round(100.0 * prs_repeat_p1 / prs_multi_round, 1) if prs_multi_round else None,
        "real_p0": real_p0, "real_p1": real_p1, "real_p2": real_p2, "real_ungraded": real_ungraded,
        "timing_noise_p1": timing_p1,
        "repeat_p1_real": repeat_p1_real, "repeat_p1_timing": repeat_p1_timing,
        "threads_total": threads_total, "threads_unanswered": threads_unanswered,
        "unanswered_pct": round(100.0 * threads_unanswered / threads_total, 1) if threads_total else None,
        "threads_unresolved_on_merged": threads_unresolved_merged,
        "joined_prs": joined_prs, "unjoined_prs": unjoined_prs,
        "unblamed_escape_prs": unblamed_escape_prs,
        "post_review_sessions_excluded": post_review_sessions_excluded,
        "by_reviewer_source": dict(by_reviewer.most_common()),
        "by_category": cat_rows[:15],
        "by_timing_noise_category": dict(by_timing_cat.most_common()),
        "by_harness": by_harness_out,
        "harness_join_coverage": harness_join_coverage,
        "per_skill": per_skill_out,
        "per_session": per_session_out,
        "top_repeat_prs": top_repeat[:10],
    }
