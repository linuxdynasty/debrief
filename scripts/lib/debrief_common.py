#!/usr/bin/env python3
"""Shared utilities, constants, and facet validation for the /debrief v2 pipeline."""
import datetime
import json
import math
import os
import re
import tempfile

META_SCHEMA_VERSION = 13
FIXTURE_SESSIONS = frozenset({"abcdefghijkl", "ses9"})
FIXTURE_SESSION_RE = re.compile(r"^t[0-9]{4,}$")
TS_RE = re.compile(r"^\d{4}-\d{2}-\d{2}")

EXT_LANG = {
    ".go": "Go", ".md": "Markdown", ".mdx": "Markdown", ".sh": "Shell",
    ".bash": "Shell", ".zsh": "Shell", ".yml": "YAML", ".yaml": "YAML",
    ".py": "Python", ".ts": "TypeScript", ".tsx": "TypeScript",
    ".js": "JavaScript", ".jsx": "JavaScript", ".mjs": "JavaScript",
    ".json": "JSON", ".sql": "SQL", ".tf": "Terraform", ".tfvars": "Terraform",
    ".hcl": "Terraform", ".html": "HTML", ".htm": "HTML", ".css": "CSS",
    ".rs": "Rust", ".proto": "Protobuf", ".toml": "TOML", ".rb": "Ruby",
    ".java": "Java", ".c": "C", ".h": "C", ".cpp": "C++", ".cs": "C#",
}

VALID_OUTCOMES = frozenset({
    "fully_achieved", "mostly_achieved", "partially_achieved",
    "not_achieved", "unclear",
})
VALID_SESSION_TYPES = frozenset({
    "single_task", "multi_task", "iterative_refinement",
    "exploration", "delegated_subagent", "quick_question",
})
VALID_SATISFACTION = frozenset({
    "satisfied", "likely_satisfied", "unsure", "dissatisfied", "frustrated",
})
VALID_FRICTION = frozenset({
    "buggy_code", "wrong_approach", "hook_or_env_retry",
    "stale_status", "tool_failure", "misunderstood_request",
    "missing_path_probe", "excessive_changes", "context_loss",
    "user_rejected_action",
})
VALID_SUCCESS = frozenset({
    "good_debugging", "multi_file_changes", "correct_code_edits",
    "hostile_review", "red_first_tests", "good_explanations",
    "fast_accurate_search", "proactive_help", "clean_orchestration",
    "none",
})


def xdg_data_home():
    return os.environ.get("XDG_DATA_HOME") or os.path.expanduser("~/.local/share")


def default_data_dir():
    override = (os.environ.get("DEBRIEF_DATA_DIR") or "").strip()
    if override:
        return os.path.expanduser(override)
    app = (os.environ.get("DEBRIEF_APP_NAME") or "debrief").strip() or "debrief"
    return os.path.join(xdg_data_home(), app)


def default_cache_dir():
    return os.path.join(default_data_dir(), "debrief-cache")


def default_reports_dir():
    return os.path.join(default_data_dir(), "debrief-reports")


def default_eval_history():
    return os.path.join(default_data_dir(), "replay-eval-history.jsonl")


def default_usage_log():
    return os.path.join(default_data_dir(), "skills-usage.jsonl")


def is_fixture_session(sid):
    s = str(sid or "").strip()
    return s in FIXTURE_SESSIONS or bool(FIXTURE_SESSION_RE.match(s))


def load_aliases(path=None):
    target = (path or os.environ.get("DEBRIEF_ALIASES_FILE") or "").strip()
    if not target:
        return {}
    try:
        with open(target, encoding="utf-8") as fh:
            out = {}
            for line in fh:
                s = line.strip()
                if not s or s.startswith("#"):
                    continue
                parts = s.split("\t")
                if len(parts) >= 2 and parts[0].strip() and parts[1].strip():
                    out[parts[0].strip()] = parts[1].strip()
            return out
    except OSError:
        return {}


ALIASES = load_aliases()


def configure_aliases(path):
    """Reload global ALIASES from an explicit TSV path (for standalone / repo-agnostic use)."""
    global ALIASES
    if path:
        ALIASES = load_aliases(path)
    return ALIASES


def canon_skill(name):
    bare = str(name or "").strip().split(":")[-1]
    bare = re.sub(r"[^A-Za-z0-9._-]", "", bare)[:40]
    return ALIASES.get(bare, bare)


READ_FILE_TOOLS = frozenset({"read", "read_file", "view_file"})
_NON_SKILL_PARENT_DIRS = frozenset({"", ".", "..", "skill", "skills"})
_SHELL_READ_CMDS = frozenset({"cat", "head", "tail", "sed", "less", "more", "bat", "nl"})
_SHELL_SEG_SPLIT_RE = re.compile(r"(?:&&|\|\||[;|\n])")
_SKILL_MD_TOKEN_RE = re.compile(
    r"(?:^|[\s'\"(=])([A-Za-z0-9._~:/\\-]*[A-Za-z0-9._-]+[/\\]SKILL\.md)(?=$|[\s'\"`,;)\]}])"
)
_SKILL_WRITE_REDIR_RE = re.compile(r">{1,2}\s*['\"]?[^\s'\"]*SKILL\.md(?=$|[\s'\"`,;)\]}])")
_SED_INPLACE_RE = re.compile(r"(?:^|\s)-(?:[A-Za-z]*i|-in-place)\b")


def skill_from_path(raw_path):
    """Extract canonical skill name from a ``.../<skill>/SKILL.md`` path."""
    if not isinstance(raw_path, str):
        return ""
    cleaned = raw_path.strip().strip("\"'").replace("\\", "/").rstrip("/")
    parts = [seg for seg in cleaned.split("/") if seg]
    if len(parts) < 2 or parts[-1] != "SKILL.md":
        return ""
    parent = parts[-2]
    if parent.lower() in _NON_SKILL_PARENT_DIRS:
        return ""
    return canon_skill(parent)


def skill_from_read_path(tool_name, raw_path, read_tools=READ_FILE_TOOLS):
    """Extract canonical skill name only when ``tool_name`` is a read-only tool."""
    t = str(tool_name or "").strip().lower()
    if t not in read_tools:
        return ""
    return skill_from_path(raw_path)


def skills_from_read_command(raw_cmd):
    """Extract canonical skill names read via read-only shell commands (e.g. cat/head/sed)."""
    if not isinstance(raw_cmd, str) or "SKILL.md" not in raw_cmd:
        return []
    found = []
    seen = set()
    for seg in _SHELL_SEG_SPLIT_RE.split(raw_cmd):
        if "SKILL.md" not in seg or _SKILL_WRITE_REDIR_RE.search(seg):
            continue
        tokens = seg.strip().split()
        cmd = ""
        for tok in tokens:
            if "=" in tok and not tok.startswith(("/", ".", "-")):
                continue
            base = os.path.basename(tok.strip("\"'")).lower()
            if base in ("env", "command"):
                continue
            cmd = base
            break
        if cmd not in _SHELL_READ_CMDS:
            continue
        if cmd == "sed" and _SED_INPLACE_RE.search(seg):
            continue
        for m in _SKILL_MD_TOKEN_RE.finditer(seg):
            sk = skill_from_path(m.group(1))
            if sk and sk not in seen:
                seen.add(sk)
                found.append(sk)
    return found


def safe_int(val, default=0):
    if isinstance(val, bool) or val is None:
        return default
    try:
        return int(val)
    except (TypeError, ValueError):
        return default


def safe_float(val, default=0.0):
    if isinstance(val, bool) or val is None:
        return default
    try:
        num = float(val)
    except (TypeError, ValueError):
        return default
    return num if math.isfinite(num) else default


def canonical_token_fields(fresh=0, cache_read=0, cache_write=0, out=0):
    """Return canonical disjoint input/cache/output token fields for Stage 1 metas."""
    f = max(0, safe_int(fresh, 0))
    cr = max(0, safe_int(cache_read, 0))
    cw = max(0, safe_int(cache_write, 0))
    o = max(0, safe_int(out, 0))
    total_in = f + cr + cw
    return {
        "tokens_input_fresh": f,
        "tokens_cache_read": cr,
        "tokens_cache_write": cw,
        "tokens_in_total": total_in,
        "tokens_in": total_in,
        "tokens_out": o,
    }


def session_models_from_tokens_by_model(tokens_by_model):
    """Derive per-model turn counts from ModelTurnTracker tokens_by_model."""
    if not isinstance(tokens_by_model, dict):
        return {}
    out = {
        m: safe_int(d.get("turns"), 0)
        for m, d in tokens_by_model.items()
        if m and isinstance(d, dict) and safe_int(d.get("turns"), 0) > 0
    }
    if not out:
        out = {m: 1 for m, d in tokens_by_model.items() if m and isinstance(d, dict)}
    return out


def resolve_since(since_str="", days=30):
    """Return (since_date_yyyy_mm_dd, since_epoch_float)."""
    s = (since_str or "").strip()
    if s:
        if not re.fullmatch(r"\d{4}-\d{2}-\d{2}", s):
            raise SystemExit(f"debrief: invalid --since date (expected YYYY-MM-DD): {s!r}")
        try:
            dt = datetime.datetime.fromisoformat(s + "T00:00:00+00:00")
        except ValueError as exc:
            raise SystemExit(f"debrief: invalid --since calendar date {s!r}: {exc}") from exc
        return s, dt.timestamp()
    d = max(1, safe_int(days, 30))
    dt = (datetime.datetime.now(datetime.timezone.utc)
          - datetime.timedelta(days=d)).replace(hour=0, minute=0, second=0, microsecond=0)
    return dt.date().isoformat(), dt.timestamp()


def ts_to_epoch(val):
    if isinstance(val, bool):
        return None
    if isinstance(val, (int, float)) and val > 0:
        if val > 1e17:
            return val / 1_000_000_000.0
        if val > 1e14:
            return val / 1_000_000.0
        if val > 1e11:
            return val / 1_000.0
        return float(val)
    if isinstance(val, str) and val:
        try:
            dt = datetime.datetime.fromisoformat(val.replace("Z", "+00:00"))
            if dt.tzinfo is None:
                dt = dt.replace(tzinfo=datetime.timezone.utc)
            return dt.timestamp()
        except ValueError:
            return None
    return None


def epoch_to_iso(ep):
    if ep is None:
        return None
    try:
        return datetime.datetime.fromtimestamp(ep, tz=datetime.timezone.utc).isoformat()
    except (OSError, OverflowError, ValueError):
        return None


def epoch_to_utc_hour(ep):
    if ep is None:
        return None
    try:
        return datetime.datetime.fromtimestamp(ep, tz=datetime.timezone.utc).hour
    except (OSError, OverflowError, ValueError):
        return None


def gap_bucket(sec):
    if sec < 10:
        return "2-10s"
    if sec < 30:
        return "10-30s"
    if sec < 60:
        return "30s-1m"
    if sec < 120:
        return "1-2m"
    if sec < 300:
        return "2-5m"
    if sec < 900:
        return "5-15m"
    return ">15m"


def lang_from_path(path):
    if not isinstance(path, str) or not path.strip():
        return ""
    base = os.path.basename(path.strip().rstrip("/"))
    if base in ("Dockerfile", "Containerfile") or base.startswith("Dockerfile."):
        return "Dockerfile"
    if base == "Makefile" or base.endswith(".mk"):
        return "Makefile"
    _, ext = os.path.splitext(base.lower())
    return EXT_LANG.get(ext, "")


_HOOK_BLOCK_CUE_RE = re.compile(
    r"\b(?:blocked|denied|deny|rejected|policy|guard|forbidden|disallowed)\b",
    re.IGNORECASE,
)


def categorize_error(tool_name, text=""):
    t = str(tool_name or "").lower()
    s = str(text or "").lower()
    if any(
        k in s
        for k in (
            "skill-nudge",
            "load skill",
            "blocked by hook",
            "hook blocked",
            "pretooluse",
            "denied by pre-tool",
            "denied by post-tool",
            "blocked (auto-hook)",
            "hook denied",
            "denied by hook",
        )
    ) or (
        ("pre-tool hook" in s or "post-tool hook" in s)
        and bool(_HOOK_BLOCK_CUE_RE.search(s))
    ):
        return "Hook Blocked"
    if any(k in s for k in ("rejected by user", "user rejected", "denied by user")):
        return "User Rejected"
    if any(k in s for k in ("no such file", "does not exist", "file not found", "enoent")):
        return "File Not Found"
    if any(k in s for k in ("timeout", "timed out", "deadline exceeded")):
        return "Timeout"
    if any(k in s for k in ("permission denied", "read-only", "sandbox", "outside workspace")):
        return "Permission/Sandbox"
    if "mcp" in t or "jira" in t or "github" in t or "http 5" in s or "rate limit" in s:
        return "MCP/API Error"
    if t in ("edit", "edit_file", "write", "write_file") or "not found in file" in s or "multiple occurrences" in s:
        return "Edit Failed"
    if t in ("bash", "run_command", "shell") or "exit status" in s or "exited with code" in s:
        return "Command Failed"
    return "Other"


def truncate_text(val, limit=240):
    s = re.sub(r"\s+", " ", str(val or "")).strip()
    if len(s) <= limit:
        return s
    return s[: limit - 1] + "…"


def load_json_lines(path):
    try:
        fh = open(path, encoding="utf-8", errors="replace")
    except OSError:
        return
    with fh:
        for line in fh:
            line = line.strip()
            if not line:
                continue
            try:
                rec = json.loads(line)
            except ValueError:
                continue
            if isinstance(rec, dict):
                yield rec


def read_json(path):
    try:
        with open(path, encoding="utf-8") as fh:
            data = json.load(fh)
        return data if isinstance(data, dict) else None
    except (OSError, ValueError):
        return None


def atomic_write_json(path, obj):
    os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(os.path.abspath(path)), suffix=".tmp")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump(obj, fh, indent=2, sort_keys=True)
            fh.write("\n")
        os.replace(tmp, path)
    except Exception:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def safe_key(harness, session_id):
    h = re.sub(r"[^a-z0-9_-]", "", str(harness or "unknown").lower())[:20] or "unknown"
    s = re.sub(r"[^A-Za-z0-9._-]", "_", str(session_id or ""))[:80]
    return f"{h}__{s}"


def normalize_friction_key(raw):
    k = re.sub(r"[^a-z0-9_]+", "_", str(raw or "").strip().lower()).strip("_")
    mapping = {
        "environment_issue": "hook_or_env_retry",
        "environment_issues": "hook_or_env_retry",
        "tool_environment_issue": "hook_or_env_retry",
        "tool_or_env_error": "hook_or_env_retry",
        "hook_block": "hook_or_env_retry",
        "hook_or_gate_block": "hook_or_env_retry",
        "file_not_found": "missing_path_probe",
        "stale_pr_status": "stale_status",
        "stale_context_or_branch": "stale_status",
        "passive_waiting": "stale_status",
    }
    k = mapping.get(k, k)
    return k if k in VALID_FRICTION else "tool_failure"


VALID_HARNESSES = ("muse", "agy", "claude", "codex", "opencode", "pi", "cursor")


def validate_facet(raw):
    """Validate and normalize one Stage 2 facet dict; returns (facet, err)."""
    if not isinstance(raw, dict):
        return None, "facet must be a JSON object"
    sid = str(raw.get("session_id") or "").strip()
    harness = str(raw.get("harness") or "").strip().lower()
    if not sid or harness not in VALID_HARNESSES:
        return None, f"missing/invalid session_id ({sid!r}) or harness ({harness!r})"
    outcome = str(raw.get("outcome") or "unclear").strip().lower()
    if outcome not in VALID_OUTCOMES:
        outcome = "unclear"
    stype = str(raw.get("session_type") or "single_task").strip().lower()
    if stype not in VALID_SESSION_TYPES:
        stype = "single_task"
    sat_raw = str(raw.get("satisfaction") or "likely_satisfied").strip().lower()
    sat_alias = {"happy": "satisfied", "very_satisfied": "satisfied"}
    sat = sat_alias.get(sat_raw, sat_raw)
    if sat not in VALID_SATISFACTION:
        sat = "unsure"
    ps = str(raw.get("primary_success") or "none").strip().lower()
    if ps not in VALID_SUCCESS:
        ps = "none"
    gmap = {}
    raw_gc = raw.get("goal_categories")
    if isinstance(raw_gc, dict):
        for k, v in raw_gc.items():
            ck = re.sub(r"[^a-z0-9_]+", "_", str(k).strip().lower()).strip("_")[:48]
            if ck:
                n = safe_int(v, 1)
                if n > 0:
                    gmap[ck] = gmap.get(ck, 0) + n
    elif isinstance(raw_gc, list):
        for item in raw_gc[:6]:
            ck = re.sub(r"[^a-z0-9_]+", "_", str(item).strip().lower()).strip("_")[:48]
            if ck:
                gmap[ck] = gmap.get(ck, 0) + 1
    fmap = {}
    raw_fc = raw.get("friction_counts")
    if isinstance(raw_fc, dict):
        for k, v in raw_fc.items():
            fk = normalize_friction_key(k)
            n = safe_int(v, 1)
            if n > 0:
                fmap[fk] = fmap.get(fk, 0) + n
    return {
        "session_id": sid,
        "harness": harness,
        "source_mtime": safe_float(raw.get("source_mtime"), 0.0),
        "underlying_goal": truncate_text(raw.get("underlying_goal") or "", 240),
        "goal_categories": gmap,
        "outcome": outcome,
        "session_type": stype,
        "friction_counts": fmap,
        "friction_detail": truncate_text(raw.get("friction_detail") or "", 400),
        "primary_success": ps,
        "satisfaction": sat,
        "brief_summary": truncate_text(raw.get("brief_summary") or "", 400),
        "imported_from": str(raw.get("imported_from") or ""),
    }, None


_AFFIRM = r"(?:yes|yep|yeah|yup|ok|okay|sure|lgtm|looks good|sounds good|go ahead|proceed|do it|ship it|merge|approved|great|thanks|thank you|perfect|nice|cool|awesome|good|fine|continue|please)"
_APPROVAL_RE = re.compile(rf"^{_AFFIRM}(?:[\s,!.-]+{_AFFIRM})*[\s!.,]*$", re.IGNORECASE)
_REDIRECT_DIRECT_RE = re.compile(
    r"(?:"
    r"(?:^|[.!?]\s+)(?:wait|hold\s+on)\s*[,!\u2014\u2013-]"
    r"|\binstead\s+of\b"
    r"|\b(?:actually\s+)?(?:do|use|try|make|keep|put|run|write|change(?:\s+it)?\s+to)\s+(?:\S+\s+){1,5}instead\b"
    r"|\bwrong\s+(?:file|branch|repo|repository|dir|directory|path|place|approach|function|method|class|test|command|target|pr|issue)\b"
    r"|\bthat(?:['\u2019]s|\s+is)\s+(?:wrong|incorrect|not\s+right)\b"
    r"|\byou(?:['\u2019]re|\s+are)\s+(?:wrong|mistaken|off\s+track|drifting)\b"
    r"|\bnot\s+what\s+i\s+(?:asked|meant|wanted|requested)\b"
    r"|\byou\s+(?:missed|skipped|forgot|ignored|broke|deleted|removed|overwrote|reverted|left\s+out)\b"
    r"|\b(?:still\s+haven['\u2019]t|didn['\u2019]t\s+finish|not\s+done\s+yet)\b"
    r"|\b(?:refollow|re-?follow|re-?read\s+the|stick\s+to\s+the)\b"
    r"|\b(?:don['\u2019]t|do\s+not|never)\s+(?:touch|skip|bypass|ignore|do\s+that|edit\s+that|modify\s+that|change\s+that|delete\s+that|push\s+yet|merge\s+yet)\b"
    r")",
    re.IGNORECASE,
)
_REDIRECT_ACTION_RE = re.compile(
    r"(?:"
    r"(?:^|[.!?]\s+)stop(?=$|[\s,!.;:\u2014\u2013-])"
    r"|\bplease\s+stop(?=$|[\s,!.;:\u2014\u2013-])"
    r"|\bstop\s*[,!\u2014\u2013-]"
    r"|\bstop\s+(?:doing|editing|modifying|touching|changing|rewriting|deleting|pushing|running|that|this|now|right\s+now)\b"
    r"|\b(?:revert|undo|roll\s*back)\s+(?:that|this|those|these|it|the\s+(?:last|change|changes|edit|edits|commit|commits))\b"
    r"|\bgo\s+back\s+(?:to|and)\b"
    r")",
    re.IGNORECASE,
)
_REDIRECT_NEG_PREFIX_RE = re.compile(
    r"(?:don['\u2019]t|do\s+not|never|not\s+to|not|no\s+need\s+to|shouldn['\u2019]t|needn['\u2019]t|avoid|non-?)\s*$",
    re.IGNORECASE,
)
# Backward-compatible symbol alias for DIRECT-pattern callers only;
# ACTION-class matches (with negation checks) require _is_redirect_prompt (used by classify_interjection).
_REDIRECT_RE = _REDIRECT_DIRECT_RE
_DEBUG_RE = re.compile(
    r"\b(error|errors|fail|failed|failing|failure|broken|bug|crash|traceback|exception|panic|exit code|doesn'?t work|didn'?t work|not working|still failing|stuck|hang|hanging|timeout|timed out|fix this|fix it|why is it failing|why did it fail|stack trace|503|500|404|403|segfault)\b",
    re.IGNORECASE,
)
_THOUGHT_RE = re.compile(
    r"(\?|\b(why |how does|how do|what does|what is|what if|should we|would it|could we|can we|compare|tradeoff|trade-off|explain|make sense|what do you think|opinion|thoughts|curious|wondering)\b)",
    re.IGNORECASE,
)
_SCOPE_RE = re.compile(
    r"\b(also|another thing|next[, ]|now add|let'?s add|can you add|one more|in addition|after that|plus |and also|also add|would be nice)\b",
    re.IGNORECASE,
)


def _is_redirect_prompt(text):
    """True when follow-up prompt text expresses a genuine course-correction."""
    if _REDIRECT_DIRECT_RE.search(text):
        return True
    for m in _REDIRECT_ACTION_RE.finditer(text):
        prefix = text[max(0, m.start() - 24):m.start()]
        if _REDIRECT_NEG_PREFIX_RE.search(prefix):
            continue
        return True
    return False


def classify_interjection(text):
    """Classify a follow-up user prompt into an intent category (content-free)."""
    s = re.sub(r"\s+", " ", str(text or "")).strip()
    if not s:
        return "clarification"
    if len(s) <= 60 and "?" not in s and _APPROVAL_RE.match(s):
        return "approval"
    if _is_redirect_prompt(s):
        return "redirect_goal"
    if _DEBUG_RE.search(s):
        return "debugging"
    if _THOUGHT_RE.search(s):
        return "thought_process"
    if _SCOPE_RE.search(s):
        return "new_scope"
    return "clarification"


def record_interjection(interjection_reasons, interjection_by_skill, text, active_skills):
    """Classify full follow-up prompt text and split credit across already-loaded skills."""
    reason = classify_interjection(text)
    interjection_reasons[reason] += 1
    if active_skills:
        share = 1.0 / float(len(active_skills))
        for sk in active_skills:
            interjection_by_skill[sk][reason] += share
    return reason


def finalize_interjection_by_skill(interjection_by_skill):
    """Return sorted, rounded {skill: {reason: float}} mapping for Stage 1 meta."""
    out = {}
    for sk in sorted(interjection_by_skill):
        reasons = {
            rk: round(val, 4)
            for rk, val in sorted(interjection_by_skill[sk].items())
            if val > 0
        }
        if reasons:
            out[sk] = reasons
    return out
