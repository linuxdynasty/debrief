#!/usr/bin/env python3
"""Deterministic failure evidence capture and SKILL.md frontmatter/hook inventory.

Pure Python 3 stdlib (zero external deps): secret/path redaction, per-session
failure/recovery tracking, cross-session rollup, and SKILL.md inventory.
"""
import ast
import os
import re
from collections import Counter, defaultdict

from debrief_common import canon_skill, safe_int, truncate_text
from debrief_side_effects import _split_shell_segments
from debrief_skill_costs import classify_skill_path, default_skill_dirs

SHELL_TOOLS = frozenset({
    "bash", "run_command", "shell", "shell_command", "exec",
    "exec_command", "terminal", "container.exec", "run_terminal_cmd",
})
IGNORED_FAILURE_CATEGORIES = frozenset({"Hook Blocked", "User Rejected"})

_SENSITIVE_WORD = r"(?:TOKEN|SECRET|KEY|PASS|PWD|AUTH|CRED|COOKIE|SESSION|API|PRIVATE)"
_SENSITIVE_NAME_RE = re.compile(_SENSITIVE_WORD, re.IGNORECASE)
_QUOTED_VAL = r"""(?:"(?:\\.|[^"\\])*(?:"|\\?$)|'(?:[^']*)(?:'|$)|[^\s;&|"'<>]+)"""
_NONFLAG_VAL = r"""(?:"(?:\\.|[^"\\])*(?:"|\\?$)|'(?:[^']*)(?:'|$)|(?![-\s;&|"'<>])[^\s;&|"'<>]+)"""
_SEG_BODY = r"""(?:[^;|&"'\n]|"(?:\\.|[^"\\])*(?:"|\\?$)|'(?:[^']*)(?:'|$))*?"""
_LEADING_ENV_RE = re.compile(rf"""([A-Za-z_][A-Za-z0-9_]*)={_QUOTED_VAL}(?:\s+|$)""")
_INLINE_SECRET_KV_RE = re.compile(
    rf"""(^|[\s?&;,("'])(--?[A-Za-z0-9_-]*{_SENSITIVE_WORD}[A-Za-z0-9_-]*|[A-Za-z_][A-Za-z0-9_]*{_SENSITIVE_WORD}[A-Za-z0-9_]*|{_SENSITIVE_WORD}[A-Za-z0-9_]*)={_QUOTED_VAL}""", re.I
)
_INLINE_SECRET_FLAG_RE = re.compile(
    rf"""(^|[\s;&|("'])(--[A-Za-z0-9_-]*{_SENSITIVE_WORD}[A-Za-z0-9_-]*)\s+{_NONFLAG_VAL}""", re.I
)
_LONG_USER_RE = re.compile(rf"""(^|[\s;|&])(--user(?:\s+|=)){_NONFLAG_VAL}""", re.IGNORECASE)
_CURL_SHORT_USER_RE = re.compile(rf"""(\bcurl\b{_SEG_BODY}\s-u\s+){_NONFLAG_VAL}""", re.IGNORECASE)
_PASS_LOWER_P_RE = re.compile(
    rf"""(\b(?:docker[ \t]+login|podman[ \t]+login|nerdctl[ \t]+login|helm[ \t]+registry[ \t]+login|mysql|mariadb|mysqldump|mysqladmin|mongosh|mongo|7z)\b{_SEG_BODY}[ \t]-p(?:[ \t]+|=)?){_NONFLAG_VAL}"""
)
_PASS_UPPER_P_RE = re.compile(rf"""(\b(?:sqlcmd|unzip|zip)\b{_SEG_BODY}[ \t]-P(?:[ \t]+|=)?){_NONFLAG_VAL}""")
_REDIS_AUTH_RE = re.compile(rf"""(\bredis-cli\b{_SEG_BODY}[ \t]-a[ \t]+){_NONFLAG_VAL}""")
_SUDO_PIPE_PW_RE = re.compile(rf"""(\b(?:echo|printf)\b[ \t]+)(?![ \t]*\|){_SEG_BODY}([ \t]*\|[ \t]*sudo\b{_SEG_BODY}[ \t]-S\b)""")
_SUDO_HERESTR_PW_RE = re.compile(rf"""(\bsudo\b{_SEG_BODY}[ \t]-S\b{_SEG_BODY}<<<[ \t]*){_QUOTED_VAL}""")
_URL_USERINFO_RE = re.compile(r"""([A-Za-z][A-Za-z0-9+.-]*://)([^\s/@"'<>?#]+@)""")
_SENSITIVE_HDR = (
    r"(?:Authorization\s*:\s*(?:(?:Bearer|Basic|Token|Api-?Key|Digest|OAuth|Bot)\s+)?"
    r"|X-(?:[A-Za-z0-9-]*-)?(?:API)?(?:TOKEN|KEY|SECRET|AUTH)(?:-[A-Za-z0-9-]+)?\s*:\s*)"
)
_SENSITIVE_HDR_RE = re.compile(
    rf'(?:"({_SENSITIVE_HDR})(?:\\.|[^"\\])+(?="|$)|\'({_SENSITIVE_HDR})[^\']+(?=\'|$)|\b({_SENSITIVE_HDR})(?:<redacted>|[^\s"\'<>]+))', re.I
)
_BEARER_TOK_RE = re.compile(r"\b(Bearer\s+)(?!<redacted\b)[A-Za-z0-9._~+/=-]{4,}", re.I)
_TOKEN_PREFIX_RE = re.compile(
    r"(?:\b(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9_]{8,}\b|\bgithub_pat_[A-Za-z0-9_]{8,}\b"
    r"|\bsk-(?:proj-|ant-|live-|test-)?[A-Za-z0-9_-]{8,}\b|\bxox[baprs]-[A-Za-z0-9-]{8,}\b"
    r"|\b(?:AKIA|ASIA)[0-9A-Z]{16}\b|\beyJ[A-Za-z0-9_-]{4,}\.eyJ[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]*)"
)
_WIN_HOME_PATH_RE = re.compile(r"""[A-Za-z]:[/\\]Users[/\\][A-Za-z0-9._-]+(?=[/\\]|$|[\s"'`,;:)\]}])""", re.I)
_HOME_PATH_RE = re.compile(r"""(?:/Users|/home)/[A-Za-z0-9._-]+(?=/|$|[\s"'`,;:)\]}])""")
_UUID_RE = re.compile(r"\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b", re.I)
_LONG_HEX_RE = re.compile(r"\b[0-9a-f]{16,}\b", re.I)
_TIMESTAMP_LINE_RE = re.compile(r"^\s*(?:created|completed)\s+at\s*:", re.I)
_CD_ONLY_RE = re.compile(r"^\s*cd(?:\s+.*)?$", re.I)
_DICT_MSG_RE = re.compile(r"""['"](?:message|reason|error|detail)['"]\s*:\s*(?:'((?:\\.|[^'\\])*)(?:'|$)|"((?:\\.|[^"\\])*)(?:"|$))""", re.I)

_FM_KEY_RE = re.compile(r"^([A-Za-z_][A-Za-z0-9_-]*)\s*:(.*)$")
_FM_BLOCK_RE = re.compile(r"^([>|])[+-]?[0-9]*(?:\s+#.*)?$")
_YAML_CLOSED_Q_RE = re.compile(r"""^("(?:\\.|[^"\\])*"|'(?:''|[^'])*')(?:\s*(?:#.*)?)$""")
_YAML_COMMENT_RE = re.compile(r"\s+#.*$")
_YAML_DQ_ESC_MAP = {"n": " ", "t": " ", "r": " ", '"': '"', "\\": "\\"}
_TRIGGER_CUE_RE = re.compile(
    r"(?:\buse\s+when\b|\bwhen\s+(?:asked|editing|writing|changing|running|investigating|working|debugging|reviewing)\b"
    r"|\bwhenever\b|\btrigger(?:s|ed|ing)?\b|\bactivate\s+when\b|\bbefore\s+|\bafter\s+|\bskip\s+for\b|\bnot\s+for\b|\buse\s+for\b)", re.I
)
_MOST_DEMANDED_RE = re.compile(r"Most demanded:\s*(.+?)(?:\.(?:\s|$)|$)")
_DEMAND_ITEM_RE = re.compile(r"([A-Za-z0-9._-]+)\s*\(([0-9,]+)\)")


def _redact_hdr(m):
    if m.group(1) is not None:
        return f'"{m.group(1)}<redacted>'
    return f"'{m.group(2)}<redacted>" if m.group(2) is not None else f"{m.group(3)}<redacted>"


def _strip_leading_sensitive_env(text):
    """Strip leading sensitive VAR=val assignments when a trailing command exists."""
    kept, pos = [], 0
    while pos < len(text):
        m = _LEADING_ENV_RE.match(text, pos)
        if not m:
            break
        if not _SENSITIVE_NAME_RE.search(m.group(1)):
            kept.append(m.group(0).strip())
        pos = m.end()
    rest = text[pos:].strip()
    if rest:
        return (" ".join(kept) + " " + rest).strip() if kept else rest
    return text


def _redact_secrets_and_paths(text):
    """Mask secrets, tokens, URL credentials, sensitive key=val/flags/headers, and home paths."""
    s = _URL_USERINFO_RE.sub(r"\1<redacted>@", str(text or ""))
    s = _SENSITIVE_HDR_RE.sub(_redact_hdr, s)
    for rx, repl in (
        (_BEARER_TOK_RE, r"\1<redacted>"), (_LONG_USER_RE, r"\1\2<redacted>"),
        (_CURL_SHORT_USER_RE, r"\1<redacted>"), (_PASS_LOWER_P_RE, r"\1<redacted>"),
        (_PASS_UPPER_P_RE, r"\1<redacted>"), (_REDIS_AUTH_RE, r"\1<redacted>"),
        (_SUDO_PIPE_PW_RE, r"\1<redacted>\2"), (_SUDO_HERESTR_PW_RE, r"\1<redacted>"),
        (_INLINE_SECRET_KV_RE, r"\1\2=<redacted>"), (_INLINE_SECRET_FLAG_RE, r"\1\2 <redacted>"),
        (_TOKEN_PREFIX_RE, "<redacted>"), (_WIN_HOME_PATH_RE, "~"), (_HOME_PATH_RE, "~"),
    ):
        s = rx.sub(repl, s)
    return s


def sanitize_command(cmd, max_len=120):
    """Normalize whitespace, strip/mask secrets and home paths, and truncate."""
    s = re.sub(r"\s+", " ", cmd if isinstance(cmd, str) else str(cmd or "")).strip()
    if not s:
        return ""
    return truncate_text(_redact_secrets_and_paths(_strip_leading_sensitive_env(s)), max_len)


def _humanize_dict_error(text):
    """Extract readable message/reason from a raw Python dict or JSON error repr."""
    s = text.strip()
    if not s.startswith("{"):
        return text
    if s.endswith("}"):
        try:
            obj = ast.literal_eval(s)
        except (ValueError, SyntaxError, TypeError, MemoryError, RecursionError):
            obj = None
        if isinstance(obj, dict):
            for k in ("message", "reason", "error", "detail"):
                v = obj.get(k)
                if isinstance(v, dict):
                    v = next((v.get(nk) for nk in ("message", "reason", "detail") if isinstance(v.get(nk), str) and v.get(nk).strip()), None)
                if isinstance(v, str) and v.strip():
                    return v.strip().splitlines()[0].strip()
    for m in _DICT_MSG_RE.finditer(s):
        val = (m.group(1) if m.group(1) is not None else m.group(2) or "").strip()
        if val:
            return val.replace("\\'", "'").replace('\\"', '"').replace("\\n", " ").strip()
    return text


def sanitize_error_reason(text, max_len=120):
    """Extract first meaningful error line, humanize dict reprs, redact secrets/paths, truncate."""
    raw = str(text or "")
    if not raw.strip():
        return ""
    raw = _humanize_dict_error(raw) if raw.lstrip().startswith("{") else raw
    lines = [s for s in (ln.strip() for ln in raw.replace("\r\n", "\n").split("\n")) if s]
    line = next((s for s in lines if not _TIMESTAMP_LINE_RE.match(s)), lines[0] if lines else "")
    line = _redact_secrets_and_paths(_humanize_dict_error(line)) if line else ""
    return truncate_text(_LONG_HEX_RE.sub("<hex>", _UUID_RE.sub("<uuid>", line)), max_len) if line else ""


def normalize_command_pattern(tool_name, cmd):
    """Return a concise redacted command signature for shell tools, or tool name otherwise."""
    tool_norm = str(tool_name or "unknown").strip().lower() or "unknown"
    raw = str(cmd or "").strip() if tool_norm in SHELL_TOOLS else ""
    if not raw:
        return tool_norm
    segs = [seg.strip() for seg in _split_shell_segments(_SUDO_PIPE_PW_RE.sub(r"\1<redacted>\2", raw)) if seg.strip()]
    return sanitize_command(next((seg for seg in segs if not _CD_ONLY_RE.match(seg)), segs[0]), max_len=80) or tool_norm if segs else tool_norm


class FailureEvidenceTracker:
    """Per-session failure signature & recovery tracker (ignores Hook Blocked / User Rejected)."""

    def __init__(self):
        self._entries = {}
        self._by_cmd_key = defaultdict(list)

    def record_failure(self, tool_name, category, cmd="", error_text="", model="", turn=0):
        cat = str(category or "Other").strip() or "Other"
        if cat in IGNORED_FAILURE_CATEGORIES:
            return
        tool_norm = str(tool_name or "unknown").strip().lower() or "unknown"
        cmd_pattern = normalize_command_pattern(tool_norm, cmd)
        reason_sig = sanitize_error_reason(error_text, max_len=120)
        sig = (tool_norm, cat, cmd_pattern, reason_sig)
        entry = self._entries.get(sig)
        if entry is None:
            entry = {"count": 0, "recovered_count": 0, "models": Counter(), "pending_turns": []}
            self._entries[sig] = entry
            self._by_cmd_key[(tool_norm, cmd_pattern)].append(sig)
        entry["count"] += 1
        entry["pending_turns"].append(safe_int(turn, 0))
        mdl = str(model or "").strip()[:60]
        if mdl:
            entry["models"][mdl] += 1

    def record_success(self, tool_name, cmd="", turn=0):
        tool_norm = str(tool_name or "unknown").strip().lower() or "unknown"
        cmd_pattern = normalize_command_pattern(tool_norm, cmd)
        for sig in self._by_cmd_key.get((tool_norm, cmd_pattern)) or ():
            entry = self._entries.get(sig)
            if entry and entry["pending_turns"]:
                entry["recovered_count"] += len(entry["pending_turns"])
                entry["pending_turns"].clear()

    def to_meta(self, max_items=8):
        rows = [
            {
                "tool": t, "category": cat, "command": cmd, "reason": rsn, "count": e["count"],
                "recovered": min(e["count"], e["recovered_count"]), "models": dict(sorted(e["models"].items())),
            }
            for (t, cat, cmd, rsn), e in self._entries.items()
        ]
        rows.sort(key=lambda r: (-r["count"], r["category"], r["command"], r["reason"], r["tool"]))
        return rows[:max_items]


def _add_rollup(store, sig, count, recovered, sid, harness, models):
    acc = store.setdefault(sig, {"count": 0, "recovered": 0, "sessions": set(), "harnesses": Counter(), "models": Counter()})
    acc["count"] += count
    acc["recovered"] += min(count, recovered)
    if sid:
        acc["sessions"].add(sid)
    if harness:
        acc["harnesses"][harness] += count
    for mdl, m_cnt in models.items():
        if mdl and m_cnt > 0:
            acc["models"][mdl] += m_cnt


def _finalize_rollup_list(store, limit):
    rows = [
        {
            "tool": tool, "category": cat, "command": cmd, "reason": reason,
            "count": acc["count"], "recovered": min(acc["count"], acc["recovered"]),
            "sessions": len(acc["sessions"]), "sample_sessions": [s[:12] for s in sorted(acc["sessions"])[:3]],
            "harnesses": dict(sorted(acc["harnesses"].items())), "models": dict(sorted(acc["models"].items())),
        }
        for (tool, cat, cmd, reason), acc in store.items()
    ]
    rows.sort(key=lambda r: (-r["count"], -r["sessions"], r["category"], r["command"], r["reason"], r["tool"]))
    return rows[:limit]


def _allocate_proportional(weights, total):
    """Allocate integer `total` across positive `weights` via deterministic largest-remainder."""
    items = [(k, int(w)) for k, w in sorted(weights.items()) if int(w) > 0]
    w_sum = sum(w for _, w in items)
    if not items or w_sum <= 0 or total <= 0:
        return {k: 0 for k, _ in items}
    alloc, rems = {}, []
    for k, w in items:
        q, r = divmod(total * w, w_sum)
        alloc[k] = q
        rems.append((-r, k))
    rems.sort()
    for _, k in rems[: total - sum(alloc.values())]:
        alloc[k] += 1
    return alloc


def rollup_failure_evidence(metas, top_global=12, top_per_group=5):
    """Roll per-session failure_evidence up globally, by harness|shape|model, and by skill."""
    global_store, by_shape_model, by_skill = {}, defaultdict(dict), defaultdict(dict)
    for meta in metas or []:
        ev_list = meta.get("failure_evidence") if isinstance(meta, dict) else None
        if not isinstance(ev_list, list) or not ev_list:
            continue
        harness = str(meta.get("harness") or "unknown").strip().lower() or "unknown"
        shape = str(meta.get("task_shape") or "unknown").strip() or "unknown"
        fallback_mdl = str(meta.get("primary_model") or "").strip()[:60] or "unknown"
        raw_sid = str(meta.get("id") or "").strip()
        skills = sorted({canon_skill(s) for s in (meta.get("skill_loads") or []) if canon_skill(s)})

        for ev in ev_list:
            if not isinstance(ev, dict):
                continue
            cat = str(ev.get("category") or "Other").strip() or "Other"
            cnt = max(0, safe_int(ev.get("count"), 0))
            if cat in IGNORED_FAILURE_CATEGORIES or cnt <= 0:
                continue
            rec = min(cnt, max(0, safe_int(ev.get("recovered"), 0)))
            tool = str(ev.get("tool") or "unknown").strip().lower() or "unknown"
            cmd = str(ev.get("command") or tool).strip() or tool
            sig = (tool, cat, cmd, sanitize_error_reason(str(ev.get("reason") or "").strip()))

            clean_models = Counter()
            for m, v in (ev.get("models") if isinstance(ev.get("models"), dict) else {}).items():
                mk, mv = str(m or "").strip()[:60], safe_int(v, 0)
                if mk and mv > 0:
                    clean_models[mk] += mv
            m_total = sum(clean_models.values())
            if m_total == 0:
                eff_models = {fallback_mdl: cnt}
            elif m_total > cnt:
                eff_models = {k: v for k, v in _allocate_proportional(clean_models, cnt).items() if v > 0}
            else:
                if m_total < cnt:
                    clean_models[fallback_mdl] += cnt - m_total
                eff_models = dict(clean_models)

            _add_rollup(global_store, sig, cnt, rec, raw_sid, harness, eff_models)
            rec_alloc = _allocate_proportional(eff_models, rec)
            for mdl, m_cnt in sorted(eff_models.items()):
                _add_rollup(by_shape_model[f"{harness}|{shape}|{mdl}"], sig, m_cnt, rec_alloc[mdl], raw_sid, harness, {mdl: m_cnt})
            for sk in skills:
                _add_rollup(by_skill[sk], sig, cnt, rec, raw_sid, harness, eff_models)

    return {
        "top": _finalize_rollup_list(global_store, top_global),
        "by_shape_model": {k: _finalize_rollup_list(s, top_per_group) for k, s in sorted(by_shape_model.items())},
        "by_skill": {k: _finalize_rollup_list(s, top_per_group) for k, s in sorted(by_skill.items())},
        "by_skill_totals": {
            k: {
                "total": sum(acc["count"] for (_, cat, _, _), acc in s.items() if cat != "File Not Found"),
                "recovered_edit": sum(min(acc["count"], acc["recovered"]) for (_, cat, _, _), acc in s.items() if cat == "Edit Failed"),
            } for k, s in sorted(by_skill.items())
        },
    }


def _unquote_yaml_scalar(val):
    s = val.strip()
    qm = _YAML_CLOSED_Q_RE.match(s)
    if qm:
        s = qm.group(1)
    if len(s) >= 2 and s[0] == '"' and s[-1] == '"':
        return re.sub(r"\\(.)", lambda m: _YAML_DQ_ESC_MAP.get(m.group(1), m.group(0)), s[1:-1])
    if len(s) >= 2 and s[0] == "'" and s[-1] == "'":
        return s[1:-1].replace("''", "'")
    return s


def _parse_yaml_frontmatter_fields(text):
    """Parse top-level scalar fields from leading --- ... --- YAML frontmatter (pure stdlib)."""
    lines = text.lstrip("\ufeff").replace("\r\n", "\n").replace("\r", "\n").split("\n")
    if not lines or lines[0].rstrip() != "---":
        return False, {}
    end_idx = next((idx for idx in range(1, len(lines)) if lines[idx].rstrip() in ("---", "...")), None)
    if end_idx is None:
        return False, {}
    fm_lines, fields, i = lines[1:end_idx], {}, 0
    while i < len(fm_lines):
        raw = fm_lines[i]
        m = _FM_KEY_RE.match(raw) if raw.strip() and not raw.strip().startswith("#") else None
        if not m:
            i += 1
            continue
        key, rest = m.group(1).strip().lower(), m.group(2).strip()
        bm = _FM_BLOCK_RE.match(rest)
        if bm:
            style, i, block = bm.group(1), i + 1, []
            while i < len(fm_lines) and (fm_lines[i].strip() == "" or fm_lines[i][0] in (" ", "\t")):
                block.append("" if fm_lines[i].strip() == "" else fm_lines[i])
                i += 1
            indent = min((len(ln) - len(ln.lstrip(" \t")) for ln in block if ln.strip()), default=0)
            dedented = [ln[indent:] if len(ln) >= indent else "" for ln in block]
            fields[key] = " ".join(ln.strip() for ln in dedented if ln.strip()) if style == ">" else "\n".join(dedented).strip()
            continue
        if rest and rest[0] in ('"', "'"):
            parts, i = [rest], i + 1
            while not _YAML_CLOSED_Q_RE.match(" ".join(parts)) and i < len(fm_lines):
                if fm_lines[i].strip() and fm_lines[i][0] not in (" ", "\t"):
                    break
                if fm_lines[i].strip():
                    parts.append(fm_lines[i].strip())
                i += 1
            fields[key] = _unquote_yaml_scalar(" ".join(parts))
        else:
            parts, i = ([rest] if rest and not rest.startswith("#") else []), i + 1
            while i < len(fm_lines) and (fm_lines[i].strip() == "" or fm_lines[i][0] in (" ", "\t")):
                s_ln = fm_lines[i].strip()
                if s_ln and (not s_ln.startswith("#") or (parts and parts[0][0] in ('"', "'"))):
                    parts.append(s_ln)
                i += 1
            if parts and parts[0][0] in ('"', "'"):
                fields[key] = _unquote_yaml_scalar(" ".join(parts))
            else:
                fields[key] = " ".join(p for p in (_YAML_COMMENT_RE.sub("", x).strip() for x in parts) if p)
    return True, fields


def parse_skill_frontmatter(md_path):
    """Safely parse SKILL.md YAML frontmatter (capped at 16 KB) and score trigger quality."""
    empty = {
        "name": "", "description": "", "description_words": 0, "description_bytes": 0,
        "has_frontmatter": False, "has_trigger_cues": False, "frontmatter_quality": "missing",
    }
    try:
        with open(md_path, encoding="utf-8", errors="replace") as fh:
            raw = fh.read(16384)
    except OSError:
        return empty
    has_fm, fields = _parse_yaml_frontmatter_fields(raw)
    if not has_fm:
        return empty
    desc_full = re.sub(r"\s+", " ", str(fields.get("description") or "")).strip()
    desc_words = len(desc_full.split()) if desc_full else 0
    has_cues = bool(_TRIGGER_CUE_RE.search(desc_full)) if desc_full else False
    quality = "missing" if not desc_full else ("strong" if (desc_words >= 8 and has_cues) else "weak")
    return {
        "name": truncate_text(fields.get("name") or "", 80),
        "description": truncate_text(desc_full, 300),
        "description_words": desc_words,
        "description_bytes": len(desc_full.encode("utf-8")) if desc_full else 0,
        "has_frontmatter": True,
        "has_trigger_cues": has_cues,
        "frontmatter_quality": quality,
    }


def _collect_hook_demands(hook_health):
    """Map canonical_skill -> {hook_name: demanded_block_count} from hook_health."""
    guards = defaultdict(dict)
    if not isinstance(hook_health, dict):
        return guards

    def _add(hname, raw_sk, cnt):
        sk = canon_skill(raw_sk)
        n = max(0, safe_int(cnt, 0))
        if hname and sk and n > 0:
            guards[sk][hname] = max(guards[sk].get(hname, 0), n)

    seen_hooks = set()
    for row in hook_health.get("hooks") or []:
        if not isinstance(row, dict):
            continue
        hname = str(row.get("hook") or "").strip()
        why = row.get("why") if isinstance(row.get("why"), dict) else {}
        demands = why.get("demands") if isinstance(why.get("demands"), dict) else {}
        if hname and demands:
            seen_hooks.add(hname)
        for raw_sk, cnt in demands.items():
            _add(hname, raw_sk, cnt)
    for ex in hook_health.get("explanations") or []:
        if not isinstance(ex, dict):
            continue
        hname = str(ex.get("hook") or "").strip()
        demands = ex.get("demands") if isinstance(ex.get("demands"), dict) else None
        if demands:
            for raw_sk, cnt in demands.items():
                _add(hname, raw_sk, cnt)
            continue
        if hname and hname in seen_hooks:
            continue
        m = _MOST_DEMANDED_RE.search(str(ex.get("because") or ""))
        if m:
            for dm in _DEMAND_ITEM_RE.finditer(m.group(1)):
                _add(hname, dm.group(1), dm.group(2).replace(",", ""))
    return guards


def load_skill_inventory(kit_root=None, skills_dirs=None, repo_paths=None, hook_health=None, collisions_out=None):
    """Discover SKILL.md files in canonical order and enrich with frontmatter, provenance, collisions, and guard-hook info."""
    raw_roots = skills_dirs or [d for d in (os.environ.get("DEBRIEF_SKILLS_DIRS") or "").split(os.pathsep) if d.strip()]
    roots = [os.path.expanduser(str(d)) for d in raw_roots if str(d).strip()] or default_skill_dirs(repo_paths=repo_paths, kit_root=kit_root)
    skill_guards, inv = _collect_hook_demands(hook_health), {}
    first_paths, seen_real = {}, {}
    repo_ids_by_sk = {}

    def _record(sk, md_path):
        if not sk:
            return
        real_md = os.path.realpath(md_path)
        if sk in inv:
            if real_md in seen_real.get(sk, ()):
                return
            seen_real.setdefault(sk, set()).add(real_md)
            if isinstance(collisions_out, dict):
                collisions_out.setdefault(sk, [first_paths[sk]]).append(md_path)
            shadow_loc = classify_skill_path(md_path, repo_paths=repo_paths)
            colls = inv[sk].setdefault("collisions", [])
            colls.append({
                "scope": shadow_loc.get("scope"),
                "label": shadow_loc.get("label"),
                "path": shadow_loc.get("path"),
                "repo": shadow_loc.get("project"),
            })
            rmap = repo_ids_by_sk.setdefault(sk, {})
            if shadow_loc.get("scope") == "project":
                sp = str(shadow_loc.get("project") or "").strip()
                srid = str(shadow_loc.get("repo_id") or sp).strip()
                if srid and srid not in rmap:
                    rmap[srid] = (sp, str(shadow_loc.get("repo_display") or sp or srid).strip())
            if len(rmap) >= 2:
                short_counts = Counter(p.lower() for p, _ in rmap.values() if p)
                inv[sk]["cross_repo_collision"] = True
                inv[sk]["collision_repos"] = sorted({
                    disp if (not p or short_counts[p.lower()] > 1) else p
                    for p, disp in rmap.values()
                })
            return
        try:
            sz = os.path.getsize(md_path)
        except OSError:
            return
        fm = parse_skill_frontmatter(md_path)
        loc = classify_skill_path(md_path, repo_paths=repo_paths)
        guards = skill_guards.get(sk) or {}
        guard_hooks = sorted(h for h in guards if h)
        first_paths[sk] = md_path
        seen_real[sk] = {real_md}
        if loc.get("scope") == "project":
            lp = str(loc.get("project") or "").strip()
            lrid = str(loc.get("repo_id") or lp).strip()
            if lrid:
                repo_ids_by_sk[sk] = {lrid: (lp, str(loc.get("repo_display") or lp or lrid).strip())}
        entry = {
            "bytes": sz, "has_frontmatter": fm["has_frontmatter"], "description": fm["description"],
            "description_words": fm["description_words"], "has_trigger_cues": fm["has_trigger_cues"],
            "frontmatter_quality": fm["frontmatter_quality"], "has_guard_hook": bool(guard_hooks),
            "guard_hooks": guard_hooks, "hook_demand_blocks": sum(guards.values()),
            "scope": loc.get("scope"), "location": loc.get("label"), "location_path": loc.get("path"),
        }
        if loc.get("project"):
            entry["repo"] = loc["project"]
        inv[sk] = entry

    def _listdir(path):
        try:
            return sorted(os.listdir(path))
        except OSError:
            return ()

    for sroot in roots:
        if not os.path.isdir(sroot):
            continue
        nested_dirs = []
        for entry in _listdir(sroot):
            edir = os.path.join(sroot, entry)
            if not os.path.isdir(edir):
                continue
            direct_md = os.path.join(edir, "SKILL.md")
            if os.path.isfile(direct_md):
                _record(canon_skill(entry), direct_md)
            else:
                nested_dirs.append(edir)
        for edir in nested_dirs:
            for sname in _listdir(edir):
                md = os.path.join(edir, sname, "SKILL.md")
                if os.path.isfile(md):
                    _record(canon_skill(sname), md)
    return dict(sorted(inv.items()))
