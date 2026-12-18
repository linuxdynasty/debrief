#!/usr/bin/env python3
"""Canonical multi-repo discovery, Claude path decoding, worktree collapse, and ranking.

Single owner for:
- Memoized filesystem decoding of Claude hyphen-encoded project paths
- Bare-repo-safe git worktree collapse via ``git rev-parse --git-common-dir``
- Synthetic / scratch / home directory exclusion for auto-discovery
- Canonical repo identity mapping and deterministic ranking
- Unambiguous single-match deleted-checkout cache fallback
"""
import os
import re
import subprocess
from collections import Counter

from debrief_common import read_json

DEFAULT_MIN_REPO_SESSIONS = 2
DEFAULT_MAX_REPOS = 10

SYNTHETIC_REPOS = frozenset({
    "(no repo recorded)",
    "(workflow sandbox)",
    "(scratch workspace)",
    "(home directory)",
    "(subagent sandbox)",
})

GITHUB_REMOTE_RE = re.compile(
    r"(?:github\.com[:/])([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+?)(?:\.git)?/?$"
)

_WF_RE = re.compile(r"^wf_[0-9a-f-]+$", re.IGNORECASE)
_SUBAGENT_ID_RE = re.compile(
    r"^(?:(?:subagent|agent|session|ses|conv)[-_](?:v\d+[-_])?[0-9a-f]{6,}[0-9a-f-]*|"
    r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})$",
    re.IGNORECASE,
)
_HOME_DIR_RE = re.compile(r"^(?:/(?:Users|home)/[^/]+|-(?:Users|home)-[^-]+)$", re.IGNORECASE)
_TEMP_NAME_RE = re.compile(r"^tmp(?:\.[A-Za-z0-9_-]+)?$", re.IGNORECASE)
_CLAUDE_PREFIX_RE = re.compile(
    r"^-(?:Users|home|Volumes)-[^-]+-(?:(?:personal-repos|repos|projects|src|code|dev|work|workspace|git|Documents|Desktop)-)?",
    re.IGNORECASE,
)
_SLASH_CENTRAL_WT_RE = re.compile(
    r"/(?:\.t3|t3)/worktrees/([^/]+)(?:/.*)?$",
    re.IGNORECASE,
)
_CLAUDE_CENTRAL_WT_RE = re.compile(
    r"(?:^|-)t3-worktrees-([A-Za-z0-9._-]+?)(?:-t3-[0-9a-f-]+)?$",
    re.IGNORECASE,
)
_SLASH_WT_DIR_RE = re.compile(
    r"/(?:\.(?:claude|muse|codex|agy|opencode|pi|git|worktrees)|worktrees)(?:/.*)?$",
    re.IGNORECASE,
)
_SLASH_SIBLING_WT_RE = re.compile(r"(?:-wt|-worktrees)/[^/]+.*$", re.IGNORECASE)
_WT_SUFFIX_RE = re.compile(
    r"(?:--?(?:claude|muse|codex|agy|opencode|pi)(?:-worktrees-.*)?|--?worktrees-.*|-wt-[A-Za-z0-9._-]+)$",
    re.IGNORECASE,
)
_SYSTEM_TEMP_ROOTS = (
    "/tmp",
    "/private/tmp",
    "/var/tmp",
    "/private/var/tmp",
    "/var/folders",
    "/private/var/folders",
)
_CLAUDE_NON_ALNUM_RE = re.compile(r"[^A-Za-z0-9-]")
_HOME_PREFIX_RE = re.compile(
    r"^(?:(?:/Users|/home)/[^/]+|[A-Za-z]:[/\\]Users[/\\][^/\\]+)(?=[/\\]|$)", re.IGNORECASE
)

# Process-local memoization caches (resettable via clear_caches() in tests).
_DECODE_CACHE = {}
_GIT_INFO_CACHE = {}
_GH_SLUG_CACHE = {}
_LISTDIR_CACHE = {}


def clear_caches():
    """Clear all memoization caches (intended for tests or directory mutations)."""
    _DECODE_CACHE.clear()
    _GIT_INFO_CACHE.clear()
    _GH_SLUG_CACHE.clear()
    _LISTDIR_CACHE.clear()


def _redact_home_path(path):
    """Replace user home prefix with '~' for content-free canonical IDs."""
    if not path:
        return ""
    norm = os.path.abspath(os.path.expanduser(str(path))).replace("\\", "/")
    real = os.path.realpath(norm).replace("\\", "/")
    home = os.path.abspath(os.path.expanduser("~")).replace("\\", "/")
    real_home = os.path.realpath(home).replace("\\", "/")
    if norm == home or norm.startswith(home + "/"):
        return "~" + norm[len(home):]
    if real == real_home or real.startswith(real_home + "/"):
        return "~" + real[len(real_home):]
    return _HOME_PREFIX_RE.sub("~", norm)


def _cached_subdirs(cur_dir):
    """Return sorted directory entry names under cur_dir, memoized per path."""
    cached = _LISTDIR_CACHE.get(cur_dir)
    if cached is not None:
        return cached
    try:
        entries = []
        with os.scandir(cur_dir) as it:
            for de in it:
                try:
                    if de.is_dir(follow_symlinks=True):
                        entries.append(de.name)
                except OSError:
                    continue
        entries.sort()
    except OSError:
        entries = []
    _LISTDIR_CACHE[cur_dir] = entries
    return entries


_MAX_DECODE_STEPS = 4096


def _decode_encoded_tail(rest, isdir_fn, allow_listdir=True, max_steps=_MAX_DECODE_STEPS):
    """Backtracking decode of hyphen-encoded absolute path body (without leading '-')."""
    if not rest:
        return ""
    n = len(rest)
    dead = set()
    steps = 0

    def _boundaries(start):
        pts = [i for i in range(start + 1, n) if rest[i] == "-"]
        pts.append(n)
        pts.reverse()  # longest match first
        return pts

    def _state_key(cur_dir, idx):
        if allow_listdir:
            try:
                return (os.path.realpath(cur_dir), idx)
            except OSError:
                return (cur_dir, idx)
        return (cur_dir, idx)

    def _walk(cur_dir, idx):
        nonlocal steps
        if steps >= max_steps:
            return None
        steps += 1
        if idx >= n:
            return cur_dir if isdir_fn(cur_dir) else None
        state = _state_key(cur_dir, idx)
        if state in dead:
            return None

        # 1. Hidden dot-directory encoded as '--name' (current char is the second '-')
        if rest[idx] == "-":
            dot_start = idx + 1
            if dot_start < n:
                for j in _boundaries(dot_start):
                    if steps >= max_steps:
                        return None
                    seg = rest[dot_start:j]
                    if not seg or seg.startswith("-"):
                        continue
                    cand_path = os.path.join(cur_dir, "." + seg)
                    if isdir_fn(cand_path):
                        nxt = j + 1 if j < n else n
                        res = _walk(cand_path, nxt)
                        if res is not None:
                            return res

        # 2. Standard hyphen-joined directory names (e.g. personal-repos, my-app)
        if rest[idx] != "-":
            for j in _boundaries(idx):
                if steps >= max_steps:
                    return None
                seg = rest[idx:j]
                if not seg:
                    continue
                cand_path = os.path.join(cur_dir, seg)
                if isdir_fn(cand_path):
                    nxt = j + 1 if j < n else n
                    res = _walk(cand_path, nxt)
                    if res is not None:
                        return res

        # 3. Fallback via real directory listing for dots/underscores/spaces encoded as '-'
        if allow_listdir and cur_dir != "/":
            rem = rest[idx:]
            matches = []
            for entry in _cached_subdirs(cur_dir):
                enc = _CLAUDE_NON_ALNUM_RE.sub("-", entry)
                if not enc:
                    continue
                if rem == enc:
                    matches.append((len(enc), entry, n))
                elif rem.startswith(enc + "-"):
                    matches.append((len(enc), entry, idx + len(enc) + 1))
            matches.sort(key=lambda x: (-x[0], x[1]))
            for _, entry, nxt in matches:
                if steps >= max_steps:
                    return None
                res = _walk(os.path.join(cur_dir, entry), nxt)
                if res is not None:
                    return res

        if steps < max_steps:
            dead.add(state)
        return None

    return _walk("/", 0) or ""


def decode_claude_project_path(raw, isdir_fn=None):
    """Decode a Claude hyphen-encoded project path against real directories on disk.

    Handles hyphenated directory names (e.g. ``personal-repos``, ``my-app``),
    hidden worktree directories (``--claude-worktrees-...``), and deleted leaf
    worktrees (falling back to the existing parent checkout when a worktree
    suffix is present). Memoized when using the default filesystem predicate.
    """
    s = str(raw or "").strip().rstrip("/")
    if not s:
        return ""
    use_cache = isdir_fn is None
    if use_cache and s in _DECODE_CACHE:
        return _DECODE_CACHE[s]

    check_dir = os.path.isdir if isdir_fn is None else isdir_fn
    allow_ls = isdir_fn is None
    result = ""

    if s.startswith("/"):
        if check_dir(s):
            result = s
        else:
            stripped = _SLASH_SIBLING_WT_RE.sub("", _SLASH_WT_DIR_RE.sub("", s)).rstrip("/")
            if stripped and stripped != s and check_dir(stripped):
                result = stripped
    elif s.startswith("-") and len(s) > 1:
        result = _decode_encoded_tail(s[1:], check_dir, allow_listdir=allow_ls)
        if not result:
            stripped = _WT_SUFFIX_RE.sub("", s).rstrip("-")
            if stripped and stripped != s and stripped.startswith("-") and len(stripped) > 1:
                result = _decode_encoded_tail(stripped[1:], check_dir, allow_listdir=allow_ls)

    if use_cache:
        _DECODE_CACHE[s] = result
    return result


def resolve_github_slug(repo_path):
    """Return 'owner/name' for a git checkout whose origin is on GitHub, else ''."""
    if not repo_path or not os.path.isdir(repo_path):
        return ""
    real = os.path.realpath(repo_path)
    if real in _GH_SLUG_CACHE:
        return _GH_SLUG_CACHE[real]
    try:
        out = subprocess.check_output(
            ["git", "-C", real, "remote", "get-url", "origin"],
            stderr=subprocess.DEVNULL,
            text=True,
            timeout=5,
        ).strip()
    except Exception:
        _GH_SLUG_CACHE[real] = ""
        return ""
    m = GITHUB_REMOTE_RE.search(out)
    slug = f"{m.group(1)}/{m.group(2)}" if m else ""
    _GH_SLUG_CACHE[real] = slug
    return slug


def _is_under_root(path_real, root_real):
    return path_real == root_real or path_real.startswith(root_real + os.sep)


def is_excluded_auto_repo(path):
    """Return True if path is $HOME, a system temp/scratch dir, or a synthetic sandbox."""
    if not path:
        return True
    s = str(path).strip().rstrip("/")
    if not s:
        return True
    try:
        real = os.path.realpath(os.path.expanduser(s))
    except OSError:
        return True
    if not real or real == os.sep:
        return True

    real_home = os.path.realpath(os.path.expanduser("~"))
    if real == real_home:
        return True

    low = real.lower()
    base = os.path.basename(real)
    if _TEMP_NAME_RE.match(base) or _WF_RE.match(base) or _SUBAGENT_ID_RE.match(base):
        return True
    if "scratch-workspaces" in low or "/scratch/" in low or low.endswith("/scratch"):
        return True

    inside_home = bool(real_home and real_home != os.sep and real.startswith(real_home + os.sep))
    for troot in _SYSTEM_TEMP_ROOTS:
        troot_real = os.path.realpath(troot)
        if _is_under_root(real, troot) or _is_under_root(real, troot_real):
            # Allow user workspaces strictly inside an isolated test $HOME (e.g. CI tmp HOME/repos/app),
            # while still excluding $HOME itself and all temp/scratch paths outside $HOME.
            if not inside_home:
                return True
    return False


def resolve_git_repo(path):
    """Collapse a path or linked worktree to its canonical git repo identity (bare-repo safe).

    Uses ``git rev-parse --git-common-dir --is-bare-repository --is-inside-work-tree``.
    Returns a dict with ``path``, ``common_dir``, ``name``, ``github_slug``,
    ``canonical_id``, and ``is_bare``, or ``None`` if ``path`` is not a git repo.
    """
    if not path or not os.path.isdir(path):
        return None
    real = os.path.realpath(path)
    if real in _GIT_INFO_CACHE:
        cached = _GIT_INFO_CACHE[real]
        return dict(cached) if cached is not None else None

    try:
        out = subprocess.check_output(
            [
                "git", "-C", real, "rev-parse",
                "--git-common-dir", "--is-bare-repository", "--is-inside-work-tree",
            ],
            stderr=subprocess.DEVNULL,
            text=True,
            timeout=5,
        )
    except Exception:
        _GIT_INFO_CACHE[real] = None
        return None

    lines = [ln.strip() for ln in out.splitlines() if ln.strip()]
    if len(lines) < 3:
        _GIT_INFO_CACHE[real] = None
        return None

    raw_common, raw_bare, raw_inside = lines[0], lines[1].lower(), lines[2].lower()
    is_bare = raw_bare == "true"
    inside_wt = raw_inside == "true"
    abs_common = os.path.realpath(
        raw_common if os.path.isabs(raw_common) else os.path.join(real, raw_common)
    )

    toplevel = ""
    if inside_wt:
        try:
            tl = subprocess.check_output(
                ["git", "-C", real, "rev-parse", "--show-toplevel"],
                stderr=subprocess.DEVNULL,
                text=True,
                timeout=5,
            ).strip()
            if tl and os.path.isdir(tl):
                toplevel = os.path.realpath(tl)
        except Exception:
            toplevel = ""

    # Standard repo or linked worktree of a standard repo: common dir ends with /.git
    is_standard = os.path.basename(abs_common) == ".git" and not is_bare
    if is_standard:
        main_root = os.path.dirname(abs_common)
        canonical_root = main_root if os.path.isdir(main_root) else (toplevel or real)
        short_name = os.path.basename(canonical_root.rstrip(os.sep)) or canonical_root
    else:
        # Bare repo or linked worktree backed by a bare repo: never climb above the bare dir!
        canonical_root = toplevel if (inside_wt and toplevel) else abs_common
        base_common = os.path.basename(abs_common.rstrip(os.sep))
        if base_common.endswith(".git") and len(base_common) > 4:
            short_name = base_common[:-4]
        elif base_common == ".bare":
            short_name = os.path.basename(os.path.dirname(abs_common).rstrip(os.sep)) or base_common
        else:
            short_name = base_common or os.path.basename(canonical_root.rstrip(os.sep))

    slug = resolve_github_slug(canonical_root)
    if slug:
        short_name = slug.split("/")[-1]
        canon_id = slug
    elif is_standard:
        canon_id = _redact_home_path(canonical_root)
    else:
        canon_id = _redact_home_path(abs_common)

    info = {
        "path": canonical_root,
        "common_dir": abs_common,
        "name": short_name,
        "github_slug": slug,
        "canonical_id": canon_id,
        "is_bare": is_bare,
    }
    _GIT_INFO_CACHE[real] = info
    return dict(info)


def canonical_repo_id(repo_path, git_info=None):
    """Return canonical repo ID for a path (GitHub owner/name else home-redacted path)."""
    info = git_info if isinstance(git_info, dict) else resolve_git_repo(repo_path)
    if info and info.get("canonical_id"):
        return str(info["canonical_id"])
    if not repo_path:
        return ""
    return _redact_home_path(repo_path)


def normalize_repo_name(raw):
    """Collapse raw harness paths, worktree folders, temp dirs, and agent IDs into a clean repo name."""
    s = str(raw or "").strip().rstrip("/")
    if not s:
        return "(no repo recorded)"
    low = s.lower()
    if _WF_RE.match(s):
        return "(workflow sandbox)"

    # Fast synthetic checks for home and scratch workspaces (when not an isolated test repo under $HOME)
    if _HOME_DIR_RE.match(s):
        return "(home directory)"

    # Central worktree directories (e.g. ~/.t3/worktrees/<repo>/t3-<id>):
    # If the worktree itself still exists on disk, let git resolve its canonical repo name;
    # otherwise extract <repo> directly before decode_claude_project_path walks up to ~/.t3.
    m_cwt_raw = _SLASH_CENTRAL_WT_RE.search(s) if "/" in s else (
        _CLAUDE_CENTRAL_WT_RE.search(s) if s.startswith(("-Users-", "-home-", "-Volumes-")) else None
    )
    if m_cwt_raw:
        if "/" in s and os.path.isdir(s):
            ginfo = resolve_git_repo(s)
            if ginfo and not is_excluded_auto_repo(ginfo["path"]):
                return ginfo["name"]
        cand = _WT_SUFFIX_RE.sub("", m_cwt_raw.group(1)).strip("-_")
        if cand and not _TEMP_NAME_RE.match(cand) and not _SUBAGENT_ID_RE.match(cand):
            return cand

    # Try real filesystem decoding + git worktree collapse when the directory exists on disk.
    decoded = decode_claude_project_path(s)
    if decoded and not is_excluded_auto_repo(decoded):
        ginfo = resolve_git_repo(decoded)
        if ginfo and not is_excluded_auto_repo(ginfo["path"]):
            return ginfo["name"]
        # Existing non-git directory (not synthetic/home/temp): use its clean basename
        m_cwt_dec = _SLASH_CENTRAL_WT_RE.search(decoded)
        if m_cwt_dec:
            cand = _WT_SUFFIX_RE.sub("", m_cwt_dec.group(1)).strip("-_")
            if cand and not _TEMP_NAME_RE.match(cand) and not _SUBAGENT_ID_RE.match(cand):
                return cand
        cleaned_dec = _SLASH_SIBLING_WT_RE.sub("", _SLASH_WT_DIR_RE.sub("", decoded)).rstrip("/")
        if cleaned_dec and not is_excluded_auto_repo(cleaned_dec):
            base = _WT_SUFFIX_RE.sub("", os.path.basename(cleaned_dec)).strip("-_")
            if base and not _TEMP_NAME_RE.match(base) and not _SUBAGENT_ID_RE.match(base):
                return base

    if (
        "scratch-workspaces" in low
        or low in ("/tmp", "/private/tmp", "/var/tmp", "/private/var/tmp")
        or "/tmp/" in low
        or "/var/tmp/" in low
        or "/var/folders/" in low
        or low.startswith(("-private-tmp", "-tmp-", "-var-tmp-", "-private-var-tmp-", "-var-folders-", "-private-var-folders-"))
    ):
        return "(scratch workspace)"

    if "/" in s:
        m_cwt = _SLASH_CENTRAL_WT_RE.search(s)
        if m_cwt:
            cand = _WT_SUFFIX_RE.sub("", m_cwt.group(1)).strip("-_")
            if cand and not _TEMP_NAME_RE.match(cand) and not _SUBAGENT_ID_RE.match(cand):
                return cand
        s = _SLASH_WT_DIR_RE.sub("", s)
        s = _SLASH_SIBLING_WT_RE.sub("", s)
        if _HOME_DIR_RE.match(s):
            return "(home directory)"
        base = os.path.basename(s.rstrip("/"))
        base = _WT_SUFFIX_RE.sub("", base).strip("-_")
        if not base:
            return "(no repo recorded)"
        if _TEMP_NAME_RE.match(base):
            return "(scratch workspace)"
        if _SUBAGENT_ID_RE.match(base):
            return "(subagent sandbox)"
        return base

    if s.startswith(("-Users-", "-home-", "-Volumes-")):
        m_ccwt = _CLAUDE_CENTRAL_WT_RE.search(s)
        if m_ccwt:
            cand = _WT_SUFFIX_RE.sub("", m_ccwt.group(1)).strip("-_")
            if cand and not _TEMP_NAME_RE.match(cand) and not _SUBAGENT_ID_RE.match(cand):
                return cand
    cleaned = _WT_SUFFIX_RE.sub("", s)
    if cleaned.startswith(("-Users-", "-home-", "-Volumes-")):
        cleaned = _CLAUDE_PREFIX_RE.sub("", cleaned)
        cleaned = _WT_SUFFIX_RE.sub("", cleaned)
    cleaned = cleaned.strip("-_/")
    if not cleaned:
        return "(no repo recorded)"
    if _TEMP_NAME_RE.match(cleaned):
        return "(scratch workspace)"
    if _SUBAGENT_ID_RE.match(cleaned):
        return "(subagent sandbox)"
    return cleaned


def _candidate_raw_paths(meta):
    if not isinstance(meta, dict):
        return []
    out = []
    proj = str(meta.get("project") or "").strip()
    if proj:
        out.append(proj)
    for ws in meta.get("workspaces") or []:
        ws_s = str(ws or "").strip()
        if ws_s and ws_s not in out:
            out.append(ws_s)
    return out


def resolve_session_repo(meta, allow_excluded=False):
    """Resolve a session meta to its canonical local git repo dict, or None."""
    for raw in _candidate_raw_paths(meta):
        decoded = decode_claude_project_path(raw)
        if not decoded:
            continue
        if not allow_excluded and is_excluded_auto_repo(decoded):
            continue
        ginfo = resolve_git_repo(decoded)
        if not ginfo:
            continue
        if not allow_excluded and is_excluded_auto_repo(ginfo["path"]):
            continue
        return ginfo
    return None


def session_repo_identity(meta):
    """Return canonical identity info for a session (for changepoints, reviews, and discovery)."""
    raw_paths = _candidate_raw_paths(meta)
    ginfo = resolve_session_repo(meta, allow_excluded=True)
    if ginfo:
        return {
            "repo_info": ginfo,
            "common_dir": ginfo["common_dir"],
            "canonical_id": ginfo["canonical_id"],
            "github_slug": ginfo["github_slug"],
            "short_name": ginfo["name"],
            "is_synthetic": False,
            "raw_paths": raw_paths,
        }
    for raw in raw_paths:
        norm = normalize_repo_name(raw)
        if norm not in SYNTHETIC_REPOS:
            return {
                "repo_info": None,
                "common_dir": "",
                "canonical_id": norm,
                "github_slug": "",
                "short_name": norm,
                "is_synthetic": False,
                "raw_paths": raw_paths,
            }
    return {
        "repo_info": None,
        "common_dir": "",
        "canonical_id": "",
        "github_slug": "",
        "short_name": "",
        "is_synthetic": True,
        "raw_paths": raw_paths,
    }


def session_matches_repo_slug(meta, repo_slug, require_project=False, ambiguous_repo_names=None):
    """Return True when session project/workspaces match a GitHub repo_slug.

    Decodes Claude hyphen-encoded paths and collapses worktree paths so Claude
    sessions join accurately to PRs while preventing cross-repo mismatches.

    Limitation for same-name repos across orgs: when a checkout still exists on
    disk with a GitHub remote, matching uses the full canonical ``owner/repo``
    slug. For deleted or unresolved paths (no local git metadata), the fallback
    can only inspect the org-stripped repo basename; pass
    ``ambiguous_repo_names`` (short repo names present under >=2 distinct
    slugs/orgs) so those colliding names fail closed instead of joining to the
    wrong org's PRs.
    """
    if not repo_slug:
        return True
    slug_low = str(repo_slug).strip().lower()
    repo_name = slug_low.split("/")[-1].strip()
    if not repo_name:
        return True
    ambig_low = {
        str(n).strip().lower()
        for n in (ambiguous_repo_names or ())
        if str(n or "").strip()
    }

    raw_paths = _candidate_raw_paths(meta)
    if not raw_paths:
        return not require_project

    # 1. Exact GitHub slug / git repo check when a local git checkout resolves cleanly.
    #    If a path resolves to a real local git repo with a non-matching GitHub slug,
    #    definitively reject that path (never fall through to loose name-matching).
    fallback_paths = []
    for raw in raw_paths:
        decoded = decode_claude_project_path(raw)
        if decoded:
            ginfo = resolve_git_repo(decoded)
            if ginfo:
                g_slug = str(ginfo.get("github_slug") or "").strip().lower()
                if g_slug:
                    if g_slug == slug_low:
                        return True
                    continue
                g_name = str(ginfo.get("name") or "").strip().lower()
                if g_name == repo_name and repo_name not in ambig_low:
                    return True
                continue
        fallback_paths.append(raw)

    # 2. Deleted-checkout / unresolved path fallback (exact normalized repo name only).
    #    Refuse org-stripped fallback when repo_name is shared across >=2 active orgs/slugs.
    if repo_name in ambig_low:
        return False
    for raw in fallback_paths:
        norm = normalize_repo_name(raw).strip().lower()
        if norm and norm not in SYNTHETIC_REPOS and norm == repo_name:
            return True
        # Also handle temp-path test checkouts (e.g. /tmp/tmp.xxx/demo) where normalize_repo_name returns scratch
        if "/" in raw:
            cleaned = _SLASH_SIBLING_WT_RE.sub("", _SLASH_WT_DIR_RE.sub("", raw.rstrip("/"))).rstrip("/")
            base = _WT_SUFFIX_RE.sub("", os.path.basename(cleaned)).strip("-_").lower()
            if base == repo_name:
                return True
    return False


def _matches_project_filter(ginfo, project_filter):
    if not project_filter:
        return True
    want = str(project_filter).strip().lower()
    if not want:
        return True
    for hay in (
        ginfo.get("path") or "",
        ginfo.get("name") or "",
        ginfo.get("github_slug") or "",
        ginfo.get("canonical_id") or "",
    ):
        if want in str(hay).lower():
            return True
    return False


def resolve_repos(
    metas=None,
    explicit_repos=None,
    explicit_gh_repos=None,
    no_auto_repos=False,
    min_repo_sessions=DEFAULT_MIN_REPO_SESSIONS,
    max_repos=DEFAULT_MAX_REPOS,
    cwd=None,
    has_narrowing_scope=False,
    project_filter="",
):
    """Resolve active repositories with explicit-override vs scoped auto-discovery semantics.

    Ranking (deterministic): ``(session_count DESC, is_pwd DESC, canonical_id ASC)``.
    """
    exp_paths = [str(r).strip() for r in (explicit_repos or []) if str(r or "").strip()]
    exp_slugs = [str(s).strip() for s in (explicit_gh_repos or []) if str(s or "").strip()]

    # Determine PWD repo identity (only if valid, non-excluded git repo).
    pwd_raw = cwd or os.getcwd()
    pwd_info = None
    if pwd_raw and os.path.isdir(pwd_raw):
        cand = resolve_git_repo(pwd_raw)
        if cand and not is_excluded_auto_repo(cand["path"]):
            pwd_info = cand

    # Count in-window session matches by common_dir / slug / unmatched basename.
    sess_by_common = Counter()
    sess_by_slug = Counter()
    discovered_by_common = {}
    unmatched_counts = Counter()

    for m in (metas or {}).values():
        if not isinstance(m, dict):
            continue
        ginfo = resolve_session_repo(m, allow_excluded=False)
        if ginfo:
            cdir = ginfo["common_dir"]
            sess_by_common[cdir] += 1
            if ginfo["github_slug"]:
                sess_by_slug[ginfo["github_slug"].lower()] += 1
            if cdir not in discovered_by_common:
                discovered_by_common[cdir] = ginfo
        else:
            # Track non-synthetic unmatched repo names for deleted-checkout cache fallback
            seen_names = set()
            for raw in _candidate_raw_paths(m):
                norm = normalize_repo_name(raw)
                if norm not in SYNTHETIC_REPOS and norm not in seen_names:
                    seen_names.add(norm)
                    unmatched_counts[norm] += 1

    # 1. Explicit override mode: strict restriction to explicit --repo / --gh-repo
    if exp_paths or exp_slugs:
        records = []
        seen_common = set()
        seen_abs = set()
        seen_slugs = set()
        repo_paths_out = []
        gh_slugs_out = []

        for rp in exp_paths:
            ginfo = resolve_git_repo(rp) if os.path.isdir(rp) else None
            if ginfo:
                cdir = ginfo["common_dir"]
                if cdir in seen_common:
                    continue
                seen_common.add(cdir)
                slug = ginfo["github_slug"]
                if slug:
                    seen_slugs.add(slug.lower())
                    gh_slugs_out.append(slug)
                is_pwd = bool(pwd_info and pwd_info["common_dir"] == cdir)
                records.append({
                    "canonical_id": ginfo["canonical_id"],
                    "name": ginfo["name"],
                    "path": rp,
                    "canonical_path": ginfo["path"],
                    "common_dir": cdir,
                    "github_slug": slug,
                    "session_count": sess_by_common.get(cdir, 0),
                    "is_pwd": is_pwd,
                    "source": "explicit",
                })
                repo_paths_out.append(rp)
            else:
                abs_p = os.path.abspath(rp)
                if abs_p in seen_abs:
                    continue
                seen_abs.add(abs_p)
                records.append({
                    "canonical_id": _redact_home_path(abs_p),
                    "name": os.path.basename(os.path.normpath(rp)) or rp,
                    "path": rp,
                    "canonical_path": "",
                    "common_dir": "",
                    "github_slug": "",
                    "session_count": 0,
                    "is_pwd": False,
                    "source": "explicit",
                })
                repo_paths_out.append(rp)

        for slug in exp_slugs:
            if "/" not in slug:
                continue
            low = slug.lower()
            if low in seen_slugs:
                continue
            seen_slugs.add(low)
            gh_slugs_out.append(slug)
            records.append({
                "canonical_id": slug,
                "name": slug.split("/")[-1],
                "path": "",
                "canonical_path": "",
                "common_dir": "",
                "github_slug": slug,
                "session_count": sess_by_slug.get(low, 0),
                "is_pwd": False,
                "source": "explicit_gh",
            })

        return {
            "mode": "explicit",
            "repos": records,
            "repo_paths": repo_paths_out,
            "gh_slugs": gh_slugs_out,
            "unmatched_in_window_names": [],
        }

    # 2. Auto-discovery explicitly disabled
    if no_auto_repos:
        return {
            "mode": "disabled",
            "repos": [],
            "repo_paths": [],
            "gh_slugs": [],
            "unmatched_in_window_names": [],
        }

    # 3. Scoped auto-discovery from in-window metas (+ eligible $PWD)
    min_s = max(1, int(min_repo_sessions if min_repo_sessions is not None else DEFAULT_MIN_REPO_SESSIONS))
    cap = max(1, int(max_repos if max_repos is not None else DEFAULT_MAX_REPOS))

    all_discovered = []
    for cdir, ginfo in discovered_by_common.items():
        cnt = sess_by_common[cdir]
        is_pwd = bool(pwd_info and pwd_info["common_dir"] == cdir)
        all_discovered.append({
            "canonical_id": ginfo["canonical_id"],
            "name": ginfo["name"],
            "path": ginfo["path"],
            "canonical_path": ginfo["path"],
            "common_dir": cdir,
            "github_slug": ginfo["github_slug"],
            "session_count": cnt,
            "is_pwd": is_pwd,
            "source": "auto",
        })

    kept = [r for r in all_discovered if r["session_count"] >= min_s]
    used_fallback = False
    if not kept and min_s > 1 and all_discovered:
        kept = [r for r in all_discovered if r["session_count"] >= 1]
        used_fallback = True

    # Decide $PWD eligibility under active narrowing scopes
    pwd_eligible = False
    if pwd_info is not None:
        if has_narrowing_scope:
            # Under --current / --session / --sessions-file: only include $PWD if a scoped session matched it
            pwd_eligible = pwd_info["common_dir"] in discovered_by_common
        elif project_filter:
            pwd_eligible = _matches_project_filter(pwd_info, project_filter)
        else:
            pwd_eligible = True

    if pwd_eligible and pwd_info is not None:
        pwd_cdir = pwd_info["common_dir"]
        if not any(r["common_dir"] == pwd_cdir for r in kept):
            cnt = sess_by_common.get(pwd_cdir, 0)
            kept.append({
                "canonical_id": pwd_info["canonical_id"],
                "name": pwd_info["name"],
                "path": pwd_info["path"],
                "canonical_path": pwd_info["path"],
                "common_dir": pwd_cdir,
                "github_slug": pwd_info["github_slug"],
                "session_count": cnt,
                "is_pwd": True,
                "source": "auto" if cnt > 0 else "pwd",
            })

    # Deterministic ranking: (session_count DESC, is_pwd DESC, canonical_id ASC)
    kept.sort(key=lambda r: (-r["session_count"], not r["is_pwd"], r["canonical_id"].lower(), r["canonical_id"]))
    kept = kept[:cap]

    # Deleted-checkout unmatched repo names (filtered with same min_sessions + fallback)
    resolved_short_names = {r["name"].lower() for r in kept if r.get("name")}
    unmatched_items = [
        (name, cnt)
        for name, cnt in unmatched_counts.items()
        if name.lower() not in resolved_short_names
    ]
    eff_min_unmatched = 1 if (used_fallback or not kept) else min_s
    kept_unmatched = [(n, c) for n, c in unmatched_items if c >= eff_min_unmatched]
    if not kept_unmatched and eff_min_unmatched > 1 and unmatched_items and not kept:
        kept_unmatched = [(n, c) for n, c in unmatched_items if c >= 1]
    kept_unmatched.sort(key=lambda kv: (-kv[1], kv[0].lower(), kv[0]))

    repo_paths_out = [r["path"] for r in kept if r.get("path")]
    gh_slugs_out = list(dict.fromkeys(r["github_slug"] for r in kept if r.get("github_slug")))

    return {
        "mode": "auto",
        "repos": kept,
        "repo_paths": repo_paths_out,
        "gh_slugs": gh_slugs_out,
        "unmatched_in_window_names": [n for n, _ in kept_unmatched[:cap]],
    }


def _cached_file_repo_info(reviews_path):
    """Extract (slug, short_name) for a cached *.reviews.json file."""
    fn = os.path.basename(reviews_path)
    stem = fn[:-len(".reviews.json")] if fn.endswith(".reviews.json") else fn
    data = read_json(reviews_path)
    if isinstance(data, dict) and str(data.get("repo") or "").strip():
        slug = str(data["repo"]).strip()
        short = slug.split("/")[-1].strip()
        return slug, short
    if "__" in stem:
        parts = stem.split("__", 1)
        if parts[0] and parts[1]:
            return f"{parts[0]}/{parts[1]}", parts[1]
    return stem, stem


def match_deleted_checkout_caches(
    unmatched_names,
    cache_dir=None,
    exclude_slugs=None,
    exclude_short_names=None,
):
    """Unambiguously match deleted-checkout in-window repo basenames to cached GitHub files.

    Fails closed: only loads a cached ``*.reviews.json`` when the basename maps
    to **exactly 1** cached file (0 or >=2 matches are ignored). Never blindly
    globs all cached files.
    """
    if not unmatched_names or not cache_dir:
        return [], []
    gdir = os.path.join(cache_dir, "github")
    if not os.path.isdir(gdir):
        return [], []

    excl_slugs = {str(s).strip().lower() for s in (exclude_slugs or ()) if str(s or "").strip()}
    excl_shorts = {str(s).strip().lower() for s in (exclude_short_names or ()) if str(s or "").strip()}

    by_short = {}
    try:
        entries = sorted(os.listdir(gdir))
    except OSError:
        return [], []

    for fn in entries:
        if not fn.endswith(".reviews.json"):
            continue
        fp = os.path.join(gdir, fn)
        if not os.path.isfile(fp):
            continue
        slug, short = _cached_file_repo_info(fp)
        short_low = short.strip().lower()
        if not short_low:
            continue
        pc_fp = fp[:-len(".reviews.json")] + ".papercuts.json"
        by_short.setdefault(short_low, []).append((slug, fp, pc_fp if os.path.isfile(pc_fp) else ""))

    rev_out, pc_out = [], []
    seen_rev, seen_pc = set(), set()
    for name in unmatched_names:
        key = str(name or "").strip().lower()
        if not key or key in excl_shorts:
            continue
        cands = by_short.get(key) or []
        if len(cands) != 1:
            # Fail closed on 0 or >=2 ambiguous matches
            continue
        slug, rev_fp, pc_fp = cands[0]
        if slug.lower() in excl_slugs:
            continue
        if rev_fp not in seen_rev:
            seen_rev.add(rev_fp)
            rev_out.append(rev_fp)
        if pc_fp and pc_fp not in seen_pc:
            seen_pc.add(pc_fp)
            pc_out.append(pc_fp)
    return rev_out, pc_out


def repo_paths_from_aggregate(agg, explicit_repos=None):
    """Recover deterministic repo_paths from aggregate.json when render/diff omits --repo."""
    exp = [str(r).strip() for r in (explicit_repos or []) if str(r or "").strip()]
    if exp:
        return exp
    meta = agg.get("meta") if isinstance(agg, dict) and isinstance(agg.get("meta"), dict) else {}
    resolved = meta.get("resolved_repos")
    if isinstance(resolved, list):
        paths = [
            str(r.get("path") or "").strip()
            for r in resolved
            if isinstance(r, dict) and str(r.get("path") or "").strip()
        ]
        return list(dict.fromkeys(paths))
    # Legacy aggregate.json fallback: meta.repos
    repos = meta.get("repos")
    if isinstance(repos, list):
        paths = [
            str(r.get("path") or "").strip()
            for r in repos
            if isinstance(r, dict) and not r.get("unreadable") and str(r.get("path") or "").strip()
        ]
        return list(dict.fromkeys(paths))
    return []
