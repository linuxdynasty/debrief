#!/usr/bin/env python3
"""GitHub PR review & papercut sync + universal reviewer parser for /debrief.

Works universally with any GitHub PR reviewer (human reviewers, reviewd,
ChatGPT/Codex connector, Claude, Cursor Bugbot, Copilot, CodeRabbit).
Stores only content-free structured metadata in $DEBRIEF_DATA_DIR/debrief-cache/github/.
"""
import datetime
import json
import os
import re
import shutil
import subprocess
import sys
import time
from collections import defaultdict

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from debrief_common import (  # noqa: E402
    VALID_HARNESSES,
    atomic_write_json,
    canon_skill,
    default_cache_dir,
    read_json,
    resolve_since,
    safe_int,
)
from debrief_meta_index import load_metas_for_window  # noqa: E402
from debrief_repos import (  # noqa: E402
    DEFAULT_MAX_REPOS,
    DEFAULT_MIN_REPO_SESSIONS,
    GITHUB_REMOTE_RE,
    match_deleted_checkout_caches,
    resolve_github_slug as _resolve_github_slug,
    resolve_repos,
)
from debrief_scope import (  # noqa: E402
    filter_metas_by_sessions,
    parse_harnesses_strict,
    parse_session_specs,
    resolve_current_session,
    resolve_window,
)
from debrief_topology import build_session_tree  # noqa: E402

FRESHNESS_TTL_S = 900.0
PAPERCUT_SKILL_RE = re.compile(r"^\s*skill\s*:\s*[`'\"]?([A-Za-z0-9_.:-]+)", re.IGNORECASE | re.MULTILINE)
REVIEWD_TAG_RE = re.compile(r"<!--\s*reviewd:head=([0-9a-f]{7,40})\s*-->", re.I)
STRUCTURED_SEV_CAT_RE = re.compile(
    r"\*\*(P[0-3])\*\*\s*[·|:-]\s*([a-z0-9][a-z0-9_-]{1,40})", re.I
)
BADGE_SEV_RE = re.compile(
    r"(?:img\.shields\.io/badge/|\b)(P[0-3])(?:\s*Badge|\b|\]|\*\*)", re.I
)
WORD_SEV_RE = re.compile(r"\b(critical|blocker|blocking|high|medium|warning|low|nit)\b", re.I)
WORD_NEG_PREFIX_RE = re.compile(
    r"(?:\b(?:not|no|non|never|neither|nor|hardly|barely|without|"
    r"isn['’]?t|aren['’]?t|wasn['’]?t|weren['’]?t)"
    r"(?:\s+(?:a|an|the|really|real|strictly|truly|very|quite|such|much|of|necessarily|actually|currently|considered)){0,3}"
    r"[\s-]+)$",
    re.I,
)
HIGH_BENIGN_SUFFIX_RE = re.compile(
    r"^[\s-]+(?:level|confidence|water|throughput|volume|cardinality|frequency|latency)\b",
    re.I,
)
REPEAT_RE = re.compile(r"\b(repeat(?:ed)?|still unfixed|prior round|from prior)\b", re.I)

TIMING_NOISE_PHRASES = (
    "ci pending",
    "live lanes pending",
    "sandbox has no database",
    "no database in review sandbox",
    "blocked offline",
    "pending in ci",
    "ci shards pending",
    "pending on this head",
    "no observed live",
    "not yet observed",
    "test_dsn",
    "no pg_ctl",
    "ci not green on this head",
    "unrunnable in this sandbox",
    "ci still pending",
    "all ci checks pending",
    "checks are neutral or pending",
    "no test or run evidence observed on this head",
)

PR_GRAPHQL_QUERY = """
query($owner: String!, $name: String!, $cursor: String, $first: Int!) {
  repository(owner: $owner, name: $name) {
    pullRequests(first: $first, after: $cursor, orderBy: {field: UPDATED_AT, direction: DESC}) {
      pageInfo { hasNextPage endCursor }
      nodes {
        number state headRefName createdAt updatedAt mergedAt
        author { login }
        commits(last: 20) { nodes { commit { oid } } }
        reviews(first: 100) {
          pageInfo { hasNextPage endCursor }
          nodes { author { login } state submittedAt commit { oid } body }
        }
        reviewThreads(first: 100) {
          pageInfo { hasNextPage endCursor }
          nodes {
            id isResolved isOutdated path line originalLine
            comments(first: 15) {
              nodes {
                author { login } createdAt
                commit { oid } originalCommit { oid } body
              }
            }
          }
        }
      }
    }
  }
}
"""

PR_MORE_REVIEWS_QUERY = """
query($owner: String!, $name: String!, $num: Int!, $cursor: String!) {
  repository(owner: $owner, name: $name) {
    pullRequest(number: $num) {
      reviews(first: 100, after: $cursor) {
        pageInfo { hasNextPage endCursor }
        nodes { author { login } state submittedAt commit { oid } body }
      }
    }
  }
}
"""

PR_MORE_THREADS_QUERY = """
query($owner: String!, $name: String!, $num: Int!, $cursor: String!) {
  repository(owner: $owner, name: $name) {
    pullRequest(number: $num) {
      reviewThreads(first: 100, after: $cursor) {
        pageInfo { hasNextPage endCursor }
        nodes {
          id isResolved isOutdated path line originalLine
          comments(first: 15) {
            nodes {
              author { login } createdAt
              commit { oid } originalCommit { oid } body
            }
          }
        }
      }
    }
  }
}
"""


def parse_iso_epoch(ts):
    if not ts or not isinstance(ts, str):
        return 0.0
    try:
        return datetime.datetime.fromisoformat(ts.replace("Z", "+00:00")).timestamp()
    except ValueError:
        return 0.0


def resolve_github_slug(repo_path):
    """Return 'owner/name' for a git checkout whose origin is on GitHub, else ''."""
    return _resolve_github_slug(repo_path)


def github_cache_dir(cache_dir=None):
    return os.path.join(cache_dir or default_cache_dir(), "github")


def cache_paths_for_slug(slug, cache_dir=None):
    safe = re.sub(r"[^A-Za-z0-9_.-]+", "__", slug.replace("/", "__"))
    gdir = github_cache_dir(cache_dir)
    return (
        os.path.join(gdir, f"{safe}.reviews.json"),
        os.path.join(gdir, f"{safe}.papercuts.json"),
    )


def discover_cached_github_files(repo_paths, cache_dir=None):
    """Find cached review and papercut files matching --repo checkouts (offline)."""
    reviews, papercuts = [], []
    seen = set()
    for rp in repo_paths or []:
        slug = resolve_github_slug(rp)
        if not slug or slug in seen:
            continue
        seen.add(slug)
        rev_p, pc_p = cache_paths_for_slug(slug, cache_dir)
        if os.path.isfile(rev_p):
            reviews.append(rev_p)
        if os.path.isfile(pc_p):
            papercuts.append(pc_p)
    return reviews, papercuts


def discover_cached_github_files_for_resolved(resolved, cache_dir=None):
    """Find cached review & papercut files for resolved repos plus unambiguous deleted-checkout fallback."""
    if not isinstance(resolved, dict):
        return [], []
    eff_cache = cache_dir or default_cache_dir()
    reviews, papercuts = [], []
    seen_slugs = set()
    seen_shorts = set()
    for rec in resolved.get("repos") or []:
        if not isinstance(rec, dict):
            continue
        slug = str(rec.get("github_slug") or "").strip()
        if not slug and rec.get("path"):
            slug = resolve_github_slug(rec["path"])
        if rec.get("name"):
            seen_shorts.add(str(rec["name"]).strip().lower())
        if not slug or slug.lower() in seen_slugs:
            continue
        seen_slugs.add(slug.lower())
        seen_shorts.add(slug.split("/")[-1].strip().lower())
        rev_p, pc_p = cache_paths_for_slug(slug, eff_cache)
        if os.path.isfile(rev_p):
            reviews.append(rev_p)
        if os.path.isfile(pc_p):
            papercuts.append(pc_p)

    # Deleted-checkout cache fallback: strictly only in auto mode and only on unambiguous 1-match basenames.
    if resolved.get("mode") == "auto":
        unmatched = resolved.get("unmatched_in_window_names") or []
        if unmatched:
            fb_rev, fb_pc = match_deleted_checkout_caches(
                unmatched,
                cache_dir=eff_cache,
                exclude_slugs=seen_slugs,
                exclude_short_names=seen_shorts,
            )
            for p in fb_rev:
                if p not in reviews:
                    reviews.append(p)
            for p in fb_pc:
                if p not in papercuts:
                    papercuts.append(p)
    return reviews, papercuts


def is_cache_fresh(rev_path, requested_days=30, all_time=False, since_str="", now_epoch=None, ttl_s=FRESHNESS_TTL_S):
    """Return (is_fresh, cached_dict) when cache is <ttl_s old AND covers the requested window."""
    if not rev_path or not os.path.isfile(rev_path):
        return False, None
    cached = read_json(rev_path)
    if not isinstance(cached, dict):
        return False, None
    synced_ep = parse_iso_epoch(cached.get("synced_at"))
    if synced_ep <= 0.0:
        return False, None
    now = float(now_epoch) if now_epoch is not None else time.time()
    age = now - synced_ep
    if age >= float(ttl_s) or age < -60.0:
        return False, None

    cached_all_time = bool(cached.get("all_time")) or (
        cached.get("days") is None and not str(cached.get("since") or "").strip() and "all_time" in cached
    )
    if all_time:
        return (True, cached) if cached_all_time else (False, None)
    if cached_all_time:
        return True, cached

    req_since = str(since_str or "").strip()
    req_days = max(1, safe_int(requested_days, 30))
    cached_since = str(cached.get("since") or "").strip()
    if cached_since:
        if req_since:
            eff_req_since = req_since
        elif now_epoch is None:
            eff_req_since, _ = resolve_since(since_str="", days=req_days)
        else:
            cutoff_dt = (
                datetime.datetime.fromtimestamp(now, tz=datetime.timezone.utc)
                - datetime.timedelta(days=req_days)
            ).replace(hour=0, minute=0, second=0, microsecond=0)
            eff_req_since = cutoff_dt.date().isoformat()
        if cached_since <= eff_req_since:
            return True, cached
        return False, None

    if req_since:
        return False, None

    cached_days = safe_int(cached.get("days"), 0)
    if cached_days >= req_days:
        return True, cached
    return False, None


def detect_reviewer_source(author_login, body):
    """Classify reviewer origin across reviewd, major AI bots, and humans."""
    txt = str(body or "")
    low_a = str(author_login or "").lower()
    if REVIEWD_TAG_RE.search(txt):
        return "reviewd"
    if "chatgpt-codex" in low_a or "codex" in low_a or "chatgpt" in low_a:
        return "chatgpt-codex"
    if "claude" in low_a or "anthropic" in low_a:
        return "claude"
    if "cursor" in low_a or "bugbot" in low_a:
        return "cursor-bugbot"
    if "copilot" in low_a:
        return "copilot"
    if "coderabbit" in low_a:
        return "coderabbit"
    if "greptile" in low_a:
        return "greptile"
    if low_a.endswith("[bot]") or low_a.endswith("-bot"):
        return low_a.replace("[bot]", "") or "bot"
    return "human"


def _timing_noise_phrases():
    raw = os.environ.get("DEBRIEF_TIMING_NOISE_PHRASES", "").strip()
    if not raw:
        return TIMING_NOISE_PHRASES
    extra = []
    if raw.startswith("["):
        try:
            parsed = json.loads(raw)
            if isinstance(parsed, list):
                extra = [str(x).strip().lower() for x in parsed if str(x or "").strip()]
        except Exception:
            extra = []
    else:
        extra = [p.strip().lower() for p in raw.split(",") if p.strip()]
    return TIMING_NOISE_PHRASES + tuple(extra)


def _match_word_severity(snippet):
    """Match prose severity word while ignoring negated or benign-compound uses."""
    for wm in WORD_SEV_RE.finditer(snippet):
        w = wm.group(1).lower()
        if WORD_NEG_PREFIX_RE.search(snippet[:wm.start()]):
            continue
        if w == "high" and HIGH_BENIGN_SUFFIX_RE.match(snippet[wm.end():]):
            continue
        if w in ("critical", "blocker", "blocking", "high"):
            return "P1"
        if w in ("medium", "warning"):
            return "P2"
        if w in ("low", "nit"):
            return "P3"
    return "ungraded"


def _earliest_iso(timestamps):
    best_ts, best_ep = "", 0.0
    for raw in timestamps or ():
        ts = str(raw or "").strip()
        ep = parse_iso_epoch(ts)
        if ep > 0.0 and (best_ep == 0.0 or ep < best_ep):
            best_ts, best_ep = ts, ep
    return best_ts


def extract_first_review_at(reviews=None, threads=None, extra_review_ts=None):
    """Return ISO timestamp of earliest real P0/P1 thread, else earliest review submission, else earliest thread."""
    p01_ts = [
        t.get("created_at") or t.get("createdAt") or ""
        for t in (threads or ())
        if isinstance(t, dict)
        and str(t.get("severity") or "").upper() in ("P0", "P1")
        and not bool(t.get("is_timing_noise"))
    ]
    ts = _earliest_iso(p01_ts)
    if ts:
        return ts
    rev_ts = list(extra_review_ts or ()) + [
        r.get("submitted_at") or r.get("submittedAt") or ""
        for r in (reviews or ())
        if isinstance(r, dict)
    ]
    ts = _earliest_iso(rev_ts)
    if ts:
        return ts
    all_thread_ts = [
        t.get("created_at") or t.get("createdAt") or ""
        for t in (threads or ())
        if isinstance(t, dict)
    ]
    return _earliest_iso(all_thread_ts)


def parse_finding_meta(body, author_login="", reviewer_source="", path=""):
    """Extract content-free severity, category, timing-noise, and repeat flags."""
    txt = str(body or "")
    low = txt.lower()
    src = reviewer_source or detect_reviewer_source(author_login, txt)
    sev, cat = "ungraded", "general"

    m = STRUCTURED_SEV_CAT_RE.search(txt)
    if m:
        sev, cat = m.group(1).upper(), m.group(2).lower()
    else:
        bm = BADGE_SEV_RE.search(txt)
        if bm:
            sev = bm.group(1).upper()
        else:
            sev = _match_word_severity(txt[:400])
        if any(k in low for k in ("ci pending", "not yet observed", "sandbox has no database", "blocked offline")):
            cat = "runtime-proof-gap"
        elif any(k in low for k in ("overclaim", "overstates", "contradicts", "pr description", "pr body", "claim")):
            cat = "evidence-overclaim"
        elif any(k in low for k in ("false-green", "false green", "vacuous", "mask", "untested", "skip")):
            cat = "false-green-proof"
        elif any(k in low for k in ("drift", "stale", "out of sync", "regenerate")):
            cat = "generated-drift-risk"
        elif any(k in low for k in ("schema", "openapi", "contract", "signature")):
            cat = "contract-mismatch"
        elif any(k in low for k in ("test", "coverage", "assertion")):
            cat = "missing-coverage"
        elif any(k in low for k in ("race", "deadlock", "lock", "concurrency")):
            cat = "concurrency"
        elif any(k in low for k in ("security", "injection", "secret", "auth")):
            cat = "security"

    is_advisory = any(
        p in low[:260]
        for p in ("advisory", "non-blocking", "non blocking", "not blocking", "isn't blocking", "isn’t blocking", "not a blocker")
    )
    is_timing_noise = cat in ("runtime-proof-gap", "missing-proof") and any(
        p in low for p in _timing_noise_phrases()
    )
    return {
        "reviewer_source": src,
        "severity": sev,
        "category": cat,
        "is_advisory": is_advisory,
        "is_timing_noise": is_timing_noise,
        "explicit_repeat": bool(REPEAT_RE.search(txt[:360])),
        "path": str(path or ""),
    }


def normalize_pr_node(node, repo_slug=""):
    """Convert a raw GitHub GraphQL PR node into a content-free structured record."""
    commits = [
        ((cn or {}).get("commit") or {}).get("oid") or ""
        for cn in (node.get("commits") or {}).get("nodes") or []
    ]
    commits = [c for c in commits if c]

    reviews_out, review_src_by_sha, all_review_ts = [], {}, []
    for rn in (node.get("reviews") or {}).get("nodes") or []:
        if not isinstance(rn, dict):
            continue
        sub_at = str(rn.get("submittedAt") or "")
        if sub_at:
            all_review_ts.append(sub_at)
        body = str(rn.get("body") or "").strip()
        if not body:
            continue
        author = ((rn.get("author") or {}).get("login") or "").strip()
        sha = ((rn.get("commit") or {}).get("oid") or "").strip()
        src = detect_reviewer_source(author, body)
        if sha:
            review_src_by_sha[sha] = src
        counts = {"P0": 0, "P1": 0, "P2": 0, "P3": 0}
        cm = re.search(
            r"\*\*P0\*\*\s*(\d+)\s*·\s*\*\*P1\*\*\s*(\d+)\s*·\s*\*\*P2\*\*\s*(\d+)\s*·\s*\*\*P3\*\*\s*(\d+)",
            body,
        )
        if cm:
            counts = {f"P{i}": int(cm.group(i + 1)) for i in range(4)}
        reviews_out.append({
            "reviewer_source": src,
            "state": str(rn.get("state") or ""),
            "submitted_at": sub_at,
            "commit": sha[:12],
            "counts": counts,
            "mentions_repeat": bool(REPEAT_RE.search(body[:450])),
        })

    seen_key_commits = defaultdict(set)
    threads_out = []
    for tn in (node.get("reviewThreads") or {}).get("nodes") or []:
        if not isinstance(tn, dict):
            continue
        comments = (tn.get("comments") or {}).get("nodes") or []
        if not comments:
            continue
        c0 = comments[0] or {}
        author = ((c0.get("author") or {}).get("login") or "").strip()
        orig_sha = (
            ((c0.get("originalCommit") or {}).get("oid") or "")
            or ((c0.get("commit") or {}).get("oid") or "")
        )
        inferred_src = review_src_by_sha.get(orig_sha, "")
        meta = parse_finding_meta(
            str(c0.get("body") or ""),
            author_login=author,
            reviewer_source=inferred_src if inferred_src == "reviewd" else "",
            path=tn.get("path") or "",
        )
        if meta["reviewer_source"] == "human" and inferred_src and inferred_src != "human":
            meta["reviewer_source"] = inferred_src
        key = (meta["path"], meta["category"] if meta["category"] != "general" else meta["severity"])
        implicit_repeat = bool(orig_sha and seen_key_commits[key] and orig_sha not in seen_key_commits[key])
        if orig_sha:
            seen_key_commits[key].add(orig_sha)
        threads_out.append({
            "reviewer_source": meta["reviewer_source"],
            "severity": meta["severity"],
            "category": meta["category"],
            "is_advisory": meta["is_advisory"],
            "is_timing_noise": meta["is_timing_noise"],
            "is_repeat": meta["explicit_repeat"] or implicit_repeat,
            "path": meta["path"],
            "line": safe_int(tn.get("line") or tn.get("originalLine"), 0),
            "commit": orig_sha[:12],
            "created_at": str(c0.get("createdAt") or ""),
            "reply_count": max(0, len(comments) - 1),
            "is_resolved": bool(tn.get("isResolved")),
            "is_outdated": bool(tn.get("isOutdated")),
        })

    first_review_at = extract_first_review_at(
        reviews_out, threads_out, extra_review_ts=all_review_ts
    )
    return {
        "repo": repo_slug,
        "number": safe_int(node.get("number"), 0),
        "state": str(node.get("state") or ""),
        "branch": str(node.get("headRefName") or ""),
        "created_at": str(node.get("createdAt") or ""),
        "updated_at": str(node.get("updatedAt") or ""),
        "merged_at": str(node.get("mergedAt") or ""),
        "first_review_at": first_review_at,
        "commits": [c[:12] for c in commits],
        "reviews": reviews_out,
        "threads": threads_out,
    }


def _check_gh_ready():
    if not shutil.which("gh"):
        return False, "gh CLI not found on PATH"
    try:
        res = subprocess.run(["gh", "auth", "status"], capture_output=True, text=True, timeout=10)
        return (True, "") if res.returncode == 0 else (False, "gh is not authenticated")
    except Exception as exc:
        return False, f"gh auth check failed: {exc}"


def _paginate_pr_nested(owner, name, node):
    """Fetch remaining pages of reviews/reviewThreads when a PR exceeds 100."""
    num = safe_int(node.get("number"), 0)
    if not num:
        return
    for field, query in (("reviews", PR_MORE_REVIEWS_QUERY), ("reviewThreads", PR_MORE_THREADS_QUERY)):
        conn = node.get(field) or {}
        pi = conn.get("pageInfo") or {}
        pages = 0
        while pi.get("hasNextPage") and pi.get("endCursor") and pages < 10:
            pages += 1
            raw = subprocess.check_output(
                [
                    "gh", "api", "graphql",
                    "-f", f"query={query}",
                    "-f", f"owner={owner}", "-f", f"name={name}",
                    "-F", f"num={num}", "-f", f"cursor={pi['endCursor']}",
                ],
                stderr=subprocess.PIPE, text=True, timeout=60,
            )
            data = json.loads(raw)
            if data.get("errors"):
                break
            nxt = (((data.get("data") or {}).get("repository") or {}).get("pullRequest") or {}).get(field) or {}
            conn.setdefault("nodes", []).extend(nxt.get("nodes") or [])
            pi = nxt.get("pageInfo") or {}


def normalize_papercut_issue(rec):
    """Strip raw title/body prose from a papercut issue, keeping only metadata + skill."""
    if not isinstance(rec, dict):
        return None
    skill = str(rec.get("skill") or "").strip()
    if not skill:
        m = PAPERCUT_SKILL_RE.search(str(rec.get("body") or ""))
        skill = canon_skill(m.group(1).rstrip(".")) if m else ""
    else:
        skill = canon_skill(skill.rstrip("."))
    return {
        "number": safe_int(rec.get("number"), 0),
        "state": str(rec.get("state") or ""),
        "stateReason": str(rec.get("stateReason") or ""),
        "skill": skill,
    }


def sync_github_repo(
    repo_slug,
    days=30,
    limit=100,
    cache_dir=None,
    out_reviews="",
    out_papercuts="",
    since_str="",
    all_time=False,
):
    """Fetch PR reviews + papercut issues via gh and cache structured JSON locally."""
    owner, _, name = repo_slug.partition("/")
    if not owner or not name:
        raise ValueError(f"invalid GitHub repo slug: {repo_slug!r}")
    if all_time:
        eff_since_str, since_ep, stored_days = "", 0.0, None
    else:
        raw_since = str(since_str or "").strip()
        if raw_since:
            eff_since_str, since_ep = resolve_since(since_str=raw_since, days=days)
            stored_days = None
        else:
            eff_days = max(1, safe_int(days, 30))
            eff_since_str, since_ep = resolve_since(since_str="", days=eff_days)
            stored_days = eff_days

    prs, cursor = [], None
    page_size = min(40, max(1, limit))
    while len(prs) < limit:
        cmd = [
            "gh", "api", "graphql",
            "-f", f"query={PR_GRAPHQL_QUERY}",
            "-f", f"owner={owner}", "-f", f"name={name}",
            "-F", f"first={min(page_size, limit - len(prs))}",
        ]
        if cursor:
            cmd += ["-f", f"cursor={cursor}"]
        raw = subprocess.check_output(cmd, stderr=subprocess.PIPE, text=True, timeout=60)
        data = json.loads(raw)
        if data.get("errors"):
            raise RuntimeError(f"GitHub GraphQL error: {data['errors']}")
        conn = ((data.get("data") or {}).get("repository") or {}).get("pullRequests") or {}
        nodes = conn.get("nodes") or []
        if not nodes:
            break
        stop_old = False
        for node in nodes:
            if not isinstance(node, dict):
                continue
            upd_ep = parse_iso_epoch(node.get("updatedAt") or node.get("createdAt"))
            if since_ep and upd_ep and upd_ep < since_ep:
                stop_old = True
                break
            _paginate_pr_nested(owner, name, node)
            prs.append(normalize_pr_node(node, repo_slug=repo_slug))
        pi = conn.get("pageInfo") or {}
        if stop_old or not pi.get("hasNextPage") or not pi.get("endCursor"):
            break
        cursor = pi["endCursor"]

    papercut_issues = None
    try:
        pc_raw = subprocess.check_output(
            [
                "gh", "issue", "list", "-R", repo_slug,
                "--label", "papercut", "--state", "all", "--limit", "200",
                "--json", "number,body,state,stateReason",
            ],
            stderr=subprocess.PIPE, text=True, timeout=30,
        )
        parsed = json.loads(pc_raw)
        if isinstance(parsed, list):
            papercut_issues = [n for n in (normalize_papercut_issue(r) for r in parsed) if n]
    except Exception:
        papercut_issues = None

    default_rev, default_pc = cache_paths_for_slug(repo_slug, cache_dir)
    rev_path, pc_path = out_reviews or default_rev, out_papercuts or default_pc
    now_iso = datetime.datetime.now(datetime.timezone.utc).isoformat()
    atomic_write_json(rev_path, {
        "schema_version": 1,
        "repo": repo_slug,
        "synced_at": now_iso,
        "since": eff_since_str,
        "days": stored_days,
        "all_time": bool(all_time),
        "prs": prs,
    })
    # Preserve existing papercut cache when fetching issues failed.
    if papercut_issues is not None:
        atomic_write_json(pc_path, {
            "schema_version": 1, "repo": repo_slug, "synced_at": now_iso,
            "issues": papercut_issues,
        })
    return {
        "repo": repo_slug,
        "status": "synced",
        "prs_synced": len(prs),
        "papercuts_synced": len(papercut_issues) if papercut_issues is not None else None,
        "papercuts_preserved": papercut_issues is None and os.path.isfile(pc_path),
        "reviews_path": rev_path,
        "papercuts_path": pc_path,
    }


def _inherit_parent_projects(metas_by_key):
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


def _project_match(meta, want):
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


def cmd_sync_github(args):
    """CLI handler for ``debrief sync-github`` with scoped auto-discovery and 15m TTL."""
    best_effort = bool(getattr(args, "best_effort", False))
    force = bool(getattr(args, "force", False))
    no_auto_repos = bool(getattr(args, "no_auto_repos", False))
    min_repo_sessions = getattr(args, "min_repo_sessions", DEFAULT_MIN_REPO_SESSIONS)
    max_repos = getattr(args, "max_repos", DEFAULT_MAX_REPOS)

    harnesses = parse_harnesses_strict(getattr(args, "harness", "") or "")
    specs = parse_session_specs(getattr(args, "session", None), getattr(args, "sessions_file", "") or "")
    is_current = bool(getattr(args, "current", False))
    all_time = bool(getattr(args, "all_time", False))
    explicit_sessions = bool(is_current or specs)
    raw_days = getattr(args, "days", None)
    days_explicit = raw_days is not None
    raw_since = str(getattr(args, "since", "") or "").strip()
    since_str, since_ep = resolve_window(
        raw_since,
        raw_days,
        all_time=all_time,
        explicit_sessions=explicit_sessions,
        days_explicit=days_explicit,
    )
    eff_days = max(1, safe_int(raw_days, 30)) if not all_time else None

    cache_dir = getattr(args, "cache_dir", "") or default_cache_dir()
    explicit_repos = [r.strip() for r in (getattr(args, "repo", None) or []) if r and r.strip()]
    explicit_gh = [r.strip() for r in (getattr(args, "gh_repo", None) or []) if r and r.strip()]
    project_filter = str(getattr(args, "project", "") or "").strip()

    metas = {}
    if not explicit_repos and not explicit_gh and not no_auto_repos:
        metas = load_metas_for_window(cache_dir, harnesses, since_ep=since_ep)
        _inherit_parent_projects(metas)
        if project_filter:
            metas = {k: m for k, m in metas.items() if _project_match(m, project_filter)}
        if is_current:
            specs = resolve_current_session(
                metas, harnesses, cwd=getattr(args, "current_cwd", "") or None
            ) + specs
        if specs:
            metas, _, _ = filter_metas_by_sessions(
                metas, specs, include_children=not bool(getattr(args, "no_children", False))
            )

    has_narrowing_scope = bool(explicit_sessions or len(harnesses) < len(VALID_HARNESSES))
    repo_res = resolve_repos(
        metas=metas,
        explicit_repos=explicit_repos,
        explicit_gh_repos=explicit_gh,
        no_auto_repos=no_auto_repos,
        min_repo_sessions=min_repo_sessions,
        max_repos=max_repos,
        cwd=getattr(args, "current_cwd", "") or None,
        has_narrowing_scope=has_narrowing_scope,
        project_filter=project_filter,
    )
    slugs = list(dict.fromkeys(repo_res.get("gh_slugs") or []))

    if not slugs:
        sys.stdout.write(json.dumps({
            "skipped": True,
            "reason": "no GitHub repo resolved",
            "repos": [],
            "synced": [],
            "errors": [],
        }, indent=2) + "\n")
        if best_effort:
            return
        raise SystemExit(2)

    limit = getattr(args, "limit", 100) or 100
    out_rev = getattr(args, "out_reviews", "") or ""
    out_pc = getattr(args, "out_papercuts", "") or ""

    status_by_slug = {}
    to_fetch = []
    for slug in slugs:
        default_rev, default_pc = cache_paths_for_slug(slug, cache_dir)
        rev_p = out_rev if (len(slugs) == 1 and out_rev) else default_rev
        pc_p = out_pc if (len(slugs) == 1 and out_pc) else default_pc
        if not force and not out_rev and not out_pc:
            fresh, cached = is_cache_fresh(
                rev_p,
                requested_days=eff_days or 30,
                all_time=all_time,
                since_str=raw_since,
            )
            if fresh and isinstance(cached, dict):
                status_by_slug[slug] = {
                    "repo": slug,
                    "status": "cached_fresh",
                    "prs_synced": len(cached.get("prs") or []),
                    "synced_at": cached.get("synced_at"),
                    "reviews_path": rev_p,
                    "papercuts_path": pc_p,
                }
                continue
        to_fetch.append((slug, rev_p, pc_p))

    errors = []
    if to_fetch:
        ok, reason = _check_gh_ready()
        if not ok:
            if not status_by_slug:
                sys.stdout.write(json.dumps({
                    "skipped": True,
                    "reason": reason,
                    "repos": [{"repo": s, "status": "failed", "error": reason} for s in slugs],
                    "synced": [],
                    "errors": [{"repo": s, "status": "failed", "error": reason} for s in slugs],
                }, indent=2) + "\n")
                if best_effort:
                    return
                raise SystemExit(1)
            for slug, _, _ in to_fetch:
                err_item = {"repo": slug, "status": "failed", "error": reason}
                status_by_slug[slug] = err_item
                errors.append(err_item)
            if not best_effort:
                sys.stderr.write(f"debrief sync-github: {reason}\n")
                raise SystemExit(1)
        else:
            for slug, rev_p, pc_p in to_fetch:
                try:
                    res = sync_github_repo(
                        slug,
                        days=eff_days or 30,
                        limit=limit,
                        cache_dir=cache_dir,
                        out_reviews=rev_p if (len(slugs) == 1 and out_rev) else "",
                        out_papercuts=pc_p if (len(slugs) == 1 and out_pc) else "",
                        since_str=raw_since,
                        all_time=all_time,
                    )
                    status_by_slug[slug] = res
                except Exception as exc:
                    err_item = {"repo": slug, "status": "failed", "error": str(exc)}
                    status_by_slug[slug] = err_item
                    errors.append(err_item)
                    if not best_effort:
                        sys.stderr.write(f"debrief sync-github: {slug}: {exc}\n")
                        raise SystemExit(1)

    repos_out = [status_by_slug[s] for s in slugs if s in status_by_slug]
    synced_out = [r for r in repos_out if r.get("status") in ("synced", "cached_fresh")]
    sys.stdout.write(json.dumps({
        "skipped": False,
        "repos": repos_out,
        "synced": synced_out,
        "errors": errors,
    }, indent=2) + "\n")
