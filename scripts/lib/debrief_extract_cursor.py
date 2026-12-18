#!/usr/bin/env python3
"""Cursor Agent JSONL transcript extractor (Stage 1 rich meta + Stage 2 digest).

Mines ~/.cursor/projects/**/agent-transcripts/*.jsonl (or CURSOR_PROJECTS_DIR)
while strictly rejecting legacy state.vscdb SQLite files and foreign JSONL.
"""
import json
import os
import re
from collections import Counter, defaultdict
from pathlib import Path

from debrief_common import (
    META_SCHEMA_VERSION, canon_skill, canonical_token_fields, categorize_error,
    epoch_to_iso, epoch_to_utc_hour, finalize_interjection_by_skill, lang_from_path,
    load_json_lines, record_interjection, safe_int, session_models_from_tokens_by_model,
    skill_from_read_path, skills_from_read_command, truncate_text, ts_to_epoch,
)
from debrief_evidence import FailureEvidenceTracker
from debrief_flow import FlowTracker
from debrief_hook_causes import command_families
from debrief_hook_health import HookTracker
from debrief_routing import ModelTurnTracker, clean_model_name, finalize_routing_meta

_CURSOR_ROLES = frozenset({"user", "assistant", "system", "tool"})
_AMBIGUOUS_TYPES = frozenset({"user", "assistant", "system", "message"})
_FOREIGN_TYPES = frozenset({
    "progress", "file-history-snapshot", "queue-operation", "summary",
    "session_meta", "turn_context", "response_item", "token_usage_record", "event_msg",
    "USER_INPUT", "PLANNER_RESPONSE", "GENERIC", "CHECKPOINT",
    "session", "model_change", "thinking_level_change", "branch_summary", "context_edit", "compaction", "usage",
})
_FOREIGN_KEYS = frozenset({
    "record_type", "payload_type", "parentUuid", "isSidechain", "uuid", "sessionId", "parentId",
})
_IGNORED_FILENAMES = frozenset({"journal.jsonl", "session.jsonl", "transcript.jsonl", "transcript_full.jsonl", "history.jsonl"})
_READ_TOOLS = frozenset({"read", "read_file", "view_file", "readfile"})
_WRITE_TOOLS = frozenset({
    "write", "write_file", "edit", "edit_file", "strreplace", "str_replace", "search_replace",
    "edit_notebook", "apply_patch", "delete", "delete_file", "multiedit", "multi_edit",
})
_SHELL_TOOLS = frozenset({"shell", "bash", "run_terminal_cmd", "run_command", "terminal", "exec", "exec_command"})
_SUBAGENT_TOOLS = frozenset({"task", "agent", "subagent", "launch_subagent", "run_subagent"})
_PATH_KEYS = ("path", "file_path", "filePath", "target_file", "targetFile", "relative_workspace_path", "Path", "AbsolutePath")
_USER_QUERY_RE = re.compile(r"<user_query>\s*(.*?)\s*</user_query>", re.DOTALL)
_EMBEDDED_TS_RE = re.compile(r"<timestamp>\s*([^<]+?)\s*</timestamp>", re.IGNORECASE)
_GIT_COMMIT_RE = re.compile(r"\bgit\s+commit\b")
_GIT_PUSH_RE = re.compile(r"\bgit\s+push\b")


def default_roots():
    override = (os.environ.get("CURSOR_PROJECTS_DIR") or "").strip()
    if override:
        return [os.path.abspath(os.path.expanduser(override))]
    return [str(Path.home() / ".cursor" / "projects")]


def session_id_from_path(path):
    base = os.path.basename(path)
    return base[:-len(".jsonl")] if base.endswith(".jsonl") else base


def _parent_from_path(path):
    parts = os.path.normpath(path).split(os.sep)
    if len(parts) >= 3 and parts[-2] == "subagents":
        return parts[-3]
    return None


def _project_from_path(path):
    parts = os.path.normpath(path).split(os.sep)
    if "agent-transcripts" in parts:
        idx = parts.index("agent-transcripts")
        if idx >= 1 and parts[idx - 1]:
            return parts[idx - 1]
    if len(parts) >= 4 and parts[-2] == "subagents":
        return parts[-4]
    return os.path.basename(os.path.dirname(path))


def _looks_like_cursor(path):
    """Strict format guard: accept Cursor JSONL transcripts; reject SQLite/foreign JSONL."""
    if not isinstance(path, str) or not path.endswith(".jsonl"):
        return False
    try:
        with open(path, "rb") as fh:
            head = fh.read(64)
        if not head or head.startswith(b"SQLite format 3") or b"\x00" in head:
            return False
    except OSError:
        return False
    try:
        handle = open(path, encoding="utf-8", errors="replace")
    except OSError:
        return False
    matched = False
    with handle:
        seen = 0
        for line in handle:
            line = line.strip()
            if not line:
                continue
            seen += 1
            try:
                rec = json.loads(line)
            except ValueError:
                if seen >= 8:
                    break
                continue
            if not isinstance(rec, dict):
                if seen >= 8:
                    break
                continue
            if any(k in rec for k in _FOREIGN_KEYS):
                return False
            rtype = rec.get("type")
            if isinstance(rtype, str) and rtype in _FOREIGN_TYPES:
                return False
            role = rec.get("role")
            has_role = isinstance(role, str) and role.lower() in _CURSOR_ROLES
            msg = rec.get("message")
            has_msg = isinstance(msg, dict) and ("content" in msg or "tool_calls" in msg)
            has_top = "content" in rec or "tool_calls" in rec or "text" in rec
            if isinstance(rtype, str) and rtype in _AMBIGUOUS_TYPES:
                if has_role and (has_msg or has_top):
                    matched = True
                else:
                    return False
            elif has_role and (has_msg or has_top):
                matched = True
            if seen >= 8:
                break
    return matched


def discover(roots, since_epoch, sniff_cache=None):
    """Yield (path, mtime) for Cursor agent-transcript *.jsonl newer than since_epoch."""
    out = []
    for root in roots:
        if not os.path.isdir(root):
            continue
        for dp, _, fns in os.walk(root):
            for fn in fns:
                if not fn.endswith(".jsonl") or fn.startswith("rollout-") or fn in _IGNORED_FILENAMES:
                    continue
                p = os.path.join(dp, fn)
                try:
                    st = os.stat(p)
                except OSError:
                    continue
                mt = st.st_mtime
                if since_epoch and mt < since_epoch:
                    continue
                cached = sniff_cache.get("cursor", p, mt, st.st_size) if sniff_cache is not None else None
                if cached is not None:
                    is_ok = cached[0]
                else:
                    is_ok = _looks_like_cursor(p)
                    if sniff_cache is not None:
                        sniff_cache.put("cursor", p, mt, st.st_size, session_id_from_path(p), is_ok)
                if not is_ok:
                    continue
                out.append((p, mt))
    out.sort(key=lambda x: x[1], reverse=True)
    return out


def _block_text(content):
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        parts = []
        for b in content:
            if isinstance(b, dict) and isinstance(b.get("text"), str):
                parts.append(b["text"])
            elif isinstance(b, str):
                parts.append(b)
        return " ".join(parts)
    return ""


def _parse_input(raw):
    if isinstance(raw, dict):
        return raw
    if isinstance(raw, str) and raw.strip():
        try:
            parsed = json.loads(raw)
            return parsed if isinstance(parsed, dict) else {}
        except ValueError:
            return {}
    return {}


def _extract_path(inp):
    for k in _PATH_KEYS:
        val = inp.get(k)
        if isinstance(val, str) and val.strip():
            return val.strip()
    return ""


def _first_present(d, *keys):
    for k in keys:
        if k in d and d[k] is not None:
            return d[k]
    return 0


def _usage_tuple(usage):
    """Return disjoint (fresh_in, out, cache_read, cache_write) for OpenAI or Anthropic usage."""
    if not isinstance(usage, dict):
        return 0, 0, 0, 0
    out_tok = max(0, safe_int(_first_present(usage, "output_tokens", "completion_tokens", "outputTokens"), 0))
    pt_details = usage.get("prompt_tokens_details") if isinstance(usage.get("prompt_tokens_details"), dict) else {}
    in_details = usage.get("input_tokens_details") if isinstance(usage.get("input_tokens_details"), dict) else {}

    has_input_tokens = any(k in usage and usage[k] is not None for k in ("input_tokens", "inputTokens"))
    has_prompt_tokens = any(k in usage and usage[k] is not None for k in ("prompt_tokens", "promptTokens"))
    has_anthropic_cache_key = any(
        k in usage and usage[k] is not None
        for k in ("cache_read_input_tokens", "cache_creation_input_tokens", "cacheReadTokens", "cacheWriteTokens")
    )
    has_openai_cache = (
        ("cached_tokens" in usage and usage["cached_tokens"] is not None)
        or ("cached_input_tokens" in usage and usage["cached_input_tokens"] is not None)
        or ("cached_tokens" in pt_details and pt_details["cached_tokens"] is not None)
        or ("cached_tokens" in in_details and in_details["cached_tokens"] is not None)
    )

    ant_cr = max(0, safe_int(_first_present(usage, "cache_read_input_tokens", "cacheReadTokens"), 0))
    ant_cw = max(0, safe_int(_first_present(usage, "cache_creation_input_tokens", "cacheWriteTokens"), 0))
    oai_cr_raw = _first_present(usage, "cached_tokens", "cached_input_tokens")
    if not oai_cr_raw:
        oai_cr_raw = _first_present(pt_details, "cached_tokens") or _first_present(in_details, "cached_tokens")
    oai_cr = max(0, safe_int(oai_cr_raw, 0))

    if has_input_tokens and not has_prompt_tokens and (
        ant_cr > 0 or ant_cw > 0 or (has_anthropic_cache_key and not has_openai_cache)
    ):
        fresh = max(0, safe_int(_first_present(usage, "input_tokens", "inputTokens"), 0))
        return fresh, out_tok, ant_cr, ant_cw

    raw_in = max(0, safe_int(_first_present(usage, "prompt_tokens", "promptTokens", "input_tokens", "inputTokens"), 0))
    cr = oai_cr or ant_cr
    cw = ant_cw
    fresh = max(0, raw_in - cr - cw)
    return fresh, out_tok, cr, cw


def _iter_tool_uses(content, tool_calls):
    if isinstance(content, list):
        for blk in content:
            if not isinstance(blk, dict):
                continue
            if blk.get("type") in ("tool_use", "toolCall") and blk.get("name"):
                uid = str(blk.get("id") or "")
                inp = _parse_input(blk.get("input") if "input" in blk else blk.get("arguments"))
                yield uid, str(blk["name"]), inp
    if isinstance(tool_calls, list):
        for tc in tool_calls:
            if not isinstance(tc, dict):
                continue
            fn = tc.get("function") if isinstance(tc.get("function"), dict) else {}
            name = tc.get("name") or fn.get("name")
            if not name:
                continue
            uid = str(tc.get("id") or "")
            raw_args = fn.get("arguments") if "arguments" in fn else (
                tc.get("input") if "input" in tc else tc.get("arguments")
            )
            yield uid, str(name), _parse_input(raw_args)


def _extract_embedded_epoch(content):
    txt = _block_text(content)
    if not txt or "<timestamp" not in txt.lower():
        return None
    for m in _EMBEDDED_TS_RE.finditer(txt):
        raw = m.group(1).strip()
        ep = ts_to_epoch(raw)
        if ep is None:
            try:
                ep = ts_to_epoch(float(raw))
            except ValueError:
                ep = None
        if ep is not None:
            return ep
    return None


def _extract_user_prompt_full(text):
    m = _USER_QUERY_RE.search(text)
    if m:
        text = m.group(1)
    text = _EMBEDDED_TS_RE.sub(" ", text)
    return re.sub(r"\s+", " ", str(text or "")).strip()


def _clean_user_prompt(text):
    return truncate_text(_extract_user_prompt_full(text), 260)


def extract_session(path, mtime=0.0):
    """Return (meta_dict, digest_dict) for one Cursor JSONL transcript."""
    sess_id = session_id_from_path(path)
    parent_id = _parent_from_path(path)
    project = ""
    branch = ""
    prompts = assistants = subagents = 0
    tools, errors, error_cats, languages = Counter(), Counter(), Counter(), Counter()
    subagent_roles, msg_hours = Counter(), Counter()
    interjection_reasons = Counter()
    interjection_by_skill = defaultdict(lambda: defaultdict(float))
    skill_loads, skill_first_turn = set(), {}
    gaps, user_prompts, assistant_tail = [], [], []
    subagent_runs, error_samples, touched_files = [], [], []
    touched_seen, edited_files = set(), set()
    use_id_to_tool, call_triggers, use_id_to_cmd, use_id_to_model = {}, {}, {}, {}
    hooks = HookTracker(tracks_skill_loads=True)
    model_tracker = ModelTurnTracker()
    evidence_tracker = FailureEvidenceTracker()
    flow_tracker = FlowTracker()
    first_ep = last_ep = last_assistant_ep = None
    git_commits = git_pushes = 0
    tokens = [0, 0, 0, 0]  # [fresh_in, out, cache_read, cache_write]
    post_tokens = defaultdict(lambda: [0.0, 0.0, 0.0, 0.0])
    post_err = defaultdict(float)
    seen_mids, counted_mids, flushed_usage = set(), set(), {}
    seen_any_model = False
    pending_msg = None

    def _flush_pending():
        nonlocal pending_msg
        if pending_msg is None:
            return
        mid, mdl = pending_msg["mid"], pending_msg["mdl"]
        f, out_t, cr, cw = pending_msg["fresh"], pending_msg["out"], pending_msg["cr"], pending_msg["cw"]
        turn_counted = pending_msg["turn_counted"]
        pending_msg = None
        if not turn_counted and (clean_model_name(mdl) or (not mdl and seen_any_model)):
            model_tracker.record_turn(mdl, count_turn=True)
            if mid:
                counted_mids.add(mid)
        if mid:
            pf, po, pcr, pcw = flushed_usage.get(mid, (0, 0, 0, 0))
            df, do, dcr, dcw = max(0, f - pf), max(0, out_t - po), max(0, cr - pcr), max(0, cw - pcw)
            flushed_usage[mid] = (max(f, pf), max(out_t, po), max(cr, pcr), max(cw, pcw))
        else:
            df, do, dcr, dcw = f, out_t, cr, cw
        turn_in = df + dcr + dcw
        if not (turn_in or do):
            return
        tokens[0] += df
        tokens[1] += do
        tokens[2] += dcr
        tokens[3] += dcw
        model_tracker.record_turn(mdl, inp=turn_in, out=do, cache_read=dcr, cache_write=dcw, count_turn=False)
        if skill_loads:
            share = 1.0 / float(len(skill_loads))
            for sk in skill_loads:
                for idx, val in enumerate((turn_in, do, dcr, dcw)):
                    post_tokens[sk][idx] += val * share

    def _record_tool_result(tuid, tname, is_err, etxt, ep):
        hooks.call_result(tuid, not is_err)
        tcmd = use_id_to_cmd.get(tuid, "")
        if not is_err:
            hooks.tool_ran()
            model_tracker.note_command_ok(tuid)
            evidence_tracker.record_success(tname, cmd=tcmd, turn=assistants)
            flow_tracker.record_tool_result(tuid, ok=True, epoch=ep)
            return
        if hooks.tool_error(
            etxt, tool=tname, ep=ep, turn=assistants or None,
            trigger=call_triggers.get(tuid, tname),
        ):
            flow_tracker.record_tool_result(tuid, ok=False, guard_blocked=True, epoch=ep)
            return
        hooks.tool_ran()
        errors[tname] += 1
        model_tracker.note_error()
        model_tracker.note_command_error(tuid)
        flow_tracker.record_tool_result(tuid, ok=False, epoch=ep)
        if skill_loads:
            share = 1.0 / float(len(skill_loads))
            for sk in skill_loads:
                post_err[sk] += share
        cat = categorize_error(tname, etxt)
        error_cats[cat] += 1
        evidence_tracker.record_failure(
            tname, cat, cmd=tcmd, error_text=etxt,
            model=use_id_to_model.get(tuid) or model_tracker.active_model(),
            turn=assistants,
        )
        if len(error_samples) < 8:
            error_samples.append(f"{tname}: {truncate_text(etxt, 140)}")

    for rec in load_json_lines(path):
        msg = rec.get("message") if isinstance(rec.get("message"), dict) else {}
        role = str(rec.get("role") or msg.get("role") or "").strip().lower()
        content = msg.get("content") if "content" in msg else (rec.get("content") if "content" in rec else rec.get("text"))
        ep = ts_to_epoch(
            rec.get("timestamp") or rec.get("createdAt") or rec.get("created_at") or msg.get("timestamp")
        )
        if ep is None:
            ep = _extract_embedded_epoch(content)
        if ep is not None:
            first_ep = ep if first_ep is None else min(first_ep, ep)
            last_ep = ep if last_ep is None else max(last_ep, ep)

        for key in ("cwd", "workspace", "workspacePath", "project"):
            val = rec.get(key)
            if isinstance(val, str) and val.strip() and not project:
                project = val.strip()[:240]
        for key in ("gitBranch", "branch"):
            gb = rec.get(key)
            if isinstance(gb, str) and gb.strip():
                gb_s = gb.strip()[:120]
                if not branch or (branch == "HEAD" and gb_s != "HEAD"):
                    branch = gb_s
        for key in ("parent_session", "parentSessionId"):
            ps = rec.get(key)
            if isinstance(ps, str) and ps.strip() and not parent_id:
                parent_id = ps.strip()[:120]
        if rec.get("compacted") is True or rec.get("isCompaction") is True or rec.get("subtype") == "compact_boundary":
            hooks.note_compaction()

        if role == "assistant":
            raw_mid = msg.get("id") if (isinstance(msg.get("id"), str) and msg.get("id").strip()) else rec.get("requestId")
            mid = raw_mid.strip() if isinstance(raw_mid, str) else ""
            if pending_msg is not None and (not mid or mid != pending_msg["mid"]):
                _flush_pending()
            is_new_turn = not mid or mid not in seen_mids
            if is_new_turn:
                assistants += 1
                flow_tracker.note_turn(assistants)
                if mid:
                    seen_mids.add(mid)
            if ep is not None:
                last_assistant_ep = ep
            mdl = msg.get("model") or rec.get("model") or ""
            mdl_s = mdl.strip() if isinstance(mdl, str) else ""
            cleaned_mdl = clean_model_name(mdl_s)
            usage = msg.get("usage") if isinstance(msg.get("usage"), dict) else (
                rec.get("usage") if isinstance(rec.get("usage"), dict) else {}
            )
            fresh_tok, out_tok, cr_tok, cw_tok = _usage_tuple(usage)
            if pending_msg is not None and mid and pending_msg["mid"] == mid:
                if not clean_model_name(pending_msg["mdl"]) and cleaned_mdl:
                    pending_msg["mdl"] = cleaned_mdl
                    seen_any_model = True
                    if not pending_msg["turn_counted"]:
                        model_tracker.record_turn(cleaned_mdl, count_turn=True)
                        pending_msg["turn_counted"] = True
                        counted_mids.add(mid)
                    else:
                        model_tracker.set_model(cleaned_mdl)
                pending_msg["fresh"] = max(pending_msg["fresh"], fresh_tok)
                pending_msg["out"] = max(pending_msg["out"], out_tok)
                pending_msg["cr"] = max(pending_msg["cr"], cr_tok)
                pending_msg["cw"] = max(pending_msg["cw"], cw_tok)
            else:
                turn_counted = bool(mid and mid in counted_mids)
                if not turn_counted and cleaned_mdl:
                    model_tracker.record_turn(cleaned_mdl, count_turn=True)
                    seen_any_model = True
                    turn_counted = True
                    if mid:
                        counted_mids.add(mid)
                pending_msg = {
                    "mid": mid, "mdl": cleaned_mdl or mdl_s,
                    "fresh": fresh_tok, "out": out_tok, "cr": cr_tok, "cw": cw_tok,
                    "turn_counted": turn_counted,
                }

            for uid, tname, inp in _iter_tool_uses(content, msg.get("tool_calls") or rec.get("tool_calls")):
                tools[tname] += 1
                if uid:
                    use_id_to_tool[uid] = tname
                    use_id_to_model[uid] = cleaned_mdl or model_tracker.active_model()
                tl = tname.strip().lower()
                if tl in _READ_TOOLS or tl in _WRITE_TOOLS:
                    fp = _extract_path(inp)
                    if fp:
                        if tl in _WRITE_TOOLS:
                            edited_files.add(fp)
                            flow_tracker.record_edit_attempt(uid, fp, tool_name=tl, turn=assistants, epoch=ep)
                        sk = skill_from_read_path(tl, fp, read_tools=_READ_TOOLS)
                        if sk:
                            hooks.skill_attempt(uid, sk)
                            skill_loads.add(sk)
                            skill_first_turn.setdefault(sk, assistants)
                        lang = lang_from_path(fp)
                        if lang:
                            languages[lang] += 1
                        if fp not in touched_seen and len(touched_files) < 15:
                            touched_seen.add(fp)
                            touched_files.append(fp[-120:])
                elif tl in _SHELL_TOOLS:
                    cmd = str(inp.get("command") or inp.get("cmd") or inp.get("command_line") or inp.get("CommandLine") or "")
                    if cmd:
                        model_tracker.record_command(cmd, tool_use_id=uid, epoch=ep)
                        flow_tracker.record_shell_command(uid, cmd, turn=assistants, epoch=ep)
                        if uid:
                            call_triggers[uid] = command_families(cmd) or tname
                            use_id_to_cmd[uid] = cmd
                        for sk in skills_from_read_command(cmd):
                            hooks.skill_attempt(uid, sk)
                            skill_loads.add(sk)
                            skill_first_turn.setdefault(sk, assistants)
                        if _GIT_COMMIT_RE.search(cmd):
                            git_commits += 1
                        if _GIT_PUSH_RE.search(cmd):
                            git_pushes += 1
                elif tl in _SUBAGENT_TOOLS:
                    subagents += 1
                    srole = str(
                        inp.get("subagent_type") or inp.get("role") or inp.get("agent") or "subagent"
                    )[:80]
                    subagent_roles[srole] += 1
                    if len(subagent_runs) < 10:
                        subagent_runs.append({
                            "role": srole,
                            "objective": truncate_text(
                                inp.get("description") or inp.get("prompt") or inp.get("task") or "", 160
                            ),
                        })
                elif tl in ("skill", "read_skill"):
                    sk = canon_skill(inp.get("skill") or inp.get("skill_name") or inp.get("name") or "")
                    if sk:
                        hooks.skill_attempt(uid, sk)
                        skill_loads.add(sk)
                        skill_first_turn.setdefault(sk, assistants)

            if not mid:
                _flush_pending()
            joined = truncate_text(_block_text(content), 280)
            if joined:
                assistant_tail.append(joined)
                if len(assistant_tail) > 3:
                    assistant_tail.pop(0)

        elif role == "user":
            _flush_pending()
            has_tool_result = False
            if isinstance(content, list):
                for blk in content:
                    if not isinstance(blk, dict) or blk.get("type") != "tool_result":
                        continue
                    has_tool_result = True
                    tuid = str(blk.get("tool_use_id") or blk.get("call_id") or "")
                    tname = use_id_to_tool.get(tuid, "unknown")
                    is_err = bool(blk.get("is_error") or blk.get("isError"))
                    etxt = _block_text(blk.get("content") or blk.get("output") or blk.get("error")) if is_err else ""
                    _record_tool_result(tuid, tname, is_err, etxt, ep)
            raw_u = _block_text(content) if not has_tool_result else ""
            full_u = _extract_user_prompt_full(raw_u) if raw_u else ""
            clean_u = truncate_text(full_u, 260) if full_u else ""
            if clean_u and not has_tool_result:
                prompts += 1
                flow_tracker.note_user_prompt()
                if prompts >= 2:
                    record_interjection(interjection_reasons, interjection_by_skill, full_u, skill_loads)
                hr = epoch_to_utc_hour(ep)
                if hr is not None:
                    msg_hours[str(hr)] += 1
                if last_assistant_ep is not None and ep is not None and ep > last_assistant_ep:
                    gaps.append(round(ep - last_assistant_ep, 2))
                    last_assistant_ep = None
                if len(user_prompts) < 8:
                    user_prompts.append(clean_u)

        elif role == "tool":
            _flush_pending()
            tuid = str(rec.get("tool_call_id") or msg.get("tool_call_id") or "")
            tname = str(rec.get("name") or msg.get("name") or use_id_to_tool.get(tuid, "unknown"))
            is_err = bool(
                rec.get("is_error") or rec.get("isError") or rec.get("error")
                or msg.get("is_error") or msg.get("isError") or msg.get("error")
            )
            etxt = _block_text(rec.get("error") or msg.get("error") or content) if is_err else ""
            _record_tool_result(tuid, tname, is_err, etxt, ep)

    _flush_pending()
    if not project:
        project = _project_from_path(path)
    error_cats.update(hooks.error_categories())
    error_samples = hooks.samples + error_samples
    dur_min = round((last_ep - first_ep) / 60.0, 2) if (first_ep and last_ep and last_ep >= first_ep) else 0.0
    turns_after_skill_load = {
        sk: max(1, assistants - first_t + 1)
        for sk, first_t in sorted(skill_first_turn.items())
    }
    routing_meta = finalize_routing_meta(
        model_tracker, tools=tools, errors=errors,
        edited_files=edited_files, prompts=user_prompts,
        interjection_reasons=interjection_reasons, subagents=subagents,
        error_categories=error_cats, base_branch=branch, base_commit="",
        assistant_turns=assistants,
    )
    meta = {
        "meta_version": META_SCHEMA_VERSION,
        "id": sess_id,
        "harness": "cursor",
        "source_path": path,
        "source_mtime": mtime,
        "project": project,
        "workspaces": [project] if project else [],
        "branch": branch,
        "commit": "",
        "first_ts": epoch_to_iso(first_ep),
        "last_ts": epoch_to_iso(last_ep),
        "first_epoch": first_ep,
        "last_epoch": last_ep,
        "duration_minutes": dur_min,
        "prompts": prompts,
        "assistant_messages": assistants,
        "tools": dict(tools),
        "tool_calls": sum(tools.values()),
        "errors": dict(errors),
        "error_categories": dict(error_cats),
        "languages": dict(languages),
        "skill_loads": sorted(skill_loads),
        "subagents": subagents,
        "subagent_roles": dict(subagent_roles),
        "session_models": session_models_from_tokens_by_model(routing_meta["tokens_by_model"]),
        "max_depth": 1 if (subagents or parent_id) else 0,
        "parent_session": parent_id,
        "child_sessions": [],
        "response_gaps": gaps,
        "message_hours": dict(msg_hours),
        "hook_blocks": dict(hooks.blocked),
        "hook_health": hooks.to_meta(),
        "git_commits": git_commits,
        "git_pushes": git_pushes,
        **canonical_token_fields(
            fresh=tokens[0],
            cache_read=tokens[2],
            cache_write=tokens[3],
            out=tokens[1],
        ),
        "turns_after_skill_load": turns_after_skill_load,
        "post_load_attribution": {
            sk: {
                "tokens_in": round(post_tokens[sk][0], 2),
                "tokens_out": round(post_tokens[sk][1], 2),
                "tokens_cache_read": round(post_tokens[sk][2], 2),
                "tokens_cache_write": round(post_tokens[sk][3], 2),
                "errors": round(post_err[sk], 2),
            }
            for sk in sorted(skill_loads)
        } if skill_loads else {},
        "interjection_reasons": dict(interjection_reasons),
        "interjection_reasons_by_skill": finalize_interjection_by_skill(interjection_by_skill),
        "failure_evidence": evidence_tracker.to_meta(),
        "flow": flow_tracker.to_meta(),
    }
    meta.update(routing_meta)
    digest = {
        "session_id": sess_id,
        "harness": "cursor",
        "source_mtime": mtime,
        "project": project,
        "branch": branch,
        "duration_minutes": dur_min,
        "prompts_count": prompts,
        "tool_calls": meta["tool_calls"],
        "top_tools": dict(tools.most_common(6)),
        "languages": dict(languages.most_common(6)),
        "skill_loads": meta["skill_loads"],
        "error_categories": dict(error_cats),
        "hook_health": hooks.totals(),
        "user_prompts": user_prompts[:6],
        "subagent_runs": subagent_runs[:8],
        "error_samples": error_samples[:8],
        "touched_files": touched_files[:12],
        "final_assistant_notes": assistant_tail[-2:],
    }
    return meta, digest
