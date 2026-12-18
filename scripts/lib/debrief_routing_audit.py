#!/usr/bin/env python3
"""Routing audit helpers: git/PR ref extraction, concrete check classification, and shadow-rerun auditing."""
import json
import os
import re
import sys
from collections import defaultdict

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from debrief_common import safe_int, safe_key, truncate_text  # noqa: E402
from debrief_side_effects import _LEAD_WRAPPER_RE, _split_shell_segments, _split_shell_words  # noqa: E402

DEFAULT_BRANCHES = frozenset({"main", "master", "head"})
VALID_SHADOW_VERDICTS = frozenset({"match", "miss", "better_strong", "better_cheap"})
VALID_SAMPLE_TIERS = frozenset({"fast", "standard", "frontier", "unknown"})

_PR_URL_RE = re.compile(
    r"https?://github\.com/([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)/pull/([1-9][0-9]*)(?=[/?#\s'\"`,;)\]}]|$)",
    re.IGNORECASE,
)
_REPO_SLUG_RE = re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")
_HEX_SHA_RE = re.compile(r"^[0-9a-fA-F]{7,40}$")
_BAD_BRANCH_CHARS_RE = re.compile(r"[\s$`|;&<>()*?{}\[\]'\"\\]")
_VAR_ASSIGN_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*=")
_TEST_SCRIPT_RE = re.compile(
    r"(?:^|/)(?:scripts/)?(?:run-tests\.sh|tests/test-[A-Za-z0-9._-]+\.(?:sh|py|mjs)|"
    r"(?:test|verify|check|lint|validate)-[A-Za-z0-9._-]+\.(?:sh|py|mjs)|lint\.(?:sh|py|mjs))$"
)

_GIT_GLOBAL_VAL_FLAGS = frozenset({"-C", "-c", "--git-dir", "--work-tree", "--namespace", "--config-env", "--exec-path"})
_GIT_PUSH_VAL_FLAGS = frozenset({"-o", "--push-option", "--repo", "--receive-pack", "--exec"})
_GIT_SHORT_DELETE_RE = re.compile(r"^-[a-zA-Z]*d[a-zA-Z]*$")
_GH_PR_TARGET_SUBCMDS = frozenset({"merge", "edit", "checks", "view", "review", "comment", "ready"})
_GH_PR_VAL_FLAGS_BY_SUB = {
    "create": frozenset({
        "-t", "--title", "-b", "--body", "-F", "--body-file", "-B", "--base", "-H", "--head",
        "-l", "--label", "--add-label", "-a", "--assignee", "--add-assignee",
        "-r", "--reviewer", "--add-reviewer", "-m", "--milestone",
        "-p", "--project", "--add-project", "-T", "--template", "--recover",
    }),
    "edit": frozenset({
        "-t", "--title", "-b", "--body", "-F", "--body-file", "-B", "--base",
        "-l", "--add-label", "--remove-label", "-a", "--add-assignee", "--remove-assignee",
        "-r", "--add-reviewer", "--remove-reviewer", "-m", "--milestone",
        "-p", "--add-project", "--remove-project",
    }),
    "merge": frozenset({
        "-t", "--subject", "-b", "--body", "-F", "--body-file",
        "--match-head-commit", "--author-email",
    }),
    "review": frozenset({"-b", "--body", "-F", "--body-file"}),
    "comment": frozenset({"-b", "--body", "-F", "--body-file"}),
    "checks": frozenset({"-i", "--interval", "--json", "-q", "--jq", "-t", "--template"}),
    "view": frozenset({"--json", "-q", "--jq", "-t", "--template"}),
    "ready": frozenset(),
}
_INSPECT_CMDS = frozenset({
    "echo", "printf", "grep", "egrep", "fgrep", "rg", "ag", "cat", "head",
    "tail", "less", "more", "which", "whereis", "type", "man", "true", "false",
})
_WRAPPER_CMDS = frozenset({"env", "command", "sudo", "nohup", "time", "nice", "npx", "pnpx", "bunx", "uvx"})

_DIRECT_BIN_CHECKS = {
    **{k: "test" for k in ("pytest", "vitest", "jest", "mocha", "rspec", "phpunit", "ctest")},
    **{k: "lint" for k in (
        "shellcheck", "eslint", "ruff", "flake8", "pylint", "golangci-lint", "clippy",
        "rubocop", "biome", "stylelint", "yamllint", "hadolint", "markdownlint",
        "markdownlint-cli", "markdownlint-cli2",
    )},
    **{k: "typecheck" for k in ("tsc", "mypy", "pyright", "basedpyright", "pyre", "flow")},
    **{k: "schema" for k in ("jsonschema", "ajv", "spectral", "sqlfluff", "kubeval", "kubeconform")},
}
_PY_MOD_CHECKS = {
    "pytest": "test", "unittest": "test", "ruff": "lint", "flake8": "lint",
    "pylint": "lint", "mypy": "typecheck", "pyright": "typecheck", "pyre": "typecheck",
    "jsonschema": "schema", "py_compile": "syntax",
}
_SUBCMD_CHECKS = {
    ("go", "test"): "test", ("go", "vet"): "typecheck", ("go", "build"): "build",
    ("cargo", "test"): "test", ("cargo", "clippy"): "lint", ("cargo", "check"): "typecheck", ("cargo", "build"): "build",
    ("buf", "lint"): "schema", ("prisma", "validate"): "schema",
    ("terraform", "validate"): "schema", ("tofu", "validate"): "schema", ("terragrunt", "validate"): "schema",
    ("helm", "lint"): "schema",
    ("deno", "test"): "test", ("deno", "check"): "typecheck", ("deno", "lint"): "lint",
    ("dotnet", "test"): "test", ("dotnet", "build"): "build",
    ("bazel", "test"): "test", ("bazel", "build"): "build",
    ("mix", "test"): "test",
    ("swift", "test"): "test", ("swift", "build"): "build",
    ("dart", "test"): "test", ("dart", "analyze"): "typecheck",
    ("flutter", "test"): "test", ("flutter", "analyze"): "typecheck",
    ("pre-commit", "run"): "lint",
}
_MASKED_OR_RE = re.compile(r"\|\|\s*(?:true|:|echo\b|printf\b)")
_SET_ERR_RE = re.compile(r"\bset\s+(?:-[a-zA-Z]*e[a-zA-Z]*|-o\s+errexit)\b")


def _unquote(tok):
    s = str(tok or "").strip()
    return s[1:-1] if len(s) >= 2 and s[0] == s[-1] and s[0] in ("'", '"') else s


def _clean_branch(raw):
    s = _unquote(raw).strip()
    if s.startswith("refs/heads/"):
        s = s[len("refs/heads/"):]
    if (
        not s or s.startswith(("refs/tags/", "refs/remotes/", "-", ":"))
        or "://" in s or ".." in s or _BAD_BRANCH_CHARS_RE.search(s)
        or s.lower() in DEFAULT_BRANCHES or not re.search(r"[A-Za-z0-9]", s)
    ):
        return ""
    return s[:120]


def _clean_repo_slug(raw):
    s = re.sub(r"^(?:https?://)?github\.com/", "", _unquote(raw).strip(), flags=re.IGNORECASE)
    s = re.sub(r"\.git$", "", s, flags=re.IGNORECASE).strip("/")
    return s if _REPO_SLUG_RE.match(s) else ""


def _clean_commit(raw):
    s = str(raw or "").strip()
    return s.lower()[:12] if s and _HEX_SHA_RE.match(s) else ""


def _parse_git_segment(words, branches):
    """Extract non-default branch names from a tokenized git command."""
    i, n = 1, len(words)
    while i < n:
        tok = _unquote(words[i])
        if tok in _GIT_GLOBAL_VAL_FLAGS:
            i += 2
        elif tok.startswith("-"):
            i += 1
        else:
            break
    if i >= n:
        return
    sub = _unquote(words[i]).lower()
    args = [_unquote(w) for w in words[i + 1:]]

    if sub in ("checkout", "switch", "worktree"):
        if sub == "worktree" and (not args or args[0].lower() != "add"):
            return
        flags = ("-c", "-C", "--create", "--force-create") if sub == "switch" else ("-b", "-B")
        j = 1 if sub == "worktree" else 0
        while j < len(args):
            tok = args[j]
            if tok in flags and j + 1 < len(args):
                br = _clean_branch(args[j + 1])
                if br:
                    branches.add(br)
                j += 2
            elif sub == "switch" and tok.startswith(("--create=", "--force-create=")):
                br = _clean_branch(tok.split("=", 1)[1])
                if br:
                    branches.add(br)
                j += 1
            elif sub == "worktree" and tok in ("--reason", "--orphan"):
                j += 2
            else:
                j += 1
    elif sub == "push":
        pos, j, after_dd, is_delete = [], 0, False, False
        while j < len(args):
            tok = args[j]
            if not after_dd:
                if tok == "--":
                    after_dd = True; j += 1; continue
                if tok in _GIT_PUSH_VAL_FLAGS:
                    j += 2; continue
                if tok == "--delete" or _GIT_SHORT_DELETE_RE.match(tok):
                    is_delete = True; j += 1; continue
                if tok.startswith("-"):
                    j += 1; continue
            pos.append(tok)
            j += 1
        if is_delete:
            return
        for spec in pos[1:]:
            ref = spec.lstrip("+")
            if not ref or ref.startswith(":"):
                continue
            br = _clean_branch(ref.split(":", 1)[1] if ":" in ref else ref)
            if br:
                branches.add(br)


def _parse_gh_segment(words, branches, pr_refs):
    """Extract branch/PR references from a tokenized gh pr command."""
    if len(words) < 3 or _unquote(words[1]).lower() != "pr":
        return
    sub = _unquote(words[2]).lower()
    if sub == "list" or (sub != "create" and sub not in _GH_PR_TARGET_SUBCMDS):
        return

    val_flags = _GH_PR_VAL_FLAGS_BY_SUB.get(sub, frozenset())
    args = [_unquote(w) for w in words[3:]]
    repo, saw_repo_flag, head_branches, positionals, j, after_dd = "", False, [], [], 0, False
    while j < len(args):
        tok = args[j]
        if not after_dd:
            if tok == "--":
                after_dd = True; j += 1; continue
            if tok in ("-R", "--repo"):
                saw_repo_flag = True
                repo = _clean_repo_slug(args[j + 1]) if j + 1 < len(args) else ""
                j += 2 if j + 1 < len(args) else 1
                continue
            if tok.startswith("--repo="):
                saw_repo_flag = True
                repo = _clean_repo_slug(tok.split("=", 1)[1])
                j += 1; continue
            if tok.startswith("-R") and len(tok) > 2:
                saw_repo_flag = True
                repo = _clean_repo_slug(tok[2:])
                j += 1; continue
            if sub == "create" and (
                (tok in ("-H", "--head") and j + 1 < len(args))
                or tok.startswith("--head=")
                or (tok.startswith("-H") and len(tok) > 2)
            ):
                if "=" in tok:
                    raw_h = tok.split("=", 1)[1]; j += 1
                elif tok.startswith("-H") and len(tok) > 2:
                    raw_h = tok[2:]; j += 1
                else:
                    raw_h = args[j + 1]; j += 2
                br = _clean_branch(raw_h.split(":", 1)[1] if ":" in raw_h else raw_h)
                if br:
                    head_branches.append(br)
                continue
            if tok in val_flags:
                j += 2; continue
            if tok.startswith("-"):
                j += 1; continue
        positionals.append(tok)
        j += 1

    if sub == "create":
        if not saw_repo_flag:
            branches.update(head_branches)
        return

    if sub in _GH_PR_TARGET_SUBCMDS and positionals:
        if saw_repo_flag and not repo:
            return
        target = positionals[0].lstrip("#")
        if re.fullmatch(r"[1-9][0-9]*", target):
            pr_refs.add((repo, int(target)))


def extract_git_pr_refs(commands, base_branch="", base_commit=""):
    """Extract sorted unique non-default branches, PR refs, and short commit SHAs."""
    branches, pr_refs, commits = set(), set(), set()
    if _clean_branch(base_branch):
        branches.add(_clean_branch(base_branch))
    if _clean_commit(base_commit):
        commits.add(_clean_commit(base_commit))

    for item in (commands or []):
        raw_cmd = item[0] if isinstance(item, (tuple, list)) and item else item
        if not isinstance(raw_cmd, str) or not raw_cmd.strip():
            continue
        for raw_seg in _split_shell_segments(raw_cmd):
            for m in _PR_URL_RE.finditer(raw_seg):
                slug, num = _clean_repo_slug(m.group(1)), safe_int(m.group(2), 0)
                if slug and num > 0:
                    pr_refs.add((slug, num))
            seg = _LEAD_WRAPPER_RE.sub("", raw_seg.strip()).strip()
            words = _split_shell_words(seg) if seg else []
            if not words:
                continue
            lead = os.path.basename(_unquote(words[0])).lower()
            if lead == "git":
                _parse_git_segment(words, branches)
            elif lead == "gh":
                _parse_gh_segment(words, branches, pr_refs)

    return {
        "branches": sorted(branches),
        "pr_refs": [
            {"repo": repo, "number": num}
            for repo, num in sorted(pr_refs, key=lambda kv: (kv[0].lower(), kv[1]))
        ],
        "commits": sorted(commits),
    }


def _strip_cmd_wrappers(words):
    idx, n = 0, len(words)
    while idx < n:
        w = _unquote(words[idx])
        if _VAR_ASSIGN_RE.match(w) and not w.startswith(("/", ".")):
            idx += 1; continue
        base = os.path.basename(w).lower()
        if base in _WRAPPER_CMDS:
            idx += 1
            while idx < n and _unquote(words[idx]).startswith("-"):
                idx += 1
            continue
        if base == "timeout":
            idx += 1
            while idx < n and _unquote(words[idx]).startswith("-"):
                idx += 1
            idx = min(n, idx + 1)
            continue
        if (base in ("uv", "poetry", "pipenv") and idx + 1 < n and _unquote(words[idx + 1]).lower() == "run") or (
            base == "bundle" and idx + 1 < n and _unquote(words[idx + 1]).lower() == "exec"
        ):
            idx += 2; continue
        break
    return words[idx:]


def _classify_segment_kinds(seg, depth=0):
    """Classify one shell segment into concrete verification check family list."""
    words = _strip_cmd_wrappers(_split_shell_words(seg.strip()))
    if not words:
        return []
    raw0 = _unquote(words[0])
    lead = os.path.basename(raw0).lower()
    if lead in _INSPECT_CMDS:
        return []
    rest = [_unquote(w) for w in words[1:]]
    rest_low = [w.lower() for w in rest]
    sub = next((w for w in rest_low if not w.startswith("-")), "")

    if _TEST_SCRIPT_RE.search(raw0):
        return ["test"]
    if lead in ("bash", "sh", "zsh"):
        if "-n" in rest_low:
            return ["syntax"]
        if depth == 0:
            for i, tok in enumerate(rest):
                if tok in ("-c", "-lc") and i + 1 < len(rest):
                    return classify_check_commands(rest[i + 1], _depth=1)
        return ["test"] if any(not t.startswith("-") and _TEST_SCRIPT_RE.search(t) for t in rest) else []
    if lead in _DIRECT_BIN_CHECKS:
        return [_DIRECT_BIN_CHECKS[lead]]
    if (lead, sub) in _SUBCMD_CHECKS:
        return [_SUBCMD_CHECKS[(lead, sub)]]
    if lead in ("python", "python3") or re.fullmatch(r"python3\.\d+", lead):
        for i, tok in enumerate(rest_low):
            if tok == "-m" and i + 1 < len(rest_low) and rest_low[i + 1] in _PY_MOD_CHECKS:
                return [_PY_MOD_CHECKS[rest_low[i + 1]]]
        return []
    if lead == "node":
        if "--test" in rest_low:
            return ["test"]
        return ["syntax"] if "--check" in rest_low else []
    if lead in ("npm", "pnpm", "yarn", "bun"):
        non_flags = [w for w in rest_low if not w.startswith("-")]
        if not non_flags:
            return []
        target = non_flags[1] if (non_flags[0] == "run" and len(non_flags) > 1) else non_flags[0]
        for pref, fam in (
            ("test", "test"), ("check", "lint"), ("verify", "test"), ("ci", "test"),
            ("validate", "schema"), ("format:check", "lint"), ("fmt:check", "lint"),
            ("build", "build"), ("lint", "lint"), ("typecheck", "typecheck"), ("type-check", "typecheck"),
        ):
            if target == pref or target.startswith(pref + ":") or target.startswith(pref + "-") or (pref == "test" and target == "t"):
                return [fam]
        return []
    if lead in ("mvn", "mvnw", "gradle", "gradlew"):
        if "test" in rest_low:
            return ["test"]
        return ["build"] if any(t in rest_low for t in ("compile", "package", "test-compile", "build", "assemble")) else []
    if lead in ("make", "just", "task"):
        non_flags = [w for w in rest_low if not w.startswith("-") and "=" not in w]
        for tok in non_flags:
            for pref, fam in (
                ("test", "test"), ("check", "lint"), ("verify", "test"), ("ci", "test"),
                ("lint", "lint"), ("fmt-check", "lint"), ("typecheck", "typecheck"), ("build", "build"),
            ):
                if tok == pref or tok.startswith(pref + "-") or tok.startswith(pref + "_"):
                    return [fam]
        return []
    if lead == "cmake":
        return ["build"] if "--build" in rest_low else []
    return []


def classify_check_commands(cmd, _depth=0):
    """Return ordered unique concrete check families found across segments of cmd."""
    if not isinstance(cmd, str) or not cmd.strip():
        return []
    found, seen = [], set()
    for raw_seg in _split_shell_segments(cmd):
        for kind in _classify_segment_kinds(raw_seg, depth=_depth):
            if kind and kind not in seen:
                seen.add(kind)
                found.append(kind)
    return found


def classify_check_command(cmd):
    """Return the first concrete check family for cmd, or '' if not a check command."""
    kinds = classify_check_commands(cmd)
    return kinds[0] if kinds else ""


def has_masked_check_exit(cmd):
    """Return True if a check command's exit status is masked (e.g. `|| true`, `|| :`, `; echo done`)."""
    if not isinstance(cmd, str) or not cmd.strip():
        return False
    if _MASKED_OR_RE.search(cmd):
        # Check whether the segment immediately preceding `|| true/:/echo` is a check command.
        for m in _MASKED_OR_RE.finditer(cmd):
            prefix = cmd[:m.start()]
            segs = _split_shell_segments(prefix)
            if segs and _classify_segment_kinds(segs[-1]):
                return True
    # Unguarded `; <non-check>` after a check without `set -e` masks the check exit code.
    if ";" in cmd and not _SET_ERR_RE.search(cmd):
        parts = [p.strip() for p in cmd.split(";") if p.strip()]
        if len(parts) >= 2:
            last_is_check = bool(classify_check_commands(parts[-1]))
            earlier_has_check = any(classify_check_commands(p) for p in parts[:-1])
            if earlier_has_check and not last_is_check:
                return True
    return False


def _meta_non_path_errors(meta):
    if "non_path_errors" in meta and meta.get("non_path_errors") is not None:
        return max(0, safe_int(meta.get("non_path_errors"), 0))
    total = sum(safe_int(v, 0) for v in (meta.get("errors") or {}).values()) if isinstance(meta.get("errors"), dict) else 0
    ec = meta.get("error_categories") if isinstance(meta.get("error_categories"), dict) else {}
    excluded = (
        safe_int(ec.get("File Not Found"), 0)
        + safe_int(ec.get("Hook Blocked"), 0)
        + safe_int(ec.get("User Rejected"), 0)
    )
    return max(0, total - excluded)


def _meta_check_failures_total(meta):
    if "check_failures_total" in meta and meta.get("check_failures_total") is not None:
        return max(0, safe_int(meta.get("check_failures_total"), 0))
    cf = meta.get("check_failures")
    return sum(max(0, safe_int(v, 0)) for v in cf.values()) if isinstance(cf, dict) else 0


def _session_escapes_count(review_escapes, key, sid):
    if not isinstance(review_escapes, dict):
        return 0
    src = review_escapes.get("per_session") if isinstance(review_escapes.get("per_session"), dict) else review_escapes
    for cand in (key, sid):
        val = src.get(cand)
        if isinstance(val, int):
            return max(0, val)
        if isinstance(val, dict):
            return max(0, safe_int(val.get("real_escape_prs"), 0) or (safe_int(val.get("real_p1"), 0) + safe_int(val.get("real_p2"), 0)))
    return 0


def sample_clean_cheap_sessions(
    metas, facets=None, review_escapes=None,
    tiers=("fast", "standard"), shapes=None, harnesses=None, limit=10,
):
    """Deterministically select a stratified sample of clean-looking cheap sessions for shadow reruns."""
    if isinstance(metas, dict):
        metas_dict = {k: m for k, m in metas.items() if isinstance(m, dict)}
    elif isinstance(metas, list):
        metas_dict = {safe_key(m.get("harness"), m.get("id")): m for m in metas if isinstance(m, dict)}
    else:
        return []
    max_items = max(0, safe_int(limit, 10))
    if not metas_dict or max_items == 0:
        return []

    target_tiers = {str(t).strip().lower() for t in (tiers or ("fast", "standard")) if str(t).strip()}
    target_shapes = {str(s).strip() for s in (shapes or ()) if str(s).strip()} or None
    target_harnesses = {str(h).strip().lower() for h in (harnesses or ()) if str(h).strip()} or None
    facets_map = facets if isinstance(facets, dict) else {}

    from debrief_routing import classify_model_tier, clean_model_name, load_model_tier_overrides

    overrides = load_model_tier_overrides()
    strata = defaultdict(list)
    for k in sorted(metas_dict):
        m = metas_dict[k]
        harness = str(m.get("harness") or "unknown").strip().lower()
        if target_harnesses and harness not in target_harnesses:
            continue
        sid = str(m.get("id") or k).strip()
        model = clean_model_name(m.get("primary_model") or m.get("model") or "")
        if not model:
            tbm = m.get("tokens_by_model") if isinstance(m.get("tokens_by_model"), dict) else {}
            cands = sorted(clean_model_name(mn) for mn in tbm if clean_model_name(mn))
            model = cands[0] if cands else "unknown"
        tier = str(m.get("model_tier") or "").strip().lower()
        if tier not in VALID_SAMPLE_TIERS or (tier == "unknown" and model != "unknown"):
            tier = classify_model_tier(model, overrides=overrides)
        if tier not in target_tiers:
            continue
        shape = str(m.get("task_shape") or "").strip()
        if (target_shapes is not None and shape not in target_shapes) or (target_shapes is None and (not shape or shape == "conversation_only")):
            continue
        t_calls = safe_int(m.get("tool_calls"), 0) or sum(safe_int(v, 0) for v in (m.get("tools") or {}).values())
        if t_calls < 3 or _meta_check_failures_total(m) != 0 or _meta_non_path_errors(m) != 0 or _session_escapes_count(review_escapes, k, sid) != 0:
            continue
        facet = facets_map.get(k) if isinstance(facets_map.get(k), dict) else {}
        last_ep = float(m.get("last_epoch") or m.get("first_epoch") or m.get("source_mtime") or 0.0)
        item = {
            "session_id": sid, "harness": harness,
            "project": os.path.basename(str(m.get("project") or "").rstrip("/")) or "unknown",
            "task_shape": shape, "model": model, "model_tier": tier, "tool_calls": t_calls,
            "check_runs": dict(m.get("check_runs") or {}) if isinstance(m.get("check_runs"), dict) else {},
            "goal": truncate_text(facet.get("underlying_goal") or "", 200),
            "shadow_template": {
                "session_id": sid, "harness": harness, "task_shape": shape,
                "cheap_model": model, "strong_model": "", "verdict": "", "notes": "",
            },
        }
        strata[(shape, harness, model)].append((-last_ep, -t_calls, sid, item))

    ordered_keys = sorted(strata.keys())
    queues = {sk: [x[3] for x in sorted(strata[sk], key=lambda t: (t[0], t[1], t[2]))] for sk in ordered_keys}
    selected, idx = [], 0
    while len(selected) < max_items and ordered_keys:
        progressed = False
        for sk in ordered_keys:
            if idx < len(queues[sk]):
                selected.append(queues[sk][idx])
                progressed = True
                if len(selected) >= max_items:
                    break
        if not progressed:
            break
        idx += 1
    return selected


def _read_eval_items(path):
    try:
        with open(path, encoding="utf-8", errors="replace") as fh:
            text = fh.read()
    except OSError as exc:
        raise SystemExit(f"aggregate: cannot read --routing-evals path {path!r}: {exc}")
    if not path.lower().endswith(".jsonl"):
        try:
            parsed = json.loads(text)
        except ValueError as exc:
            raise SystemExit(f"aggregate: invalid JSON in --routing-evals file {path!r}: {exc}")
        if isinstance(parsed, dict) and isinstance(parsed.get("results"), list):
            return [r for r in parsed["results"] if isinstance(r, dict)]
        if isinstance(parsed, list):
            return [r for r in parsed if isinstance(r, dict)]
        if isinstance(parsed, dict):
            return [parsed] if parsed.get("verdict") else []
        raise SystemExit(
            f"aggregate: invalid JSON in --routing-evals file {path!r}: expected JSON object, array, or {{\"results\": [...]}}"
        )
    items = []
    for line in text.splitlines():
        s = line.strip()
        if not s:
            continue
        try:
            obj = json.loads(s)
        except ValueError:
            continue
        if isinstance(obj, dict):
            items.append(obj)
    return items


def load_routing_evals(paths):
    """Load and validate JSON/JSONL shadow-rerun routing comparison records."""
    raw_paths = [paths] if isinstance(paths, str) else list(paths or [])
    clean_paths = [str(raw).strip() for raw in raw_paths if raw and str(raw).strip()]
    files, seen = [], set()
    for raw in clean_paths:
        ap = os.path.abspath(raw)
        if os.path.isfile(ap):
            cands = [ap]
        elif os.path.isdir(ap):
            try:
                entries = sorted(os.listdir(ap))
            except OSError as exc:
                raise SystemExit(f"aggregate: cannot read --routing-evals path {raw!r}: {exc}")
            cands = [os.path.join(ap, fn) for fn in entries if fn.lower().endswith((".json", ".jsonl"))]
        else:
            raise SystemExit(f"aggregate: cannot read --routing-evals path {raw!r}: not found or unreadable")
        for fp in cands:
            if os.path.isfile(fp) and fp not in seen:
                seen.add(fp)
                files.append(fp)

    records, dedup_idx = [], {}
    for fp in files:
        for raw in _read_eval_items(fp):
            verdict = str(raw.get("verdict") or "").strip().lower()
            if verdict not in VALID_SHADOW_VERDICTS:
                continue
            rec = {
                "session_id": str(raw.get("session_id") or "").strip()[:120],
                "harness": str(raw.get("harness") or "").strip().lower()[:40],
                "task_shape": str(raw.get("task_shape") or "").strip()[:60],
                "cheap_model": str(raw.get("cheap_model") or raw.get("model") or "").strip()[:60],
                "strong_model": str(raw.get("strong_model") or "").strip()[:60],
                "verdict": verdict,
                "notes": truncate_text(raw.get("notes") or "", 240),
            }
            if rec["session_id"]:
                dkey = (rec["session_id"], rec["harness"], rec["cheap_model"], rec["strong_model"])
                if dkey in dedup_idx:
                    records[dedup_idx[dkey]] = rec
                    continue
                dedup_idx[dkey] = len(records)
            records.append(rec)
    if clean_paths and not records:
        raise SystemExit(
            f"aggregate: no valid routing eval records loaded from --routing-evals ({', '.join(clean_paths)})"
        )
    return records


def summarize_shadow_audit(eval_records):
    """Summarize shadow-rerun comparisons into overall and per-(harness, shape, model) silent miss stats."""
    valid = [
        r for r in (eval_records or [])
        if isinstance(r, dict) and str(r.get("verdict") or "").strip().lower() in VALID_SHADOW_VERDICTS
    ]
    if not valid:
        return None
    total, silent_misses, matches = len(valid), 0, 0
    buckets = defaultdict(lambda: {"sampled": 0, "misses": 0})
    for r in valid:
        is_miss = str(r.get("verdict") or "").strip().lower() in ("miss", "better_strong")
        silent_misses += 1 if is_miss else 0
        matches += 0 if is_miss else 1
        key = (
            str(r.get("harness") or "unknown").strip().lower() or "unknown",
            str(r.get("task_shape") or "unknown").strip() or "unknown",
            str(r.get("cheap_model") or r.get("model") or "unknown").strip() or "unknown",
        )
        buckets[key]["sampled"] += 1
        if is_miss:
            buckets[key]["misses"] += 1

    by_shape_model = [
        {
            "harness": h, "task_shape": sh, "model": mdl,
            "sampled": b["sampled"], "misses": b["misses"], "matches": b["sampled"] - b["misses"],
            "miss_rate_pct": round(100.0 * b["misses"] / float(b["sampled"]), 1),
        }
        for (h, sh, mdl), b in sorted(
            buckets.items(),
            key=lambda kv: (-(kv[1]["misses"] / float(kv[1]["sampled"])), -kv[1]["misses"], -kv[1]["sampled"], kv[0]),
        )
    ]
    return {
        "total_sampled": total,
        "silent_misses": silent_misses,
        "matches": matches,
        "silent_miss_rate_pct": round(100.0 * silent_misses / float(total), 1),
        "by_shape_model": by_shape_model,
    }
