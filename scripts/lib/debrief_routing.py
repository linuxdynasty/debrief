#!/usr/bin/env python3
"""Model routing scorecard (task_shape x model) for /debrief.

Owns per-model token/turn/transition tracking, deterministic Stage 1 task-shape
classification, irreversible side-effect detection, and within-harness routing
aggregation & recommendations.
"""
import fnmatch
import json
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from debrief_common import safe_int  # noqa: E402

VALID_TIERS = ("fast", "standard", "frontier", "unknown")
_TIER_RANK = {"unknown": 0, "fast": 1, "standard": 2, "frontier": 3}

VALID_TASK_SHAPES = (
    "irreversible_side_effect",
    "debugging",
    "multi_file_impl",
    "small_edit_or_format",
    "planning_or_review",
    "lookup_read_only",
    "conversation_only",
)
_SIMPLE_SHAPES = frozenset({"lookup_read_only", "small_edit_or_format", "conversation_only"})

_FAST_TIER_RE = re.compile(
    r"(?:^|[^a-z0-9])(haiku|flash|mini|nano|lite|tiny|micro|small|instant|spark|fast|gpt-3\.5|[1-9]b|1[0-4]b)(?:$|[^a-z0-9])",
    re.IGNORECASE,
)
_FRONTIER_TIER_RE = re.compile(
    r"(?:^|[^a-z0-9])(opus|pro|ultra|frontier|gpt-5|o1|o3|o4|r1|codex-max)(?:$|[^a-z0-9])",
    re.IGNORECASE,
)
_STANDARD_TIER_RE = re.compile(
    r"(?:^|[^a-z0-9])(sonnet|gpt-4|gpt-4o|codex|gemini|deepseek|qwen|llama|mistral|mixtral|grok|nova|claude|standard|medium|balanced)(?:$|[^a-z0-9])",
    re.IGNORECASE,
)

_TIER_OVERRIDE_CACHE = {"key": None, "data": {}}

_LEAD_WRAPPER_RE = re.compile(
    r"^(?:(?:[A-Za-z_][A-Za-z0-9_]*=\S*\s+)|(?:(?:env|command|sudo|nohup|time|npx|uvx)\s+))*"
)
_DRY_RUN_RE = re.compile(r"(?:^|\s)--dry-run(?:=\S+)?(?:\s|$)")
_GIT_PUSH_N_RE = re.compile(r"(?:^|\s)-n(?:\s|$)")
_HEREDOC_START_RE = re.compile(r"<<-?\s*['\"]?([A-Za-z_][A-Za-z0-9_-]*)['\"]?")
_DB_CLIENT_RE = re.compile(r"\b(?:psql|sqlite3|mysql|mariadb|clickhouse-client|duckdb)\b")

_GIT_PUSH_RE = re.compile(
    r"^git(?:\s+-[Cc]\s+\S+|\s+--git-dir(?:=|\s+)\S+|\s+--work-tree(?:=|\s+)\S+)*\s+push(?:\s|$)"
)
_GH_PR_MERGE_RE = re.compile(r"^gh\s+pr\s+merge(?:\s|$)")
_GH_RELEASE_RE = re.compile(r"^gh\s+release\s+(create|delete|edit|upload)(?:\s|$)")
_PUBLISH_RE = re.compile(
    r"^(npm|pnpm|yarn|cargo)\s+publish(?:\s|$)|^(twine)\s+upload(?:\s|$)|^(gem|helm|docker)\s+push(?:\s|$)"
)
_TERRAFORM_RE = re.compile(r"^(terraform|tofu|terragrunt)(?:\s+-chdir=\S+)*\s+(apply|destroy)(?:\s|$)")
_KUBECTL_RE = re.compile(r"^kubectl(?:\s+(?:-[a-z]|--[a-z-]+)(?:=|\s+)\S+)*\s+(apply|delete|patch|replace)(?:\s|$)")
_HELM_RE = re.compile(r"^helm(?:\s+(?:-[a-z]|--[a-z-]+)(?:=|\s+)\S+)*\s+(install|upgrade|uninstall|delete)(?:\s|$)")
_RM_CMD_RE = re.compile(r"^rm\s+(.+)$")
_DDL_SQL_RE = re.compile(r"\b(DROP\s+TABLE|DROP\s+DATABASE|ALTER\s+TABLE|TRUNCATE\s+TABLE)\b", re.IGNORECASE)
_DDL_CLI_RE = re.compile(
    r"\b(migrate\s+up|prisma\s+migrate\s+deploy|alembic\s+upgrade|flyway\s+migrate|liquibase\s+update)\b",
    re.IGNORECASE,
)
_INSPECT_LEAD_RE = re.compile(
    r"^(?:grep|egrep|fgrep|rg|ag|echo|printf|git\s+(?:diff|log|show|commit|tag)|gh\s+(?:pr|issue)\s+(?:create|comment|edit|view|list))\b"
)
_SIDE_EFFECT_TOOLS = {
    "git_push": ("git_push", "git push"),
    "merge_pull_request": ("gh_pr_merge", "gh pr merge"),
    "gh_pr_merge": ("gh_pr_merge", "gh pr merge"),
    "create_release": ("gh_release", "gh release create"),
    "delete_release": ("gh_release", "gh release delete"),
    "publish_package": ("publish", "package publish"),
    "terraform_apply": ("infra_apply", "terraform apply"),
    "kubectl_apply": ("k8s_mutate", "kubectl apply"),
    "run_migration": ("ddl_migration", "ddl migration"),
}

_WRITE_TOOLS = frozenset({
    "edit", "edit_file", "write", "write_file", "multiedit", "multi_edit",
    "notebookedit", "apply_patch", "patch", "str_replace", "str_replace_editor",
    "replace_file_content", "multi_replace_file_content", "write_to_file",
    "create_file", "delete_file", "file_edit", "file_write",
})
_PLAN_TOOLS = frozenset({
    "enterplanmode", "exitplanmode", "todowrite", "todoread", "plan",
    "task", "agent", "subagent", "spawn_agent", "invoke_subagent",
})
_SHELL_TOOLS = frozenset({
    "bash", "run_command", "shell", "shell_command", "exec",
    "exec_command", "container.exec", "terminal",
})
_DEBUG_CMD_RE = re.compile(
    r"\b(pytest|go\s+test|npm\s+test|pnpm\s+test|yarn\s+test|cargo\s+test|jest|vitest|rspec|unittest|make\s+test|gdb|lldb|dlv|pdb|strace|kubectl\s+logs|docker\s+logs|git\s+bisect)\b",
    re.IGNORECASE,
)
_FORMAT_WRITE_CMD_RE = re.compile(
    r"(?:^|\s)(gofmt|prettier|black|ruff\s+format|eslint\s+--fix|shfmt|rustfmt|git\s+commit|sed\s+-[a-zA-Z]*i)\b",
    re.IGNORECASE,
)
_REVIEW_CMD_RE = re.compile(r"\bgh\s+pr\s+(?:diff|review|view)\b", re.IGNORECASE)
_DEBUG_PROMPT_RE = re.compile(
    r"\b(debug\w*|bug|broken|failing|failure|error|crash|exception|traceback|stack\s*trace|panic|flaky|regression|root\s*cause|diagnos\w*)\b",
    re.IGNORECASE,
)
_PLAN_PROMPT_RE = re.compile(
    r"\b(plan|architect\w*|design|spec|rfc|proposal|roadmap|review|audit|critique|evaluat\w*|compar\w*|trade-?offs?|strategy)\b",
    re.IGNORECASE,
)


def load_model_tier_overrides(path=None):
    """Load optional JSON model-tier override map from DEBRIEF_MODEL_TIERS_FILE."""
    target = (path if path is not None else os.environ.get("DEBRIEF_MODEL_TIERS_FILE") or "").strip()
    if not target:
        return {}
    try:
        st = os.stat(target)
        cache_key = (target, st.st_mtime_ns, st.st_size)
    except OSError:
        return {}
    if _TIER_OVERRIDE_CACHE["key"] == cache_key:
        return _TIER_OVERRIDE_CACHE["data"]
    try:
        with open(target, encoding="utf-8") as fh:
            raw = json.load(fh)
    except (OSError, ValueError):
        return {}
    if not isinstance(raw, dict):
        return {}
    clean = {}
    for k, v in raw.items():
        ks = str(k or "").strip().lower()
        vs = str(v or "").strip().lower()
        if ks and vs in _TIER_RANK:
            clean[ks] = vs
    _TIER_OVERRIDE_CACHE["key"] = cache_key
    _TIER_OVERRIDE_CACHE["data"] = clean
    return clean


def classify_model_tier(model, overrides=None):
    """Classify a model name into 'fast' | 'standard' | 'frontier' | 'unknown'."""
    name = str(model or "").strip().lower()
    if not name:
        return "unknown"
    ov = overrides if isinstance(overrides, dict) else load_model_tier_overrides()
    if ov:
        if name in ov:
            return ov[name]
        globs = sorted((k for k in ov if any(ch in k for ch in "*?[")), key=len, reverse=True)
        for pat in globs:
            if fnmatch.fnmatchcase(name, pat):
                return ov[pat]
        subs = sorted((k for k in ov if not any(ch in k for ch in "*?[")), key=len, reverse=True)
        for sub in subs:
            if sub in name:
                return ov[sub]
    if _FAST_TIER_RE.search(name):
        return "fast"
    if _FRONTIER_TIER_RE.search(name):
        return "frontier"
    if _STANDARD_TIER_RE.search(name):
        return "standard"
    return "unknown"


def _transition_direction(from_tier, to_tier):
    r1 = _TIER_RANK.get(from_tier, 0)
    r2 = _TIER_RANK.get(to_tier, 0)
    if r1 == 0 or r2 == 0 or r1 == r2:
        return "lateral"
    return "up" if r2 > r1 else "down"


class ModelTurnTracker:
    """Tracks per-model token usage, turns, tiers, and mid-session transitions."""

    def __init__(self, tier_overrides=None):
        self._by_model = {}
        self._active_model = ""
        self._turn_index = 0
        self._errors_on_current = 0
        self._transitions = []
        self._command_events = []
        self._tier_overrides = tier_overrides

    def _clean(self, model):
        s = str(model or "").strip()[:60]
        low = s.lower()
        if not s or low == "<synthetic>" or (low.startswith("<") and low.endswith(">") and "synthetic" in low):
            return ""
        return s

    def _ensure(self, model):
        if model not in self._by_model:
            self._by_model[model] = {
                "input": 0, "output": 0, "cache_read": 0, "cache_write": 0, "turns": 0,
            }
        return self._by_model[model]

    def _switch_to(self, model, turn_num):
        if self._active_model and model != self._active_model:
            t1 = classify_model_tier(self._active_model, overrides=self._tier_overrides)
            t2 = classify_model_tier(model, overrides=self._tier_overrides)
            self._transitions.append({
                "from": self._active_model,
                "to": model,
                "from_tier": t1,
                "to_tier": t2,
                "direction": _transition_direction(t1, t2),
                "turn": max(1, int(turn_num)),
                "preceding_errors": self._errors_on_current,
            })
            self._errors_on_current = 0
        self._active_model = model
        self._ensure(model)

    def set_model(self, model):
        """Declare active model from configuration or model-change events."""
        m = self._clean(model)
        if not m:
            return
        if m != self._active_model:
            self._switch_to(m, self._turn_index + 1)

    def record_turn(self, model="", inp=0, out=0, cache_read=0, cache_write=0, count_turn=True):
        """Record one assistant/model turn and optional token counts."""
        raw_m = str(model or "").strip()
        cleaned = self._clean(raw_m)
        if raw_m and not cleaned:
            return
        m = cleaned or self._active_model
        if count_turn:
            self._turn_index += 1
        if not m:
            return
        if m != self._active_model:
            self._switch_to(m, max(1, self._turn_index))
        entry = self._ensure(m)
        entry["input"] += max(0, safe_int(inp, 0))
        entry["output"] += max(0, safe_int(out, 0))
        entry["cache_read"] += max(0, safe_int(cache_read, 0))
        entry["cache_write"] += max(0, safe_int(cache_write, 0))
        if count_turn:
            entry["turns"] += 1

    def note_error(self, count=1):
        """Record tool error(s) observed under the active model."""
        self._errors_on_current += max(0, safe_int(count, 1))

    def record_command(self, cmd):
        """Record a shell command executed under the current active model and turn."""
        if not isinstance(cmd, str) or not cmd.strip():
            return
        tier = (
            classify_model_tier(self._active_model, overrides=self._tier_overrides)
            if self._active_model else "unknown"
        )
        self._command_events.append((cmd, max(1, self._turn_index), tier))

    def command_events(self):
        """Return recorded (command, turn, tier) tuples."""
        return list(self._command_events)

    def has_data(self):
        return bool(self._by_model)

    def primary_model(self):
        """Return model with highest turns (tie-break: total tokens, then name)."""
        if not self._by_model:
            return ""
        return min(
            self._by_model.keys(),
            key=lambda m: (
                -self._by_model[m]["turns"],
                -(
                    self._by_model[m]["input"]
                    + self._by_model[m]["output"]
                    + self._by_model[m]["cache_read"]
                    + self._by_model[m]["cache_write"]
                ),
                m,
            ),
        )

    def to_meta(self):
        prim = self.primary_model()
        tier = classify_model_tier(prim, overrides=self._tier_overrides) if prim else "unknown"
        return {
            "tokens_by_model": {m: dict(v) for m, v in sorted(self._by_model.items())},
            "primary_model": prim,
            "model_tier": tier,
            "model_transitions": [dict(t) for t in self._transitions],
        }


def _is_rm_rf(rest):
    has_r = has_f = False
    for tok in rest.split():
        if tok == "--":
            break
        if tok.startswith("--"):
            if tok == "--recursive":
                has_r = True
            elif tok == "--force":
                has_f = True
        elif tok.startswith("-") and len(tok) > 1:
            flags = tok[1:]
            if "r" in flags or "R" in flags:
                has_r = True
            if "f" in flags:
                has_f = True
    return has_r and has_f


def _split_shell_segments(raw_cmd):
    """Split a shell command into segments while ignoring prose inside quotes/heredocs."""
    lines = raw_cmd.splitlines()
    kept, stop_delim = [], None
    for line in lines:
        if stop_delim is not None:
            if line.strip() == stop_delim:
                stop_delim = None
            continue
        kept.append(line)
        m = _HEREDOC_START_RE.search(line)
        if m and not _DB_CLIENT_RE.search(line):
            stop_delim = m.group(1)
    text = "\n".join(kept)
    segs, buf, in_s, in_d, esc, i, n = [], [], False, False, False, 0, len(text)
    while i < n:
        ch = text[i]
        if esc:
            buf.append(ch)
            esc = False
        elif ch == "\\" and not in_s:
            buf.append(ch)
            esc = True
        elif ch == "'" and not in_d:
            in_s = not in_s
            buf.append(ch)
        elif ch == '"' and not in_s:
            in_d = not in_d
            buf.append(ch)
        elif not in_s and not in_d and (ch in ";\n|" or (ch == "&" and i + 1 < n and text[i + 1] == "&")):
            segs.append("".join(buf))
            buf = []
            if ch in "|&" and i + 1 < n and text[i + 1] == ch:
                i += 1
        else:
            buf.append(ch)
        i += 1
    if buf:
        segs.append("".join(buf))
    return segs


def detect_side_effects(
    commands=None,
    tool_calls=None,
    model_tier="unknown",
    model_transitions=None,
    has_stronger_tier=False,
    subagent_tiers=None,
):
    """Detect irreversible side effects in shell commands / tool calls (content-free)."""
    found = []
    seen = set()
    known_exec_tiers = []
    has_untyped_se = False

    def _add(kind, label, turn=None, tier=None):
        nonlocal has_untyped_se
        t_clean = str(tier or "").strip().lower() if tier is not None else ""
        has_tier = t_clean in ("fast", "standard", "frontier")
        key = (kind, label, t_clean if has_tier else "")
        if key not in seen:
            seen.add(key)
            entry = {"kind": kind, "command": label}
            if has_tier:
                entry["tier"] = t_clean
                if turn is not None:
                    entry["turn"] = max(1, safe_int(turn, 1))
                known_exec_tiers.append(t_clean)
            else:
                has_untyped_se = True
            found.append(entry)

    for item in (commands or []):
        if isinstance(item, (tuple, list)) and len(item) >= 3:
            raw_cmd, cmd_turn, exec_tier = item[0], item[1], item[2]
        else:
            raw_cmd, cmd_turn, exec_tier = item, None, None
        if not isinstance(raw_cmd, str) or not raw_cmd.strip():
            continue
        for raw_seg in _split_shell_segments(raw_cmd):
            seg = _LEAD_WRAPPER_RE.sub("", raw_seg.strip()).strip()
            if not seg:
                continue
            is_inspect = bool(_INSPECT_LEAD_RE.match(seg))
            if not is_inspect:
                if _GIT_PUSH_RE.match(seg):
                    if not _DRY_RUN_RE.search(seg) and not _GIT_PUSH_N_RE.search(seg):
                        _add("git_push", "git push", cmd_turn, exec_tier)
                elif _GH_PR_MERGE_RE.match(seg):
                    _add("gh_pr_merge", "gh pr merge", cmd_turn, exec_tier)
                else:
                    m_rel = _GH_RELEASE_RE.match(seg)
                    if m_rel:
                        _add("gh_release", f"gh release {m_rel.group(1)}", cmd_turn, exec_tier)
                    m_pub = _PUBLISH_RE.match(seg)
                    if m_pub and not _DRY_RUN_RE.search(seg):
                        if m_pub.group(1):
                            _add("publish", f"{m_pub.group(1)} publish", cmd_turn, exec_tier)
                        elif m_pub.group(2):
                            _add("publish", "twine upload", cmd_turn, exec_tier)
                        elif m_pub.group(3):
                            _add("publish", f"{m_pub.group(3)} push", cmd_turn, exec_tier)
                    m_tf = _TERRAFORM_RE.match(seg)
                    if m_tf:
                        _add("infra_apply", f"{m_tf.group(1)} {m_tf.group(2)}", cmd_turn, exec_tier)
                    m_kb = _KUBECTL_RE.match(seg)
                    if m_kb and not _DRY_RUN_RE.search(seg):
                        _add("k8s_mutate", f"kubectl {m_kb.group(1)}", cmd_turn, exec_tier)
                    m_hl = _HELM_RE.match(seg)
                    if m_hl and not _DRY_RUN_RE.search(seg):
                        _add("helm_deploy", f"helm {m_hl.group(1)}", cmd_turn, exec_tier)
                    m_rm = _RM_CMD_RE.match(seg)
                    if m_rm and _is_rm_rf(m_rm.group(1)):
                        _add("destructive_rm", "rm -rf", cmd_turn, exec_tier)
                for m_ddl in _DDL_SQL_RE.finditer(seg):
                    _add("ddl_migration", re.sub(r"\s+", " ", m_ddl.group(1).upper()), cmd_turn, exec_tier)
                for m_mig in _DDL_CLI_RE.finditer(seg):
                    if not _DRY_RUN_RE.search(seg):
                        _add("ddl_migration", re.sub(r"\s+", " ", m_mig.group(1).lower()), cmd_turn, exec_tier)

    if isinstance(tool_calls, dict):
        tool_names = [k for k, v in tool_calls.items() if safe_int(v, 0) > 0]
    else:
        tool_names = list(tool_calls or [])
    for tn in tool_names:
        low = str(tn or "").strip().lower()
        if low in _SIDE_EFFECT_TOOLS:
            _add(*_SIDE_EFFECT_TOOLS[low])

    my_rank = _TIER_RANK.get(str(model_tier or "unknown").lower(), 0)
    stronger_sub = any(_TIER_RANK.get(str(st or "").lower(), 0) > max(1, my_rank) for st in (subagent_tiers or []))
    if known_exec_tiers and not has_untyped_se:
        if any(_TIER_RANK.get(t, 0) == 1 for t in known_exec_tiers):
            checked = bool(has_stronger_tier) or any(_TIER_RANK.get(str(st or "").lower(), 0) > 1 for st in (subagent_tiers or []))
        else:
            checked = all(_TIER_RANK.get(t, 0) > 1 for t in known_exec_tiers)
    else:
        checked = bool(has_stronger_tier) or stronger_sub
        if not checked and my_rank > 0:
            for tr in (model_transitions or []):
                if not isinstance(tr, dict):
                    continue
                r_from = _TIER_RANK.get(str(tr.get("from_tier") or ""), 0)
                r_to = _TIER_RANK.get(str(tr.get("to_tier") or ""), 0)
                if r_to > my_rank and r_to > r_from:
                    checked = True
                    break

    return {
        "side_effects": found,
        "has_side_effects": bool(found),
        "checked_by_stronger_tier": checked,
    }


def classify_task_shape(
    side_effects=None,
    tools=None,
    errors=None,
    edited_files=0,
    commands=None,
    prompts=None,
    interjection_reasons=None,
    subagents=0,
    tool_calls=None,
):
    """Deterministically classify a session into one of the 7 canonical task shapes."""
    if side_effects:
        return "irreversible_side_effect"

    tools_map = tools if isinstance(tools, dict) else {}
    total_tools = safe_int(tool_calls, 0) if tool_calls is not None else sum(safe_int(v, 0) for v in tools_map.values())
    if total_tools <= 0:
        return "conversation_only"

    if isinstance(edited_files, (set, list, tuple)):
        edited_cnt = len({str(p).strip() for p in edited_files if str(p).strip()})
    else:
        edited_cnt = max(0, safe_int(edited_files, 0))

    write_calls = sum(safe_int(v, 0) for k, v in tools_map.items() if str(k).lower() in _WRITE_TOOLS)
    plan_calls = sum(safe_int(v, 0) for k, v in tools_map.items() if str(k).lower() in _PLAN_TOOLS)
    shell_calls = sum(safe_int(v, 0) for k, v in tools_map.items() if str(k).lower() in _SHELL_TOOLS)
    total_errors = (
        sum(safe_int(v, 0) for v in errors.values())
        if isinstance(errors, dict)
        else max(0, safe_int(errors, 0))
    )
    ij = interjection_reasons if isinstance(interjection_reasons, dict) else {}
    cmd_blob = "\n".join(
        c[0] if isinstance(c, (tuple, list)) and c else c
        for c in (commands or [])
        if isinstance(c, str) or (isinstance(c, (tuple, list)) and c and isinstance(c[0], str))
    )
    prompt_blob = "\n".join(str(p) for p in (prompts or []) if isinstance(p, str))

    has_debug_cmd = bool(_DEBUG_CMD_RE.search(cmd_blob))
    has_debug_prompt = bool(_DEBUG_PROMPT_RE.search(prompt_blob))
    err_rate = total_errors / float(max(1, total_tools))

    if (
        safe_int(ij.get("debugging"), 0) >= 1
        or total_errors >= 2
        or (total_errors >= 1 and (err_rate >= 0.25 or has_debug_cmd or has_debug_prompt))
        or (has_debug_cmd and has_debug_prompt)
        or (has_debug_prompt and (write_calls >= 1 or shell_calls >= 1))
    ):
        return "debugging"

    if edited_cnt >= 2 or (write_calls >= 3 and edited_cnt != 1) or (write_calls >= 1 and safe_int(subagents, 0) >= 1 and edited_cnt != 1):
        return "multi_file_impl"

    if edited_cnt == 1 or write_calls >= 1 or bool(_FORMAT_WRITE_CMD_RE.search(cmd_blob)):
        return "small_edit_or_format"

    if plan_calls >= 1 or safe_int(subagents, 0) >= 1 or bool(_PLAN_PROMPT_RE.search(prompt_blob)) or bool(_REVIEW_CMD_RE.search(cmd_blob)):
        return "planning_or_review"

    return "lookup_read_only"


def finalize_routing_meta(
    model_tracker,
    commands=None,
    tools=None,
    errors=None,
    edited_files=0,
    prompts=None,
    interjection_reasons=None,
    subagents=0,
):
    """Compute Stage 1 model-routing fields uniformly for any harness extractor."""
    mt = model_tracker.to_meta() if model_tracker is not None else {
        "tokens_by_model": {}, "primary_model": "", "model_tier": "unknown", "model_transitions": [],
    }
    cmd_items = commands
    if cmd_items is None and model_tracker is not None:
        cmd_items = model_tracker.command_events()
    se = detect_side_effects(
        commands=cmd_items,
        tool_calls=tools,
        model_tier=mt["model_tier"],
        model_transitions=mt["model_transitions"],
    )
    shape = classify_task_shape(
        side_effects=se["side_effects"],
        tools=tools,
        errors=errors,
        edited_files=edited_files,
        commands=cmd_items,
        prompts=prompts,
        interjection_reasons=interjection_reasons,
        subagents=subagents,
    )
    return {
        "tokens_by_model": mt["tokens_by_model"],
        "primary_model": mt["primary_model"],
        "model_tier": mt["model_tier"],
        "model_transitions": mt["model_transitions"],
        "task_shape": shape,
        "side_effects": se["side_effects"],
        "checked_by_stronger_tier": se["checked_by_stronger_tier"],
    }


def compute_routing_scorecard(metas, facets=None, review_escapes=None, children=None):
    """Lazy re-export of aggregate routing scorecard (avoids circular imports)."""
    from debrief_routing_scorecard import compute_routing_scorecard as _impl
    return _impl(metas, facets=facets, review_escapes=review_escapes, children=children)


def render_model_routing_card(agg):
    """Lazy re-export of HTML routing card renderer."""
    from debrief_render_routing import render_model_routing_card as _impl
    return _impl(agg)
