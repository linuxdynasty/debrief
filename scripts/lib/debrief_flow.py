#!/usr/bin/env python3
"""Flow Determinism Engine: Stage-1 FlowTracker and Stage-3 deterministic-flow diagnostics."""
import os
import re
from collections import Counter, defaultdict

from debrief_common import EXT_LANG, canon_skill, safe_float, safe_int, safe_key
from debrief_evidence import (
    _SUDO_PIPE_PW_RE,
    _redact_secrets_and_paths,
    _strip_leading_sensitive_env,
)
from debrief_routing_audit import classify_check_commands, has_masked_check_exit
from debrief_side_effects import _split_shell_segments, _split_shell_words
from debrief_topology import build_session_tree

SKILL_MAX_BYTES = 15_000
MAX_SESSION_CHAINS = 12
MAX_CHAIN_STEPS = 4
MAX_STEP_LEN = 48

DETERMINISM_HIERARCHY = (
    "code_check_ci_gate",
    "script_make_target",
    "hook_guard",
    "skill_or_agents_prose",
    "model_escalation",
)
RUNG_LABELS = {
    1: "Check / CI Gate",
    2: "Script / Make Target",
    3: "Hook Guard",
    4: "Skill / Rules (<15 KB)",
    5: "Model Escalation",
}

_DOC_EXTS = frozenset({
    ".md", ".mdx", ".txt", ".rst", ".adoc", ".org", ".svg", ".png", ".jpg", ".jpeg", ".gif", ".webp", ".ico", ".pdf",
})
_CODE_EXTS = frozenset(k for k, v in EXT_LANG.items() if v != "Markdown") | frozenset({
    ".mk", ".gradle", ".kts", ".kt", ".swift", ".dart", ".ex", ".exs", ".zig", ".php", ".lua", ".nix",
    ".vue", ".svelte", ".astro", ".cjs", ".cts", ".mts", ".scss", ".sass", ".less", ".graphql", ".gql",
})
_CODE_BASENAMES = frozenset({
    "makefile", "gnumakefile", "justfile", "taskfile.yml", "taskfile.yaml", "dockerfile",
    "package.json", "pyproject.toml", "cargo.toml", "go.mod", "go.sum", "gemfile", "rakefile",
    "cmakelists.txt", "build.gradle", "pom.xml", "chart.yaml", "compose.yaml", "compose.yml",
    "docker-compose.yml", "docker-compose.yaml",
})
_SCRATCH_PATH_RE = re.compile(
    r"(?:^|/)(?:"
    r"\.(?:gemini|t3|claude|codex|opencode|muse|cursor)/(?:[^/]+/)*(?:brain|scratch|artifacts|tmp|plans)"
    r"|scratch-workspaces|\.system_generated"
    r")(?:/|$)|^(?:/private)?/(?:tmp|var/tmp|var/folders)/",
    re.IGNORECASE,
)

_WRAPPER_BINS = frozenset({
    "env", "command", "time", "nohup", "nice", "sudo", "rtk", "npx", "pnpx", "bunx", "uvx",
})
_VAR_ASSIGN_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*=")
_SAFE_TOKEN_RE = re.compile(r"^[a-z][a-z0-9:._-]{0,24}$")
_SAFE_SCRIPT_RE = re.compile(r"^[A-Za-z0-9._-]{1,40}\.(?:sh|py|mjs|js)$")

_ONE_LEVEL_CLIS = frozenset({
    "git", "go", "cargo", "make", "just", "task", "kubectl", "helm", "terraform", "tofu",
    "ruff", "uv", "poetry", "pip", "pip3", "buf", "prisma", "deno", "bun", "dotnet", "bazel",
    "mix", "swift", "dart", "flutter", "pre-commit", "docker", "podman", "alembic", "flyway",
    "atlas", "sqlc", "biome", "npm", "pnpm", "yarn", "mvn", "mvnw", "gradle", "gradlew", "cmake",
})
_SINGLE_PURPOSE_VAL_FLAGS = frozenset({"-k", "-m", "-c", "-f", "-o", "-p", "-t", "-u", "-H", "-d", "-e", "-n", "-w"})
_TWO_LEVEL_PREFIXES = {
    ("gh", "pr"), ("gh", "release"), ("gh", "run"), ("gh", "issue"),
    ("docker", "compose"), ("podman", "compose"),
    ("git", "worktree"), ("git", "submodule"),
    ("npm", "run"), ("pnpm", "run"), ("yarn", "run"), ("bun", "run"),
}
_ALLOWLISTED_FLAGS = frozenset({
    "--fix", "--check", "--dry-run", "--race", "--json", "--watch", "--no-verify",
    "--build", "--release", "--test", "--frozen", "--locked",
})

_DROPPED_SHELL_LEADS = frozenset({
    "cd", "export", "set", "unset", "true", "false", "sleep", "echo", "printf",
    "for", "do", "done", "if", "then", "else", "elif", "fi", "while", "until",
    "case", "esac", "in", "function", "break", "continue", "return", "shift",
    "local", "declare", "readonly", "trap", "wait", "eval", "exec", "read",
    "select", "source", ".", "from", "where",
})

_TRIVIAL_INSPECT_STEPS = frozenset({
    "ls", "pwd", "cd", "cat", "head", "tail", "echo", "printf", "rg", "grep", "egrep", "fgrep",
    "find", "fd", "which", "whereis", "type", "sleep", "true", "false", "wc", "sort", "uniq",
    "awk", "sed", "less", "more", "cut", "tr", "tee", "jq", "xargs", "export", "set", "unset",
    "mkdir", "touch", "test", "[", "basename", "dirname", "realpath", "readlink", "date", "uname",
    "base64", "stat", "du", "df", "env", "printenv", "whoami", "id", "hostname", "ps", "pgrep",
    "git status", "git diff", "git log", "git show", "git branch", "git rev-parse", "git remote",
})
_ROUTINE_GIT_STEPS = frozenset({
    "git status", "git diff", "git log", "git show", "git branch", "git rev-parse", "git remote",
    "git add", "git commit", "git push", "git pull", "git fetch", "git checkout", "git switch",
    "git stash", "git merge", "git rebase", "git restore", "git reset", "git tag", "git cherry-pick",
})
_INLINE_MUTATION_RE = re.compile(
    r"(?:\bsed\s+(?:-[a-zA-Z]*i|--in-place)\b|\bgofmt\s+-w\b|\bprettier\s+[^|;&]*--write\b|"
    r"\bruff\s+format\b|\bblack\s+(?!.*--check)|\brustfmt\b|\bgit\s+apply\b|\bpatch\s+)",
    re.IGNORECASE,
)
_MECHANICAL_PR_CATEGORIES = frozenset({
    "generated-drift-risk", "contract-mismatch", "missing-coverage", "missing-proof",
    "false-green-proof", "redaction-bypass", "security-bypass", "scope-smuggling",
    "evidence-overclaim", "correctness-boundary", "rollback-risk", "wrong-aggregation",
    "lint-format", "type-error", "schema-drift",
})
_IGNORED_FAILURE_CATS = frozenset({"File Not Found", "Hook Blocked", "User Rejected"})


def _unquote(tok):
    s = str(tok or "").strip()
    return s[1:-1] if len(s) >= 2 and s[0] == s[-1] and s[0] in ("'", '"') else s


def classify_edited_path(path):
    """Classify an edited file path as 'code', 'doc', or 'other'."""
    raw = str(path or "").strip()
    if not raw:
        return "other"
    norm = raw.replace("\\", "/")
    if _SCRATCH_PATH_RE.search(norm):
        return "other"
    base = os.path.basename(norm).lower()
    if not base:
        return "other"
    if base in _CODE_BASENAMES:
        return "code"
    _, ext = os.path.splitext(base)
    ext = ext.lower()
    if ext in _DOC_EXTS or base in ("license", "license.txt", "changelog", "readme"):
        return "doc"
    if ext in (".yml", ".yaml"):
        # All repo YAML/workflow/schema config files count as code edits.
        return "code"
    if ext in _CODE_EXTS:
        return "code"
    return "other"


def _strip_wrappers_for_chain(words):
    idx, n = 0, len(words)
    while idx < n:
        w = _unquote(words[idx])
        if _VAR_ASSIGN_RE.match(w) and not w.startswith(("/", ".")):
            idx += 1
            continue
        base = os.path.basename(w).lower()
        if base in _WRAPPER_BINS:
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
            idx += 2
            continue
        break
    return words[idx:]


def canonicalize_shell_step(raw_seg):
    """Return a zero-secret structural skeleton for one shell segment, or '' if dropped."""
    if not isinstance(raw_seg, str) or not raw_seg.strip():
        return ""
    cleaned = _SUDO_PIPE_PW_RE.sub(r"\1<redacted>\2", raw_seg.strip())
    cleaned = _strip_leading_sensitive_env(cleaned)
    cleaned = _redact_secrets_and_paths(cleaned)
    words = _strip_wrappers_for_chain(_split_shell_words(cleaned))
    if not words:
        return ""
    raw0 = _unquote(words[0])
    if not raw0:
        return ""
    base0 = os.path.basename(raw0)
    lead = base0.lower()
    rest = [_unquote(w) for w in words[1:]]
    rest_low = [w.lower() for w in rest]

    if lead in _DROPPED_SHELL_LEADS:
        return ""

    # Local executable script e.g. ./scripts/verify-all.sh -> script:verify-all.sh
    if ("/" in raw0 or raw0.startswith(".")) and _SAFE_SCRIPT_RE.match(base0):
        return f"script:{base0}"[:MAX_STEP_LEN]

    # Shell interpreter invoking a script or -n syntax check
    if lead in ("bash", "sh", "zsh"):
        if "-n" in rest_low:
            return f"{lead} -n"
        for tok in rest:
            if not tok.startswith("-"):
                sb = os.path.basename(tok)
                if _SAFE_SCRIPT_RE.match(sb):
                    return f"script:{sb}"[:MAX_STEP_LEN]
                break
        return ""

    # Python module invocation or local script
    if lead in ("python", "python3") or re.fullmatch(r"python3\.\d+", lead):
        for i, tok in enumerate(rest_low):
            if tok == "-m" and i + 1 < len(rest_low) and _SAFE_TOKEN_RE.match(rest_low[i + 1]):
                return f"python -m {rest_low[i + 1]}"[:MAX_STEP_LEN]
        for tok in rest:
            if not tok.startswith("-"):
                sb = os.path.basename(tok)
                if _SAFE_SCRIPT_RE.match(sb):
                    return f"script:{sb}"[:MAX_STEP_LEN]
                break
        return ""

    # Node --test / --check or local script
    if lead == "node":
        if "--test" in rest_low:
            return "node --test"
        if "--check" in rest_low:
            return "node --check"
        for tok in rest:
            if not tok.startswith("-"):
                sb = os.path.basename(tok)
                if _SAFE_SCRIPT_RE.match(sb):
                    return f"script:{sb}"[:MAX_STEP_LEN]
                break
        return ""

    if not _SAFE_TOKEN_RE.match(lead):
        return ""

    # Multi-subcommand CLIs (allowlisted structural tokens only; skip flag values)
    non_flags = []
    i = 0
    while i < len(rest_low):
        tok = rest_low[i]
        if tok in _SINGLE_PURPOSE_VAL_FLAGS:
            i += 2
            continue
        if tok.startswith("-") or "=" in tok:
            i += 1
            continue
        non_flags.append(tok)
        i += 1
    flags = [w for w in rest_low if w in _ALLOWLISTED_FLAGS]
    parts = [lead]
    if lead in _ONE_LEVEL_CLIS or lead == "gh":
        if non_flags and _SAFE_TOKEN_RE.match(non_flags[0]):
            parts.append(non_flags[0])
            if (lead, non_flags[0]) in _TWO_LEVEL_PREFIXES and len(non_flags) >= 2 and _SAFE_TOKEN_RE.match(non_flags[1]):
                parts.append(non_flags[1])
    if flags and len(parts) <= 2:
        parts.append(flags[0])
    sig = " ".join(parts)
    return sig[:MAX_STEP_LEN]


def _is_trivial_inspect_step(step):
    s = str(step or "").strip().lower()
    if not s:
        return True
    if s in _TRIVIAL_INSPECT_STEPS:
        return True
    lead = s.split()[0]
    if lead in _DROPPED_SHELL_LEADS or lead in _TRIVIAL_INSPECT_STEPS:
        return True
    if lead == "git":
        parts = s.split()
        if len(parts) >= 2 and f"git {parts[1]}" in _TRIVIAL_INSPECT_STEPS:
            return True
    return False


def _is_routine_git_step(step):
    s = str(step or "").strip().lower()
    if s in _ROUTINE_GIT_STEPS:
        return True
    parts = s.split()
    return len(parts) >= 2 and parts[0] == "git" and f"git {parts[1]}" in _ROUTINE_GIT_STEPS


def _is_trivial_or_routine_chain(steps):
    if len(steps) < 2:
        return True
    # Drop chains composed entirely of trivial inspection commands or routine git workflows.
    if all(_is_trivial_inspect_step(s) for s in steps):
        return True
    if all((_is_routine_git_step(s) or _is_trivial_inspect_step(s)) for s in steps):
        return True
    # Require at least two non-trivial action steps.
    action_steps = [s for s in steps if not _is_trivial_inspect_step(s)]
    return len(action_steps) < 2


class FlowTracker:
    """Shared Stage-1 tracker for post-edit verification and content-free command chains."""

    def __init__(self, tracks_tool_results=True):
        self._seq = 0
        self._logical_turn = 0
        self._tracks_tool_results = bool(tracks_tool_results)
        self._saw_tool_result = False
        self._anon_queue = []

        self._pending_edits = {}
        self._confirmed_edits = 0
        self._confirmed_code_edits = 0
        self._confirmed_doc_edits = 0
        self._edited_code_exts = Counter()
        self._last_edit_seq = None
        self._last_edit_turn = None
        self._last_edit_epoch = None

        self._pending_checks = {}
        self._last_passing_check_seq = None
        self._last_passing_check_turn = None
        self._last_passing_check_epoch = None
        self._last_passing_check_kind = ""
        self._passing_checks_total = 0
        self._failing_checks_total = 0

        self._compound_chains = Counter()
        self._seq_chains = Counter()
        self._seq_window = []  # list[(logical_turn, step_sig)]

    def _next_seq(self):
        self._seq += 1
        return self._seq

    def _resolve_turn(self, turn_hint=None):
        if turn_hint is not None:
            th = safe_int(turn_hint, 0)
            if th > self._logical_turn:
                self._logical_turn = th
        if self._logical_turn <= 0:
            self._logical_turn = 1
        return self._logical_turn

    def note_turn(self, turn_hint=None):
        if turn_hint is not None:
            th = safe_int(turn_hint, 0)
            if th > self._logical_turn:
                self._logical_turn = th
        else:
            self._logical_turn += 1
        return self._logical_turn

    def note_user_prompt(self):
        self._seq_window.clear()

    def _commit_edit(self, seq, turn, epoch, path):
        cls = classify_edited_path(path)
        self._confirmed_edits += 1
        if cls == "doc":
            self._confirmed_doc_edits += 1
            return
        if cls == "code":
            self._confirmed_code_edits += 1
            _, ext = os.path.splitext(os.path.basename(str(path or "")).lower())
            ext_key = ext if ext else os.path.basename(str(path or "")).lower()[:24]
            if ext_key:
                self._edited_code_exts[ext_key] += 1
            if self._last_edit_seq is None or seq >= self._last_edit_seq:
                self._last_edit_seq = seq
                self._last_edit_turn = turn
                if epoch is not None:
                    self._last_edit_epoch = safe_float(epoch, 0.0)

    def _mine_command_chains(self, raw_cmd, turn):
        segs = _split_shell_segments(raw_cmd)
        steps = []
        for seg in segs:
            st = canonicalize_shell_step(seg)
            if not st or _is_trivial_inspect_step(st):
                continue
            if not steps or steps[-1] != st:
                steps.append(st)
        if len(steps) >= 2:
            trimmed = tuple(steps[:MAX_CHAIN_STEPS])
            if not _is_trivial_or_routine_chain(trimmed):
                self._compound_chains[trimmed] += 1
            # Do not also stitch compound internal steps into cross-call window except as boundary reset.
            self._seq_window.clear()
            return
        if len(steps) == 1:
            st = steps[0]
            if _is_trivial_inspect_step(st):
                return
            # Prune stale turns (>2 turns apart)
            self._seq_window = [(t, s) for (t, s) in self._seq_window if (turn - t) <= 2]
            if self._seq_window and self._seq_window[-1][1] == st:
                self._seq_window[-1] = (turn, st)
                return
            self._seq_window.append((turn, st))
            if len(self._seq_window) > MAX_CHAIN_STEPS:
                self._seq_window = self._seq_window[-MAX_CHAIN_STEPS:]
            win_steps = [s for _, s in self._seq_window]
            for k in (2, 3):
                if len(win_steps) >= k:
                    cand = tuple(win_steps[-k:])
                    if len(set(cand)) >= 2 and not _is_trivial_or_routine_chain(cand):
                        self._seq_chains[cand] += 1

    def record_edit_attempt(self, call_id, path, tool_name="", turn=None, epoch=None):
        seq = self._next_seq()
        t = self._resolve_turn(turn)
        cid = str(call_id or "").strip()
        if not cid:
            cid = f"_anon_{seq}"
            self._anon_queue.append(cid)
        self._pending_edits[cid] = (seq, t, epoch, str(path or "").strip())
        return cid

    def record_shell_command(self, call_id, raw_cmd, turn=None, epoch=None):
        if not isinstance(raw_cmd, str) or not raw_cmd.strip():
            return str(call_id or "")
        seq = self._next_seq()
        t = self._resolve_turn(turn)
        cid = str(call_id or "").strip()
        if not cid:
            cid = f"_anon_{seq}"
            self._anon_queue.append(cid)
        self._mine_command_chains(raw_cmd, t)
        kinds = classify_check_commands(raw_cmd)
        if kinds:
            masked = has_masked_check_exit(raw_cmd)
            self._pending_checks[cid] = (seq, t, epoch, kinds, masked)
        elif _INLINE_MUTATION_RE.search(raw_cmd):
            # Inline code formatters / sed -i / git apply count as code edit when confirmed ok.
            if not re.search(r"SKILL\.md|\.md\b", raw_cmd, re.IGNORECASE):
                self._pending_edits[cid] = (seq, t, epoch, "__shell_mutation__.py")
        return cid

    def record_tool_result(self, call_id, ok, guard_blocked=False, epoch=None):
        self._saw_tool_result = True
        cid = str(call_id or "").strip()
        if not cid and self._anon_queue:
            cid = self._anon_queue.pop(0)
        elif cid and cid in self._anon_queue:
            self._anon_queue.remove(cid)

        edit_rec = self._pending_edits.pop(cid, None) if cid else None
        chk_rec = self._pending_checks.pop(cid, None) if cid else None

        if guard_blocked:
            return
        if edit_rec is not None and ok:
            seq, t, ep_call, path = edit_rec
            self._commit_edit(seq, t, ep_call if ep_call is not None else epoch, path)
        if chk_rec is not None:
            seq, t, ep_call, kinds, masked = chk_rec
            if ok:
                if not masked:
                    self._passing_checks_total += 1
                    if self._last_passing_check_seq is None or seq >= self._last_passing_check_seq:
                        self._last_passing_check_seq = seq
                        self._last_passing_check_turn = t
                        ep_eff = epoch if epoch is not None else ep_call
                        if ep_eff is not None:
                            self._last_passing_check_epoch = safe_float(ep_eff, 0.0)
                        self._last_passing_check_kind = kinds[0] if kinds else "test"
            else:
                self._failing_checks_total += 1

    def record_inline_edit(self, path, ok, tool_name="", turn=None, epoch=None, guard_blocked=False):
        cid = self.record_edit_attempt("", path, tool_name=tool_name, turn=turn, epoch=epoch)
        self.record_tool_result(cid, ok=ok, guard_blocked=guard_blocked, epoch=epoch)

    def record_inline_shell(self, raw_cmd, ok, turn=None, epoch=None, guard_blocked=False):
        cid = self.record_shell_command("", raw_cmd, turn=turn, epoch=epoch)
        self.record_tool_result(cid, ok=ok, guard_blocked=guard_blocked, epoch=epoch)

    def to_meta(self):
        has_attempts = bool(
            self._confirmed_edits
            or self._pending_edits
            or self._passing_checks_total
            or self._failing_checks_total
            or self._pending_checks
        )
        if not self._tracks_tool_results or (has_attempts and not self._saw_tool_result):
            observability = "unobservable_results"
        else:
            observability = "full"

        verified = None
        if observability == "full" and self._confirmed_code_edits > 0:
            verified = bool(
                self._last_passing_check_seq is not None
                and self._last_edit_seq is not None
                and self._last_passing_check_seq > self._last_edit_seq
            )

        # Merge compound + sequential chains (compound wins on identical signature)
        merged = {}
        for steps, cnt in self._compound_chains.items():
            key = " -> ".join(steps)
            merged[key] = {"chain": key, "steps": len(steps), "count": int(cnt), "mode": "compound"}
        for steps, cnt in self._seq_chains.items():
            key = " -> ".join(steps)
            if key in merged:
                merged[key]["count"] += int(cnt)
            else:
                merged[key] = {"chain": key, "steps": len(steps), "count": int(cnt), "mode": "sequence"}
        chains = sorted(
            merged.values(),
            key=lambda r: (-r["count"], -r["steps"], r["chain"]),
        )[:MAX_SESSION_CHAINS]

        return {
            "observability": observability,
            "code_edits_confirmed": self._confirmed_code_edits,
            "doc_edits_confirmed": self._confirmed_doc_edits,
            "edited_code_exts": dict(self._edited_code_exts.most_common(8)),
            "last_edit_turn": self._last_edit_turn,
            "last_edit_seq": self._last_edit_seq,
            "last_edit_epoch": self._last_edit_epoch,
            "last_passing_check_turn": self._last_passing_check_turn,
            "last_passing_check_seq": self._last_passing_check_seq,
            "last_passing_check_epoch": self._last_passing_check_epoch,
            "last_passing_check_kind": self._last_passing_check_kind,
            "passing_checks": self._passing_checks_total,
            "failing_checks": self._failing_checks_total,
            "verified_after_last_edit": verified,
            "command_chains": chains,
        }


# ---------------------------------------------------------------------------
# Stage-3 Flow Determinism Engine (read-only topology rollups, zero mutation)
# ---------------------------------------------------------------------------

def _meta_repo_label(meta, root_key, parent_of, metas_dict, normalize_repo_name, synthetic_repos):
    cur = root_key
    seen = set()
    while cur and cur not in seen:
        seen.add(cur)
        m = metas_dict.get(cur) or {}
        raw = str(m.get("project") or "").strip()
        if not raw:
            ws = m.get("workspaces") or []
            if isinstance(ws, list) and ws:
                raw = str(ws[0] or "").strip()
        if raw:
            norm = normalize_repo_name(raw)
            if norm and norm.lower() not in synthetic_repos:
                return norm
        cur = parent_of.get(cur)
    return ""


def _rollup_tree_verification(root_key, metas_dict, tree):
    """Evaluate post-edit verification across a root session tree without mutating metas."""
    nodes = [root_key] + list(tree["descendants_of"].get(root_key) or [])
    flows = []
    for nk in nodes:
        m = metas_dict.get(nk)
        if not isinstance(m, dict):
            continue
        fl = m.get("flow")
        if isinstance(fl, dict):
            flows.append((nk, fl))
    if not flows:
        return ("legacy_unextracted", False, None, "")

    obs_set = {str(fl.get("observability") or "full") for _, fl in flows}
    code_editors = [(nk, fl) for nk, fl in flows if safe_int(fl.get("code_edits_confirmed"), 0) > 0]
    if not code_editors:
        if "unobservable_results" in obs_set and "full" not in obs_set:
            return ("unobservable_results", False, None, "")
        return ("full", False, None, "")

    if all(str(fl.get("observability") or "") != "full" for _, fl in code_editors):
        return ("unobservable_results", True, None, "")

    # Single editing node in a single-node tree: exact intra-session seq comparison
    if len(flows) == 1:
        fl = code_editors[0][1]
        v = fl.get("verified_after_last_edit")
        if v is True:
            return ("full", True, True, "")
        if safe_int(fl.get("passing_checks"), 0) == 0 and safe_int(fl.get("failing_checks"), 0) == 0:
            return ("full", True, False, "no_checks_run")
        if safe_int(fl.get("failing_checks"), 0) > 0 and safe_int(fl.get("passing_checks"), 0) == 0:
            return ("full", True, False, "ended_on_check_failure")
        return ("full", True, False, "edited_after_last_pass")

    # Multi-node tree: verified if the last-editing node itself verified OR any node passed a check at/after max edit epoch
    edit_epochs = [safe_float(fl.get("last_edit_epoch"), 0.0) for _, fl in code_editors if fl.get("last_edit_epoch")]
    check_epochs = [
        safe_float(fl.get("last_passing_check_epoch"), 0.0)
        for _, fl in flows
        if fl.get("last_passing_check_epoch") and safe_int(fl.get("passing_checks"), 0) > 0
    ]
    if edit_epochs and check_epochs and max(check_epochs) >= max(edit_epochs):
        return ("full", True, True, "")
    # Fallback when epochs are missing: check if latest editor self-verified or all editors self-verified
    if not edit_epochs and all(fl.get("verified_after_last_edit") is True for _, fl in code_editors):
        return ("full", True, True, "")
    if len(code_editors) == 1 and code_editors[0][1].get("verified_after_last_edit") is True:
        return ("full", True, True, "")

    tot_pass = sum(safe_int(fl.get("passing_checks"), 0) for _, fl in flows)
    tot_fail = sum(safe_int(fl.get("failing_checks"), 0) for _, fl in flows)
    if tot_pass == 0 and tot_fail == 0:
        reason = "no_checks_run"
    elif tot_pass == 0 and tot_fail > 0:
        reason = "ended_on_check_failure"
    else:
        reason = "edited_after_last_pass"
    return ("full", True, False, reason)


def _rollup_tree_pr_escapes(root_key, metas_dict, review_escapes, tree):
    """Collect deduplicated blamed PR escape facts across a root session tree (non-timing-noise P0/P1)."""
    if not isinstance(review_escapes, dict):
        return {"joined_prs": set(), "escaped_prs": set(), "real_p0": 0, "real_p1": 0, "categories": Counter()}
    per_sess = review_escapes.get("per_session")
    if not isinstance(per_sess, dict):
        return {"joined_prs": set(), "escaped_prs": set(), "real_p0": 0, "real_p1": 0, "categories": Counter()}

    nodes = [root_key] + list(tree["descendants_of"].get(root_key) or [])
    pr_map = {}
    fallback_p0 = fallback_p1 = fallback_prs = 0
    fallback_cats = Counter()
    for nk in nodes:
        m = metas_dict.get(nk) or {}
        sid = str(m.get("id") or "")
        entry = per_sess.get(nk) or (per_sess.get(sid) if sid else None)
        if not isinstance(entry, dict):
            continue
        pr_list = entry.get("pr_escapes") if isinstance(entry.get("pr_escapes"), list) else None
        if pr_list is None and isinstance(entry.get("prs"), list):
            pr_list = entry.get("prs")
        if isinstance(pr_list, list) and pr_list:
            for item in pr_list:
                if not isinstance(item, dict):
                    continue
                pk = str(item.get("pr_key") or item.get("pr") or f"{item.get('repo', '')}#{item.get('number', '')}").strip()
                if not pk or pk == "#":
                    continue
                p0 = max(0, safe_int(item.get("real_p0"), safe_int(item.get("p0"), 0)))
                p1 = max(0, safe_int(item.get("real_p1"), safe_int(item.get("p1"), 0)))
                cur = pr_map.get(pk)
                if cur is None:
                    cur = {"p0": p0, "p1": p1, "cats": Counter()}
                    pr_map[pk] = cur
                else:
                    cur["p0"] = max(cur["p0"], p0)
                    cur["p1"] = max(cur["p1"], p1)
                for ck, cv in (item.get("categories") or item.get("cats") or {}).items():
                    if ck and ck != "general" and safe_int(cv, 0) > 0:
                        cur["cats"][ck] = max(cur["cats"][ck], safe_int(cv, 0))
        else:
            p0 = max(0, safe_int(entry.get("real_p0"), safe_int(entry.get("escaped_p0"), 0)))
            p1 = max(0, safe_int(entry.get("real_p1"), safe_int(entry.get("escaped_p1"), 0)))
            joined_n = max(safe_int(entry.get("prs_joined"), 0), safe_int(entry.get("blamed_prs"), 0), 1 if (p0 or p1) else 0)
            fallback_p0 += p0
            fallback_p1 += p1
            fallback_prs += joined_n
            for ck, cv in (entry.get("categories") or {}).items():
                if ck and ck != "general" and safe_int(cv, 0) > 0:
                    fallback_cats[ck] += safe_int(cv, 0)

    joined_prs = set(pr_map.keys())
    escaped_prs = {pk for pk, v in pr_map.items() if (v["p0"] + v["p1"]) > 0}
    real_p0 = sum(v["p0"] for v in pr_map.values()) + fallback_p0
    real_p1 = sum(v["p1"] for v in pr_map.values()) + fallback_p1
    cats = Counter(fallback_cats)
    for v in pr_map.values():
        cats.update(v["cats"])
    if not joined_prs and fallback_prs > 0:
        for i in range(fallback_prs):
            joined_prs.add(f"{root_key}#pr{i + 1}")
        if (fallback_p0 + fallback_p1) > 0:
            escaped_prs.add(f"{root_key}#pr1")
    return {
        "joined_prs": joined_prs,
        "escaped_prs": escaped_prs,
        "real_p0": real_p0,
        "real_p1": real_p1,
        "categories": cats,
    }


def _infer_wrapper_suggestion(chain, langs):
    lset = {str(x).lower() for x in (langs or ())}
    slug = re.sub(r"[^a-z0-9]+", "-", chain.split(" -> ")[0].lower()).strip("-") or "flow"
    if "go" in lset or "c" in lset or "c++" in lset or "rust" in lset:
        return f"Makefile target (e.g. `make verify-{slug}`)"
    if "typescript" in lset or "javascript" in lset:
        return f"package.json script (e.g. `npm run check:{slug}`)"
    return f"scripts/verify-{slug}.sh (or Makefile target)"


def _absorb_subchains(repo_chains):
    """Suppress sub-chain A -> B when maximal super-chain A -> B -> C covers >=85% of its trees."""
    kept = []
    ordered = sorted(repo_chains, key=lambda r: (-r["steps"], -r["sessions"], -r["occurrences"], r["chain"]))
    for cand in ordered:
        c_str = cand["chain"]
        subsumed = False
        for sup in kept:
            if sup["steps"] > cand["steps"] and c_str in sup["chain"]:
                if sup["sessions"] >= cand["sessions"] * 0.85:
                    subsumed = True
                    break
        if not subsumed:
            kept.append(cand)
    kept.sort(key=lambda r: (-r["sessions"], -r["occurrences"], -r["steps"], r["chain"]))
    return kept


def compute_flow_determinism(
    metas,
    facets=None,
    review_escapes=None,
    hook_health=None,
    failure_evidence=None,
    skill_table=None,
    skill_inventory=None,
    skill_sizes=None,
    skill_locations=None,
    changepoints=None,
    children=None,
):
    """Compute Stage-3 Flow Determinism metrics and prioritized deterministic recommendations."""
    from debrief_insights import _REVIEW_DIAGNOSTIC_SKILLS, _SYNTHETIC_REPOS, normalize_repo_name

    if isinstance(metas, dict):
        metas_dict = {k: m for k, m in metas.items() if isinstance(m, dict)}
    elif isinstance(metas, list):
        metas_dict = {safe_key(m.get("harness"), m.get("id")): m for m in metas if isinstance(m, dict)}
    else:
        metas_dict = {}

    facets = facets if isinstance(facets, dict) else {}
    tree = build_session_tree(metas_dict)
    parent_of = tree["parent_of"]
    child_keys = set(children or ()) | set(tree["children"])
    root_keys = sorted(k for k in metas_dict if k not in child_keys)

    # 1. Post-edit verification & PR escape correlation + 4. False-green calibration
    observable_trees = 0
    verified_trees = 0
    unverified_trees = 0
    unobservable_trees = 0
    legacy_trees = 0
    unverified_reasons = Counter()
    by_harness = defaultdict(lambda: {"observable": 0, "verified": 0, "unverified": 0, "unobservable": 0})
    by_repo = defaultdict(lambda: {
        "observable": 0, "verified": 0, "unverified": 0, "sample_sessions": [],
        "verified_joined": 0, "verified_escaped": 0, "unverified_joined": 0, "unverified_escaped": 0,
        "unverified_p0": 0, "unverified_p1": 0, "langs": Counter(),
    })

    ver_joined = ver_escaped = unver_joined = unver_escaped = 0
    unver_p0 = unver_p1 = 0

    has_reviews = isinstance(review_escapes, dict) and bool(review_escapes) and safe_int(review_escapes.get("prs_reviewed"), 0) > 0
    joined_green_sessions = 0
    false_green_sessions = 0
    false_green_p0 = 0
    false_green_p1 = 0
    unverified_false_greens = 0
    weak_check_false_greens = 0
    false_green_cats = Counter()
    false_green_examples = []

    # 2. Command-chain accumulation per repo across distinct root trees
    chain_acc = defaultdict(lambda: {"trees": set(), "occurrences": 0, "steps": 0, "modes": Counter(), "samples": []})

    for rk in root_keys:
        m = metas_dict[rk]
        harness = str(m.get("harness") or "unknown")
        sid = str(m.get("id") or rk)
        repo = _meta_repo_label(m, rk, parent_of, metas_dict, normalize_repo_name, _SYNTHETIC_REPOS)
        if repo:
            for lg, lcnt in (m.get("languages") or {}).items():
                by_repo[repo]["langs"][lg] += safe_int(lcnt, 1)

        obs, has_code_edit, is_verified, unv_reason = _rollup_tree_verification(rk, metas_dict, tree)
        pr_info = _rollup_tree_pr_escapes(rk, metas_dict, review_escapes, tree) if has_reviews else {
            "joined_prs": set(), "escaped_prs": set(), "real_p0": 0, "real_p1": 0, "categories": Counter()
        }
        has_pr_join = bool(pr_info["joined_prs"])
        has_real_escape = (pr_info["real_p0"] + pr_info["real_p1"]) > 0

        if obs == "legacy_unextracted":
            legacy_trees += 1
        elif obs == "unobservable_results":
            if has_code_edit:
                unobservable_trees += 1
                by_harness[harness]["unobservable"] += 1
        elif has_code_edit:
            observable_trees += 1
            by_harness[harness]["observable"] += 1
            if repo:
                by_repo[repo]["observable"] += 1
            if is_verified:
                verified_trees += 1
                by_harness[harness]["verified"] += 1
                if repo:
                    by_repo[repo]["verified"] += 1
                if has_pr_join:
                    ver_joined += 1
                    if repo:
                        by_repo[repo]["verified_joined"] += 1
                    if has_real_escape:
                        ver_escaped += 1
                        if repo:
                            by_repo[repo]["verified_escaped"] += 1
            else:
                unverified_trees += 1
                by_harness[harness]["unverified"] += 1
                if unv_reason:
                    unverified_reasons[unv_reason] += 1
                if repo:
                    by_repo[repo]["unverified"] += 1
                    if len(by_repo[repo]["sample_sessions"]) < 3 and sid[:12] not in by_repo[repo]["sample_sessions"]:
                        by_repo[repo]["sample_sessions"].append(sid[:12])
                if has_pr_join:
                    unver_joined += 1
                    if repo:
                        by_repo[repo]["unverified_joined"] += 1
                    if has_real_escape:
                        unver_escaped += 1
                        unver_p0 += pr_info["real_p0"]
                        unver_p1 += pr_info["real_p1"]
                        if repo:
                            by_repo[repo]["unverified_escaped"] += 1
                            by_repo[repo]["unverified_p0"] += pr_info["real_p0"]
                            by_repo[repo]["unverified_p1"] += pr_info["real_p1"]

        # False-green calibration (Stage-2 positive facet vs real non-timing-noise PR P0/P1 escape)
        facet = facets.get(rk) if isinstance(facets.get(rk), dict) else None
        outcome = str(facet.get("outcome") or "") if facet else ""
        if has_reviews and has_pr_join and outcome in ("fully_achieved", "mostly_achieved"):
            joined_green_sessions += 1
            if has_real_escape:
                false_green_sessions += 1
                false_green_p0 += pr_info["real_p0"]
                false_green_p1 += pr_info["real_p1"]
                false_green_cats.update(pr_info["categories"])
                ended_unv = bool(obs == "full" and has_code_edit and is_verified is False)
                if ended_unv:
                    unverified_false_greens += 1
                elif obs == "full" and has_code_edit and is_verified is True:
                    weak_check_false_greens += 1
                if len(false_green_examples) < 5:
                    false_green_examples.append({
                        "session_id": sid[:12],
                        "harness": harness,
                        "repo": repo,
                        "outcome": outcome,
                        "prs": sorted(pr_info["escaped_prs"])[:3],
                        "real_p0": pr_info["real_p0"],
                        "real_p1": pr_info["real_p1"],
                        "categories": [c for c, _ in pr_info["categories"].most_common(3)],
                        "ended_unverified": ended_unv,
                    })

        # Command chains across root + descendants (credited once per root tree)
        if repo:
            nodes = [rk] + list(tree["descendants_of"].get(rk) or [])
            tree_chains = Counter()
            tree_meta = {}
            for nk in nodes:
                fl = (metas_dict.get(nk) or {}).get("flow")
                if not isinstance(fl, dict):
                    continue
                for ch in (fl.get("command_chains") or []):
                    if not isinstance(ch, dict):
                        continue
                    cstr = str(ch.get("chain") or "").strip()
                    cnt = max(1, safe_int(ch.get("count"), 1))
                    parts = [p.strip() for p in cstr.split(" -> ") if p.strip()] if cstr else []
                    steps_n = safe_int(ch.get("steps"), len(parts))
                    if cstr and steps_n >= 2 and not _is_trivial_or_routine_chain(parts):
                        tree_chains[cstr] += cnt
                        tree_meta[cstr] = (steps_n, str(ch.get("mode") or "compound"))
            for cstr, cnt in tree_chains.items():
                slot = chain_acc[(repo, cstr)]
                slot["trees"].add(rk)
                slot["occurrences"] += cnt
                slot["steps"] = tree_meta[cstr][0]
                slot["modes"][tree_meta[cstr][1]] += 1
                if len(slot["samples"]) < 3 and sid[:12] not in slot["samples"]:
                    slot["samples"].append(sid[:12])

    ver_rate = round(100.0 * verified_trees / float(observable_trees), 1) if observable_trees > 0 else None

    by_harness_out = {}
    for h, hb in sorted(by_harness.items()):
        obs_h = hb["observable"]
        by_harness_out[h] = {
            "observable": obs_h,
            "verified": hb["verified"],
            "unverified": hb["unverified"],
            "unobservable": hb["unobservable"],
            "verified_rate_pct": round(100.0 * hb["verified"] / float(obs_h), 1) if obs_h > 0 else None,
        }

    by_repo_out = []
    for rp, rb in sorted(by_repo.items(), key=lambda kv: (-kv[1]["unverified"], -kv[1]["observable"], kv[0])):
        if rb["observable"] <= 0:
            continue
        by_repo_out.append({
            "repo": rp,
            "observable": rb["observable"],
            "verified": rb["verified"],
            "unverified": rb["unverified"],
            "verified_rate_pct": round(100.0 * rb["verified"] / float(rb["observable"]), 1),
            "verified_joined": rb["verified_joined"],
            "verified_escaped": rb["verified_escaped"],
            "unverified_joined": rb["unverified_joined"],
            "unverified_escaped": rb["unverified_escaped"],
            "unverified_p0": rb["unverified_p0"],
            "unverified_p1": rb["unverified_p1"],
            "sample_sessions": rb["sample_sessions"],
        })

    esc_corr_avail = has_reviews and (ver_joined + unver_joined) > 0
    escape_correlation = {
        "status": "available" if esc_corr_avail else ("unavailable" if has_reviews else "not_loaded"),
        "verified_joined_sessions": ver_joined,
        "verified_escaped_sessions": ver_escaped,
        "verified_escape_rate_pct": round(100.0 * ver_escaped / float(ver_joined), 1) if ver_joined > 0 else None,
        "unverified_joined_sessions": unver_joined,
        "unverified_escaped_sessions": unver_escaped,
        "unverified_escape_rate_pct": round(100.0 * unver_escaped / float(unver_joined), 1) if unver_joined > 0 else None,
        "unverified_p0": unver_p0,
        "unverified_p1": unver_p1,
    }

    # Finalize repeated chains with maximal-chain absorption
    chains_by_repo = defaultdict(list)
    for (rp, cstr), slot in chain_acc.items():
        n_trees = len(slot["trees"])
        if n_trees >= 3 and slot["occurrences"] >= 4:
            mode = "compound" if slot["modes"].get("compound", 0) >= slot["modes"].get("sequence", 0) else "sequence"
            chains_by_repo[rp].append({
                "repo": rp,
                "chain": cstr,
                "steps": slot["steps"],
                "sessions": n_trees,
                "occurrences": slot["occurrences"],
                "mode": mode,
                "sample_sessions": slot["samples"],
                "suggested_wrapper": _infer_wrapper_suggestion(cstr, by_repo[rp]["langs"]),
            })
    repeated_chains = []
    for rp, items in sorted(chains_by_repo.items()):
        repeated_chains.extend(_absorb_subchains(items)[:3])
    repeated_chains.sort(key=lambda r: (-r["sessions"], -r["occurrences"], r["repo"], r["chain"]))
    repeated_chains = repeated_chains[:8]

    # False-green calibration block
    fg_status = "available" if (has_reviews and joined_green_sessions > 0) else ("unavailable" if has_reviews else "not_loaded")
    fg_rate = round(100.0 * false_green_sessions / float(joined_green_sessions), 1) if joined_green_sessions > 0 else None
    false_green = {
        "status": fg_status,
        "joined_green_sessions": joined_green_sessions,
        "false_green_sessions": false_green_sessions,
        "false_green_rate_pct": fg_rate,
        "false_green_p0": false_green_p0,
        "false_green_p1": false_green_p1,
        "unverified_false_greens": unverified_false_greens,
        "weak_check_false_greens": weak_check_false_greens,
        "top_categories": dict(false_green_cats.most_common(5)),
        "examples": false_green_examples,
    }

    # 3. Oversized / loaded-but-violated skills (SHRINK_TO_CODE)
    sk_sizes = skill_sizes if isinstance(skill_sizes, dict) else {}
    sk_locs = skill_locations if isinstance(skill_locations, dict) else {}
    sk_inv = skill_inventory if isinstance(skill_inventory, dict) else {}
    cp_skills = (changepoints or {}).get("skills") or {} if isinstance(changepoints, dict) else {}
    table_by_skill = {str(r.get("skill") or ""): r for r in (skill_table or []) if isinstance(r, dict) and r.get("skill")}

    # Count zero-compaction re_demanded + context_lost per demanded skill from hook_health.hooks
    re_demand_by_skill = Counter()
    ctx_lost_by_skill = Counter()
    hh_hooks = (hook_health or {}).get("hooks") if isinstance(hook_health, dict) else []
    for hk in (hh_hooks or []):
        if not isinstance(hk, dict) or hk.get("verdict") == "resolved_historical":
            continue
        why = hk.get("why") if isinstance(hk.get("why"), dict) else {}
        causes = why.get("causes") if isinstance(why.get("causes"), dict) else {}
        rd = safe_int(causes.get("re_demanded"), 0)
        cl = safe_int(causes.get("context_lost"), 0)
        for dsk in (why.get("demands") or ()):
            ck = canon_skill(dsk)
            if ck:
                re_demand_by_skill[ck] += rd
                ctx_lost_by_skill[ck] += cl

    rev_per_skill = (review_escapes or {}).get("per_skill") if isinstance(review_escapes, dict) else {}
    fe_by_skill = (failure_evidence or {}).get("by_skill") if isinstance(failure_evidence, dict) else {}

    all_skill_names = sorted(set(sk_sizes.keys()) | set(table_by_skill.keys()) | set(sk_inv.keys()))
    oversized_or_violated = []
    for sk in all_skill_names:
        if not sk or sk.startswith("."):
            continue
        loc = sk_locs.get(sk) if isinstance(sk_locs.get(sk), dict) else {}
        if loc.get("scope") == "system" or "/.system/" in str(loc.get("path") or ""):
            continue
        bsize = safe_int(sk_sizes.get(sk), 0)
        row = table_by_skill.get(sk) or {}
        mined = safe_int(row.get("mined_loads"), 0)
        cp_awaiting = (cp_skills.get(sk) or {}).get("verdict") == "awaiting_data"
        rs = rev_per_skill.get(sk) if isinstance(rev_per_skill, dict) else {}
        esc_p0 = safe_int((rs or {}).get("real_p0"), safe_int(row.get("escaped_p0"), 0))
        esc_p1 = safe_int((rs or {}).get("real_p1"), safe_int(row.get("escaped_p1"), 0))
        rd_cnt = re_demand_by_skill.get(sk, 0)
        cl_cnt = ctx_lost_by_skill.get(sk, 0)
        redir = safe_int(row.get("redirect_interjections"), 0)
        redir_rate = round(redir / float(mined), 2) if mined > 0 else 0.0
        unrec_sk = sum(
            max(0, safe_int(fe.get("count"), 0) - safe_int(fe.get("recovered"), 0))
            for fe in (fe_by_skill.get(sk) or [])
            if isinstance(fe, dict) and str(fe.get("category") or "") not in _IGNORED_FAILURE_CATS
        )

        triggers = []
        if bsize > SKILL_MAX_BYTES:
            triggers.append("oversized_gt_15kb")
        if not cp_awaiting and sk not in _REVIEW_DIAGNOSTIC_SKILLS and mined >= 5:
            if esc_p0 >= 1 or (esc_p0 + esc_p1) >= 2:
                triggers.append("loaded_with_pr_escapes")
            if (rd_cnt + cl_cnt) >= 3:
                triggers.append("re_demanded_or_compacted")
            if redir >= 3 and redir_rate >= 0.25 and unrec_sk >= 2:
                triggers.append("loaded_with_redirects_and_failures")
        if triggers:
            oversized_or_violated.append({
                "skill": sk,
                "bytes": bsize,
                "kb": round(bsize / 1024.0, 1) if bsize else 0.0,
                "mined_loads": mined,
                "escaped_p0": esc_p0,
                "escaped_p1": esc_p1,
                "re_demanded": rd_cnt,
                "context_lost": cl_cnt,
                "redirect_interjections": redir,
                "redirect_rate": redir_rate,
                "unrecovered_failures": unrec_sk,
                "triggers": triggers,
                "location": loc.get("label") or "",
                "location_path": loc.get("path") or "",
            })
    oversized_or_violated.sort(
        key=lambda r: (
            0 if ("oversized_gt_15kb" in r["triggers"] and len(r["triggers"]) > 1) else 1,
            -r["escaped_p0"], -r["escaped_p1"], -r["bytes"], -r["mined_loads"], r["skill"],
        )
    )

    # 5. Build unified Determinism-First recommendations
    recommendations = []
    seen_targets = set()

    def _add_rec(action, rung, priority, target, reason, suggestion, repo="", **extra):
        key = (action, target)
        if key in seen_targets:
            return
        seen_targets.add(key)
        item = {
            "action": action,
            "rung": rung,
            "rung_label": RUNG_LABELS.get(rung, ""),
            "priority": priority,
            "repo": repo,
            "target": target,
            "reason": reason,
            "suggestion": suggestion,
        }
        for ek, ev in extra.items():
            if ev is not None:
                item[ek] = ev
        recommendations.append(item)

    # 5a. ADD_VERIFICATION (per repo if repo breakdown available, else global)
    repo_ver_emitted = False
    for rb in by_repo_out:
        unv = rb["unverified"]
        vr = rb["verified_rate_pct"]
        has_unv_esc = rb["unverified_escaped"] >= 1
        if (unv >= 3 and vr < 75.0) or (unv >= 2 and has_unv_esc):
            repo_ver_emitted = True
            prio = "P0" if rb["unverified_p0"] >= 1 else ("P1" if (has_unv_esc or (unv >= 5 and vr < 50.0) or vr < 60.0) else "P2")
            esc_txt = (
                f"; {rb['unverified_escaped']}/{rb['unverified_joined']} joined unverified PR(s) had real P0/P1 escapes"
                if has_unv_esc else ""
            )
            _add_rec(
                "ADD_VERIFICATION", 1, prio,
                f"{rb['repo']} (post-edit verification)",
                f"{unv}/{rb['observable']} code-editing sessions ({round(100.0 - vr, 1)}%) in {rb['repo']} ended without a passing check after the last edit{esc_txt}.",
                f"Wire a single deterministic repo check command (e.g. `make verify` or `scripts/verify.sh`) and run it via pre-push hook or CI gate in {rb['repo']}.",
                repo=rb["repo"],
                metric_key="post_edit_verified_pct",
                metric_baseline=vr,
                metric_direction="max",
                sample_sessions=rb["sample_sessions"],
            )
    if not repo_ver_emitted and observable_trees >= 3 and ver_rate is not None and ((unverified_trees >= 3 and ver_rate < 75.0) or (unverified_trees >= 2 and unver_escaped >= 1)):
        prio = "P0" if unver_p0 >= 1 else ("P1" if (unver_escaped >= 1 or ver_rate < 60.0) else "P2")
        _add_rec(
            "ADD_VERIFICATION", 1, prio,
            "workspace (post-edit verification)",
            f"{unverified_trees}/{observable_trees} code-editing sessions ({round(100.0 - ver_rate, 1)}%) ended without a passing check after the last edit.",
            "Add a single deterministic repo verification command (`make verify` / pre-push hook / CI gate) so passing checks after edits are guaranteed by code.",
            metric_key="post_edit_verified_pct",
            metric_baseline=ver_rate,
            metric_direction="max",
        )

    # 5b. FALSE_GREEN calibration
    if fg_status == "available" and (false_green_p0 >= 1 or false_green_sessions >= 2):
        prio = "P0" if false_green_p0 >= 1 else "P1"
        cats_txt = ", ".join(f"{c} x{n}" for c, n in false_green_cats.most_common(3))
        cat_suffix = f" (top escaped classes: {cats_txt})" if cats_txt else ""
        if unverified_false_greens >= weak_check_false_greens and unverified_false_greens > 0:
            sug = "Require a passing build/test/lint check after the last edit before opening PRs — most false-green sessions skipped post-edit checks."
        else:
            sug = f"Tighten deterministic test assertions or linter rules for {cats_txt or 'the escaped defect classes'} — checks passed but still missed real P0/P1 bugs."
        _add_rec(
            "FALSE_GREEN", 1, prio,
            "false-green verification gap",
            f"{false_green_sessions}/{joined_green_sessions} reviewed 'achieved' sessions ({fg_rate}%) still shipped real P0/P1 PR escapes ({unverified_false_greens} unverified, {weak_check_false_greens} weak-check){cat_suffix}.",
            sug,
            metric_key="false_green_rate_pct",
            metric_baseline=fg_rate,
            metric_direction="min",
            sample_sessions=[ex["session_id"] for ex in false_green_examples[:3]],
        )

    # 5c. PROMOTE_TO_CHECK (mechanical PR escapes, looping/re-demanded hooks, zero-skill recurring mechanical failures)
    if has_reviews:
        raw_by_cat = review_escapes.get("by_category")
        if isinstance(raw_by_cat, list):
            cat_rows = [
                (str(c.get("category") or "").strip(), c)
                for c in raw_by_cat
                if isinstance(c, dict) and str(c.get("category") or "").strip()
            ]
        elif isinstance(raw_by_cat, dict):
            cat_rows = [(str(k).strip(), v) for k, v in raw_by_cat.items() if isinstance(v, dict)]
        else:
            cat_rows = []
        for cat, stats in sorted(
            cat_rows,
            key=lambda kv: (-safe_int((kv[1] or {}).get("p0"), 0), -safe_int((kv[1] or {}).get("p1"), 0), -safe_int((kv[1] or {}).get("total"), 0), kv[0]),
        ):
            if cat not in _MECHANICAL_PR_CATEGORIES or not isinstance(stats, dict):
                continue
            p0 = safe_int(stats.get("p0"), 0)
            p1 = safe_int(stats.get("p1"), 0)
            tot = safe_int(stats.get("total"), p0 + p1 + safe_int(stats.get("p2"), 0))
            if p0 >= 1 or p1 >= 2 or tot >= 3:
                prio = "P0" if p0 >= 1 else ("P1" if p1 >= 1 else "P2")
                prs_reviewed = max(1, safe_int(review_escapes.get("prs_reviewed"), 0))
                cat_repos = [str(r).strip() for r in (stats.get("repos") or []) if str(r).strip()]
                cat_repo_s = ", ".join(cat_repos[:2]) if len(cat_repos) <= 2 else f"{cat_repos[0]} (+{len(cat_repos) - 1} more)"
                _add_rec(
                    "PROMOTE_TO_CHECK", 1, prio,
                    f"deterministic check ({cat})",
                    f"{tot} real PR review escape(s) in mechanical class `{cat}` ({p0} P0, {p1} P1) — prose instructions are not preventing it.",
                    f"Promote `{cat}` into a deterministic pre-push check, linter rule, or unit/schema test and delete redundant prose reminders.",
                    repo=cat_repo_s,
                    review_category=cat,
                    metric_key=f"review_cat_rate:{cat}",
                    metric_baseline=round(float(tot) / float(prs_reviewed), 4),
                    metric_direction="min",
                )

    for hk in (hh_hooks or []):
        if not isinstance(hk, dict) or hk.get("verdict") == "resolved_historical":
            continue
        hname = str(hk.get("name") or hk.get("hook") or "").strip()
        if not hname:
            continue
        rloops = safe_int(hk.get("retry_loops"), 0)
        why = hk.get("why") if isinstance(hk.get("why"), dict) else {}
        causes = why.get("causes") if isinstance(why.get("causes"), dict) else {}
        rd = safe_int(causes.get("re_demanded"), 0)
        if rloops >= 2 or rd >= 3:
            prio = "P1" if rloops >= 3 or rd >= 5 else "P2"
            _add_rec(
                "PROMOTE_TO_CHECK", 1, prio,
                hname,
                f"Hook `{hname}` had {rloops} retry loop(s) and {rd} zero-compaction re-demand(s) — propping up a probabilistic workflow with reactive hook blocks.",
                f"Move the invariant enforced by `{hname}` into a deterministic repo script, linter, or pre-push verification command so agents do not keep tripping the guard.",
                hook_name=hname,
                metric_key=f"hook_retry_loops:{hname}",
                metric_baseline=rloops,
                metric_direction="min",
            )

    for fe in ((failure_evidence or {}).get("top") or []):
        if not isinstance(fe, dict):
            continue
        cat = str(fe.get("category") or "")
        if cat in _IGNORED_FAILURE_CATS:
            continue
        cnt = safe_int(fe.get("count"), 0)
        rec = safe_int(fe.get("recovered"), 0)
        sess = safe_int(fe.get("sessions"), 0)
        unrec = max(0, cnt - rec)
        cmd = str(fe.get("command") or fe.get("tool") or "").strip()
        if cmd and sess >= 3 and cnt >= 4 and unrec >= 2:
            _add_rec(
                "PROMOTE_TO_CHECK", 2, "P2",
                cmd,
                f"Recurring unrecovered `{cat}` failure on `{cmd}` ({cnt}x across {sess} sessions, {unrec} unrecovered).",
                f"Add a deterministic pre-flight check or wrapper script for `{cmd}` so environment/flag failures fail fast with one clear fix.",
                sample_sessions=list(fe.get("sample_sessions") or [])[:3],
            )
            if sum(1 for r in recommendations if r["action"] == "PROMOTE_TO_CHECK" and r["rung"] == 2) >= 2:
                break

    # 5d. SCRIPT_IT (repeated multi-step chains)
    for item in repeated_chains[:3]:
        prio = "P1" if item["sessions"] >= 5 else "P2"
        _add_rec(
            "SCRIPT_IT", 2, prio,
            f"{item['repo']}: {item['chain']}",
            f"Agents improvised `{item['chain']}` {item['occurrences']} times across {item['sessions']} sessions in {item['repo']}.",
            f"Wrap this {item['steps']}-step sequence into one deterministic {item['suggested_wrapper']}.",
            repo=item["repo"],
            chain=item["chain"],
            metric_key=f"chain_sessions:{item['repo']}|{item['chain']}",
            metric_baseline=item["sessions"],
            metric_direction="min",
            sample_sessions=item["sample_sessions"],
        )

    # 5e. SHRINK_TO_CODE (oversized >15 KB or loaded-but-violated skills)
    for sk_item in oversized_or_violated[:5]:
        sk = sk_item["skill"]
        is_over = "oversized_gt_15kb" in sk_item["triggers"]
        has_viol = len([t for t in sk_item["triggers"] if t != "oversized_gt_15kb"]) > 0
        prio = "P1" if ((is_over and (has_viol or sk_item["bytes"] > 20_000)) or sk_item["escaped_p0"] >= 1) else "P2"
        parts = []
        if is_over:
            parts.append(f"{sk_item['kb']} KB on disk (over 15 KB compaction-safe cap)")
        if sk_item["escaped_p0"] + sk_item["escaped_p1"] > 0:
            parts.append(f"{sk_item['escaped_p0']} P0 / {sk_item['escaped_p1']} P1 PR escapes even after loading")
        if sk_item["re_demanded"] + sk_item["context_lost"] >= 3:
            parts.append(f"{sk_item['re_demanded']} re-demands / {sk_item['context_lost']} post-compaction blocks")
        if sk_item["redirect_interjections"] >= 3 and sk_item["redirect_rate"] >= 0.25:
            parts.append(f"{sk_item['redirect_interjections']} user redirects ({int(round(sk_item['redirect_rate'] * 100))}%/load)")
        _add_rec(
            "SHRINK_TO_CODE", 2, prio,
            sk,
            f"Skill `{sk}` is {'; '.join(parts)} — large prose skills degrade after compaction and fail probabilistically even when loaded.",
            f"Move mechanical steps/checks out of `{sk}` into runnable scripts/tests, move reference tables to `references/`, and shrink `SKILL.md` under 15 KB.",
            skill=sk,
            location=sk_item["location"],
            location_path=sk_item["location_path"],
            metric_key="skill_on_disk_bytes" if is_over else "redirect_rate_per_session",
            metric_baseline=sk_item["bytes"] if is_over else sk_item["redirect_rate"],
            metric_direction="min",
            threshold_bytes=SKILL_MAX_BYTES if is_over else None,
        )

    prio_rank = {"P0": 0, "P1": 1, "P2": 2}
    recommendations.sort(key=lambda r: (prio_rank.get(r["priority"], 9), r["rung"], r["action"], r["target"]))

    return {
        "determinism_hierarchy": list(DETERMINISM_HIERARCHY),
        "skill_size_limit_bytes": SKILL_MAX_BYTES,
        "summary_kpis": {
            "verification_rate_pct": ver_rate,
            "code_editing_sessions": observable_trees,
            "verified_after_last_edit": verified_trees,
            "unverified_finishes": unverified_trees,
            "unobservable_sessions": unobservable_trees,
            "legacy_unextracted_sessions": legacy_trees,
            "repeated_chains_count": len(repeated_chains),
            "oversized_skills_count": sum(1 for x in oversized_or_violated if "oversized_gt_15kb" in x["triggers"]),
            "oversized_or_violated_skills_count": len(oversized_or_violated),
            "false_green_sessions": false_green_sessions,
            "false_green_rate_pct": fg_rate,
            "unverified_false_greens": unverified_false_greens,
            "weak_check_false_greens": weak_check_false_greens,
        },
        "verification": {
            "code_editing_sessions": observable_trees,
            "verified_sessions": verified_trees,
            "unverified_sessions": unverified_trees,
            "unobservable_sessions": unobservable_trees,
            "legacy_unextracted_sessions": legacy_trees,
            "verified_rate_pct": ver_rate,
            "unverified_breakdown": dict(unverified_reasons),
            "by_harness": by_harness_out,
            "by_repo": by_repo_out,
            "escape_correlation": escape_correlation,
        },
        "repeated_chains": repeated_chains,
        "false_green": false_green,
        "oversized_or_violated_skills": oversized_or_violated,
        "recommendations": recommendations,
    }
