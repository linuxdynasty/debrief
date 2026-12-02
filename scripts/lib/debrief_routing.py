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

from collections import Counter

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from debrief_common import safe_int  # noqa: E402
from debrief_routing_audit import (  # noqa: E402, F401
    classify_check_command,
    classify_check_commands,
    extract_git_pr_refs,
)
from debrief_side_effects import (  # noqa: E402, F401
    _is_rm_rf,
    _split_shell_segments,
    detect_side_effects,
)

VALID_TIERS = ("fast", "standard", "frontier", "unknown")
_TIER_RANK = {"unknown": 0, "fast": 1, "standard": 2, "frontier": 3}

VALID_TASK_SHAPES = (
    "irreversible_side_effect",
    "debugging",
    "multi_file_impl",
    "single_file_impl",
    "small_edit_or_format",
    "planning_or_review",
    "lookup_read_only",
    "conversation_only",
)
_SIMPLE_SHAPES = frozenset({"lookup_read_only", "small_edit_or_format", "conversation_only"})

_SYNTHETIC_MODEL_RE = re.compile(r"^<[^<>]+>$")
_MUSE_FAST_RE = re.compile(r"(?:^|[^a-z0-9])muse-ember(?:[^a-z]|$)", re.IGNORECASE)
_MUSE_STANDARD_RE = re.compile(r"(?:^|[^a-z0-9])muse-spark(?:[^a-z]|$)", re.IGNORECASE)
_MUSE_FRONTIER_RE = re.compile(r"(?:^|[^a-z0-9])muse-wonder(?:[^a-z]|$)", re.IGNORECASE)

# Explicit small/fast model families (checked before frontier/standard generation prefixes like gpt-5-mini / o3-mini).
_FAST_TIER_RE = re.compile(
    r"(?:^|[^a-z0-9])(haiku|claude-instant|flash|mini|nano|lite|tiny|micro|small|gpt-3\.5|[1-9]b|1[0-4]b)(?:$|[^a-z0-9])",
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
# Generic speed/serving-mode tokens checked AFTER frontier/standard families so
# fast-mode frontier models (e.g. claude-opus-4-fast, gpt-5.3-codex-spark) are not downgraded.
_GENERIC_FAST_TIER_RE = re.compile(
    r"(?:^|[^a-z0-9])(instant|spark|fast)(?:$|[^a-z0-9])",
    re.IGNORECASE,
)

_TIER_OVERRIDE_CACHE = {"key": None, "data": {}}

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
    r"\b(?:"
    r"debug(?:ging|ged)?|diagnos(?:e|ing|is)|troubleshoot(?:ing)?|root[\s-]cause|bisect|"
    r"investigat(?:e|ing)\s+(?:the\s+|this\s+|a\s+|why\s+)?(?:bug|crash|failure|error|regression|flak\w+|outage|issue|panic|hang|leak|timeout)|"
    r"(?:fix|resolv(?:e|ing)|track\s+down|hunt\s+down|figure\s+out)\s+(?:the\s+|this\s+|a\s+)?(?:bug|crash|failing|failure|regression|flak\w+|broken|panic|exception|traceback|stack\s*trace|error|hang|deadlock|race|leak|issue)|"
    r"why\s+(?:is|does|did|are)\s+(?:it|this|that|the\s+\w+|ci|tests?)\s+(?:fail\w*|crash\w*|break\w*|hang\w*|error\w*|panic\w*|broken)|"
    r"traceback|stack\s*trace|segfault|panic:|null\s*pointer|nil\s*pointer|deadlock|"
    r"flaky\s+(?:test|ci|build|failure)|regression\s+in|still\s+failing|keeps?\s+failing|broken\s+(?:build|test|ci|deploy|pipeline)"
    r")\b",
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


def clean_model_name(model):
    """Normalize a model name, returning '' for empty or angle-bracketed synthetic placeholders."""
    s = str(model or "").strip()[:60]
    if not s:
        return ""
    low = s.lower()
    if low == "<synthetic>" or _SYNTHETIC_MODEL_RE.match(s) or (low.startswith("<") and low.endswith(">") and "synthetic" in low):
        return ""
    return s


def classify_model_tier_with_source(model, overrides=None):
    """Classify a model name into (tier, source) where source is 'override' | 'heuristic' | 'unknown'."""
    name = clean_model_name(model).lower()
    if not name:
        return "unknown", "unknown"
    ov = overrides if isinstance(overrides, dict) else load_model_tier_overrides()
    if ov:
        if name in ov:
            return ov[name], "override"
        globs = sorted((k for k in ov if any(ch in k for ch in "*?[")), key=len, reverse=True)
        for pat in globs:
            if fnmatch.fnmatchcase(name, pat):
                return ov[pat], "override"
        subs = sorted((k for k in ov if not any(ch in k for ch in "*?[")), key=len, reverse=True)
        for sub in subs:
            if sub in name:
                return ov[sub], "override"
    if _MUSE_FAST_RE.search(name):
        return "fast", "heuristic"
    if _MUSE_STANDARD_RE.search(name):
        return "standard", "heuristic"
    if _MUSE_FRONTIER_RE.search(name):
        return "frontier", "heuristic"
    if _FAST_TIER_RE.search(name):
        return "fast", "heuristic"
    if _FRONTIER_TIER_RE.search(name):
        return "frontier", "heuristic"
    if _STANDARD_TIER_RE.search(name):
        return "standard", "heuristic"
    if _GENERIC_FAST_TIER_RE.search(name):
        return "fast", "heuristic"
    return "unknown", "unknown"


def classify_model_tier(model, overrides=None):
    """Classify a model name into 'fast' | 'standard' | 'frontier' | 'unknown'."""
    return classify_model_tier_with_source(model, overrides=overrides)[0]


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
        self._check_runs = Counter()
        self._check_failures = Counter()
        self._pending_checks = {}
        self._fail_streak = Counter()
        self._check_retry_loops = 0
        self._check_escalations = 0
        self._has_unrecovered_check_failure = False

    def _clean(self, model):
        return clean_model_name(model)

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
            direction = _transition_direction(t1, t2)
            self._transitions.append({
                "from": self._active_model,
                "to": model,
                "from_tier": t1,
                "to_tier": t2,
                "direction": direction,
                "turn": max(1, int(turn_num)),
                "preceding_errors": self._errors_on_current,
            })
            if direction == "up":
                if self._has_unrecovered_check_failure:
                    self._check_escalations += 1
                    self._has_unrecovered_check_failure = False
                self._fail_streak.clear()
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

    def record_command(self, cmd, tool_use_id="", epoch=None):
        """Record a shell command executed under the current active model and turn."""
        if not isinstance(cmd, str) or not cmd.strip():
            return
        tier = (
            classify_model_tier(self._active_model, overrides=self._tier_overrides)
            if self._active_model else "unknown"
        )
        turn = max(1, self._turn_index)
        if epoch is not None:
            self._command_events.append((cmd, turn, tier, epoch))
        else:
            self._command_events.append((cmd, turn, tier))
        kinds = classify_check_commands(cmd)
        if kinds:
            for k in kinds:
                self._check_runs[k] += 1
            uid = str(tool_use_id or "").strip()
            if uid:
                self._pending_checks[uid] = (kinds, turn, tier)

    def note_command_error(self, tool_use_id=""):
        """Record a failed tool result for a previously tracked check command."""
        uid = str(tool_use_id or "").strip()
        if not uid:
            return
        entry = self._pending_checks.pop(uid, None)
        if not entry:
            return
        kinds, _, tier = entry
        for k in kinds:
            self._check_failures[k] += 1
            skey = (tier, k)
            self._fail_streak[skey] += 1
            if self._fail_streak[skey] >= 2:
                self._check_retry_loops += 1
        self._has_unrecovered_check_failure = True

    def note_command_ok(self, tool_use_id=""):
        """Record a passing tool result for a previously tracked check command."""
        uid = str(tool_use_id or "").strip()
        if not uid:
            return
        entry = self._pending_checks.pop(uid, None)
        if not entry:
            return
        kinds, _, _ = entry
        for skey in [sk for sk in self._fail_streak if sk[1] in kinds]:
            self._fail_streak.pop(skey, None)
        if not any(v > 0 for v in self._fail_streak.values()):
            self._has_unrecovered_check_failure = False

    def command_events(self):
        """Return recorded (command, turn, tier) tuples."""
        return list(self._command_events)

    def active_model(self):
        """Return the currently active model name (or '' if unset)."""
        return self._active_model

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
            "check_runs": dict(sorted(self._check_runs.items())),
            "check_failures": dict(sorted(self._check_failures.items())),
            "check_failures_total": sum(self._check_failures.values()),
            "check_retry_loops": self._check_retry_loops,
            "check_escalations": self._check_escalations,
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
    error_categories=None,
    non_path_errors=None,
    check_runs=None,
    check_retry_loops=0,
    assistant_turns=0,
):
    """Deterministically classify a session's work shape (orthogonal to has_side_effects)."""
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
    if non_path_errors is not None:
        np_errors = max(0, safe_int(non_path_errors, 0))
    elif isinstance(error_categories, dict):
        excluded = (
            safe_int(error_categories.get("File Not Found"), 0)
            + safe_int(error_categories.get("Hook Blocked"), 0)
            + safe_int(error_categories.get("User Rejected"), 0)
        )
        np_errors = max(0, total_errors - excluded)
    else:
        np_errors = total_errors
    total_check_runs = (
        sum(safe_int(v, 0) for v in check_runs.values())
        if isinstance(check_runs, dict)
        else max(0, safe_int(check_runs, 0))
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
    np_err_rate = np_errors / float(max(1, total_tools))

    if (
        safe_int(ij.get("debugging"), 0) >= 1
        or safe_int(check_retry_loops, 0) >= 1
        or (np_errors >= 3 and np_err_rate >= 0.15)
        or (has_debug_prompt and (np_errors >= 1 or has_debug_cmd or write_calls >= 1 or shell_calls >= 1))
    ):
        return "debugging"

    if edited_cnt >= 2 or (write_calls >= 3 and edited_cnt != 1) or (write_calls >= 1 and safe_int(subagents, 0) >= 1 and edited_cnt != 1):
        return "multi_file_impl"

    if edited_cnt == 1 or write_calls >= 1 or bool(_FORMAT_WRITE_CMD_RE.search(cmd_blob)):
        heavy_single_file = (
            write_calls >= 6
            or total_tools >= 15
            or safe_int(assistant_turns, 0) >= 8
            or total_check_runs >= 3
            or safe_int(subagents, 0) >= 1
        )
        if heavy_single_file:
            return "single_file_impl"
        return "small_edit_or_format"

    if plan_calls >= 1 or safe_int(subagents, 0) >= 1 or bool(_PLAN_PROMPT_RE.search(prompt_blob)) or bool(_REVIEW_CMD_RE.search(cmd_blob)):
        return "planning_or_review"

    if side_effects:
        return "irreversible_side_effect"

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
    error_categories=None,
    base_branch="",
    base_commit="",
    assistant_turns=0,
):
    """Compute Stage 1 model-routing fields uniformly for any harness extractor."""
    mt = model_tracker.to_meta() if model_tracker is not None else {
        "tokens_by_model": {}, "primary_model": "", "model_tier": "unknown", "model_transitions": [],
        "check_runs": {}, "check_failures": {}, "check_failures_total": 0,
        "check_retry_loops": 0, "check_escalations": 0,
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
    total_errors = (
        sum(safe_int(v, 0) for v in errors.values())
        if isinstance(errors, dict)
        else max(0, safe_int(errors, 0))
    )
    if isinstance(error_categories, dict):
        excluded = (
            safe_int(error_categories.get("File Not Found"), 0)
            + safe_int(error_categories.get("Hook Blocked"), 0)
            + safe_int(error_categories.get("User Rejected"), 0)
        )
    else:
        excluded = 0
    non_path_errors = max(0, total_errors - excluded)
    model_turns_sum = sum(
        safe_int(v.get("turns"), 0) for v in (mt.get("tokens_by_model") or {}).values() if isinstance(v, dict)
    )
    eff_turns = max(safe_int(assistant_turns, 0), model_turns_sum)
    shape = classify_task_shape(
        side_effects=se["side_effects"],
        tools=tools,
        errors=errors,
        edited_files=edited_files,
        commands=cmd_items,
        prompts=prompts,
        interjection_reasons=interjection_reasons,
        subagents=subagents,
        error_categories=error_categories,
        non_path_errors=non_path_errors,
        check_runs=mt.get("check_runs"),
        check_retry_loops=safe_int(mt.get("check_retry_loops"), 0),
        assistant_turns=eff_turns,
    )
    refs = extract_git_pr_refs(cmd_items, base_branch=base_branch, base_commit=base_commit)
    return {
        "tokens_by_model": mt["tokens_by_model"],
        "primary_model": mt["primary_model"],
        "model_tier": mt["model_tier"],
        "model_transitions": mt["model_transitions"],
        "task_shape": shape,
        "has_side_effects": bool(se["side_effects"]),
        "side_effects": se["side_effects"],
        "checked_by_stronger_tier": se["checked_by_stronger_tier"],
        "branches": refs["branches"],
        "pr_refs": refs["pr_refs"],
        "commits": refs["commits"],
        "check_runs": mt.get("check_runs", {}),
        "check_failures": mt.get("check_failures", {}),
        "check_failures_total": safe_int(mt.get("check_failures_total"), 0),
        "check_retry_loops": safe_int(mt.get("check_retry_loops"), 0),
        "check_escalations": safe_int(mt.get("check_escalations"), 0),
        "non_path_errors": non_path_errors,
    }


def compute_routing_scorecard(
    metas, facets=None, review_escapes=None, children=None, routing_evals=None, failure_evidence=None
):
    """Lazy re-export of aggregate routing scorecard (avoids circular imports)."""
    from debrief_routing_scorecard import compute_routing_scorecard as _impl
    return _impl(
        metas,
        facets=facets,
        review_escapes=review_escapes,
        children=children,
        routing_evals=routing_evals,
        failure_evidence=failure_evidence,
    )


def render_model_routing_card(agg):
    """Lazy re-export of HTML routing card renderer."""
    from debrief_render_routing import render_model_routing_card as _impl
    return _impl(agg)
