#!/usr/bin/env python3
"""Antigravity (agy) transcript extractor (Stage 1 rich meta + Stage 2 digest)."""
import json
import os
import re
import sqlite3
import stat
import urllib.parse
from collections import Counter, defaultdict

from debrief_common import (
    META_SCHEMA_VERSION,
    canonical_token_fields,
    categorize_error,
    epoch_to_iso,
    epoch_to_utc_hour,
    finalize_interjection_by_skill,
    lang_from_path,
    load_json_lines,
    record_interjection,
    safe_int,
    session_models_from_tokens_by_model,
    skill_from_read_path,
    truncate_text,
    ts_to_epoch,
)
from debrief_evidence import FailureEvidenceTracker
from debrief_flow import FlowTracker
from debrief_hook_causes import command_families
from debrief_hook_health import HookTracker
from debrief_routing import ModelTurnTracker, finalize_routing_meta


def default_roots():
    return [
        os.path.expanduser("~/.gemini/antigravity-cli/brain"),
        os.path.expanduser("~/.gemini/antigravity/brain"),
        os.path.expanduser("~/.gemini/antigravity-ide/brain"),
    ]


def conversation_id(path):
    parts = os.path.normpath(path).split(os.sep)
    if ".system_generated" in parts:
        idx = parts.index(".system_generated")
        if idx >= 1 and parts[idx - 1]:
            return parts[idx - 1]
    parent = os.path.basename(os.path.dirname(path))
    return parent if parent and parent != "logs" else os.path.splitext(os.path.basename(path))[0]


def _probe_agy_transcript(path, by_id, since_epoch):
    """Stat one candidate transcript.jsonl; return True if a regular file exists at path."""
    try:
        st = os.stat(path)
    except OSError:
        return False
    if not stat.S_ISREG(st.st_mode):
        return False
    mt = float(st.st_mtime)
    if since_epoch and mt < since_epoch:
        return True
    cid = conversation_id(path)
    prev = by_id.get(cid)
    if prev is None or mt > prev[1]:
        by_id[cid] = (path, mt)
    return True


def _scan_agy_brain(brain_dir, by_id, since_epoch):
    """Fixed-depth scan of <brain_dir>/<cid>/.system_generated/logs/transcript.jsonl."""
    try:
        with os.scandir(brain_dir) as it:
            for entry in it:
                if entry.name.startswith("."):
                    continue
                try:
                    if not entry.is_dir():
                        continue
                except OSError:
                    continue
                _probe_agy_transcript(
                    os.path.join(entry.path, ".system_generated", "logs", "transcript.jsonl"),
                    by_id,
                    since_epoch,
                )
    except OSError:
        pass


def discover(roots, since_epoch):
    """Discover agy transcript.jsonl files via fixed-depth scandir + direct probes."""
    by_id = {}
    for root in roots:
        if not root or not os.path.isdir(root):
            continue
        norm = os.path.normpath(root)
        parts = norm.replace("\\", "/").split("/")
        if len(parts) >= 2 and parts[-2:] == [".system_generated", "logs"]:
            _probe_agy_transcript(os.path.join(root, "transcript.jsonl"), by_id, since_epoch)
            continue
        _probe_agy_transcript(
            os.path.join(root, ".system_generated", "logs", "transcript.jsonl"),
            by_id,
            since_epoch,
        )
        if os.path.basename(norm) == "brain":
            _scan_agy_brain(root, by_id, since_epoch)
            continue
        try:
            with os.scandir(root) as it:
                for entry in it:
                    name = entry.name
                    if name == ".system_generated":
                        continue
                    try:
                        if not entry.is_dir():
                            continue
                    except OSError:
                        continue
                    _probe_agy_transcript(
                        os.path.join(entry.path, ".system_generated", "logs", "transcript.jsonl"),
                        by_id,
                        since_epoch,
                    )
                    if name == "brain":
                        _scan_agy_brain(entry.path, by_id, since_epoch)
                    else:
                        nested_brain = os.path.join(entry.path, "brain")
                        if os.path.isdir(nested_brain):
                            _scan_agy_brain(nested_brain, by_id, since_epoch)
        except OSError:
            pass
    out = list(by_id.values())
    out.sort(key=lambda x: x[1], reverse=True)
    return out


def _db_path_for(path):
    parts = os.path.abspath(path).split(os.sep)
    for i in range(len(parts) - 1, -1, -1):
        if parts[i] == "brain" and i >= 1:
            base = os.sep.join(parts[:i]) or os.sep
            return os.path.join(base, "conversation_summaries.db")
    return ""


def _parse_workspaces(raw):
    if not isinstance(raw, str) or not raw.strip():
        return []
    try:
        items = json.loads(raw)
    except ValueError:
        return []
    out = []
    if isinstance(items, list):
        for item in items:
            if isinstance(item, str) and item:
                p = urllib.parse.unquote(item[7:]) if item.startswith("file://") else item
                if p:
                    out.append(p[:240])
    return out


def load_summary_meta(path, db_cache):
    db = _db_path_for(path)
    if not db or not os.path.isfile(db):
        return {}
    if db not in db_cache:
        table = {}
        try:
            uri = "file:%s?mode=ro" % urllib.parse.quote(db)
            con = sqlite3.connect(uri, uri=True, timeout=1.0)
            try:
                cur = con.execute(
                    "SELECT conversation_id, workspace_uris, "
                    "parent_conversation_id, nesting_depth, agent_name "
                    "FROM conversation_summaries"
                )
                for cid, w_uris, parent_id, depth, agent_name in cur:
                    if not isinstance(cid, str) or not cid:
                        continue
                    ws = _parse_workspaces(w_uris)
                    try:
                        d_int = int(depth or 0)
                    except (TypeError, ValueError):
                        d_int = 0
                    table[cid] = {
                        "project": ws[0] if ws else "",
                        "workspaces": ws,
                        "parent_session": str(parent_id) if isinstance(parent_id, str) and parent_id else None,
                        "nesting_depth": d_int,
                        "agent_name": str(agent_name)[:80] if isinstance(agent_name, str) and agent_name else "",
                    }
            finally:
                con.close()
        except Exception:
            table = {}
        db_cache[db] = table
    return db_cache[db].get(conversation_id(path), {})


def _unquote(val):
    if not isinstance(val, str):
        return ""
    s = val.strip()
    if len(s) >= 2 and s[0] == '"' and s[-1] == '"':
        try:
            dec = json.loads(s)
            if isinstance(dec, str):
                return dec
        except ValueError:
            return s[1:-1]
    return s


def _parse_json_list(val):
    if isinstance(val, list):
        return val
    if isinstance(val, str):
        s = _unquote(val)
        if s.startswith("["):
            try:
                parsed = json.loads(s)
                if isinstance(parsed, list):
                    return parsed
            except ValueError:
                return []
    return []


def _swarm_add_runs(args):
    """Return (count, [(role, objective), ...]) for agy swarm action=='add'."""
    action = _unquote(args.get("action") or args.get("Action") or "").lower()
    if action != "add":
        return 0, []
    default_role = (
        _unquote(args.get("role") or args.get("Role") or args.get("agent") or args.get("Agent") or "")
        or "swarm"
    )[:80]
    tasks = _parse_json_list(args.get("tasks") if "tasks" in args else args.get("Tasks"))
    if tasks:
        runs = []
        for item in tasks:
            if isinstance(item, dict):
                r = (
                    _unquote(item.get("role") or item.get("Role") or item.get("agent") or item.get("Agent") or "")
                    or default_role
                )[:80]
                obj = _unquote(
                    item.get("prompt") or item.get("Prompt") or item.get("task") or item.get("Task")
                    or item.get("description") or item.get("objective") or ""
                )
            else:
                r = default_role
                obj = _unquote(item) if isinstance(item, str) else str(item or "")
            runs.append((r, truncate_text(obj, 160)))
        return len(tasks), runs
    n_raw = args.get("n") if "n" in args else args.get("N")
    n_val = safe_int(_unquote(n_raw) if isinstance(n_raw, str) else n_raw, 0)
    count = n_val if n_val > 0 else 1
    obj = truncate_text(
        _unquote(
            args.get("prompt") or args.get("Prompt") or args.get("task") or args.get("Task")
            or args.get("description") or args.get("Description") or args.get("objective")
            or args.get("title") or ""
        ),
        160,
    )
    return count, [(default_role, obj)]


def extract_session(path, mtime=0.0, db_cache=None):
    """Return (meta_dict, digest_dict) for one agy transcript.jsonl."""
    cid = conversation_id(path)
    smeta = load_summary_meta(path, db_cache if db_cache is not None else {})
    prompts = 0
    assistants = 0
    tools = Counter()
    errors = Counter()
    error_cats = Counter()
    languages = Counter()
    skill_loads = set()
    skill_first_turn = {}
    subagents = 0
    subagent_roles = Counter()
    msg_hours = Counter()
    gaps = []
    pending = []
    pending_idx = 0
    first_ep = None
    last_ep = None
    last_assistant_ep = None
    git_commits = 0
    git_pushes = 0
    tokens_fresh = 0
    tokens_out = 0
    tokens_cache_read = 0
    tokens_cache_write = 0
    post_in = defaultdict(float)
    post_out = defaultdict(float)
    post_cr = defaultdict(float)
    post_cw = defaultdict(float)
    post_err = defaultdict(float)
    nesting = int(smeta.get("nesting_depth") or 0)
    max_depth = nesting

    user_prompts = []
    interjection_reasons = Counter()
    interjection_by_skill = defaultdict(lambda: defaultdict(float))
    assistant_tail = []
    subagent_runs = []
    error_samples = []
    hooks = HookTracker(tracks_skill_loads=True)
    model_tracker = ModelTurnTracker()
    evidence_tracker = FailureEvidenceTracker()
    flow_tracker = FlowTracker()
    edited_files = set()
    touched_files = []
    touched_seen = set()

    for rec in load_json_lines(path):
        ep = ts_to_epoch(rec.get("created_at"))
        if ep is not None:
            if first_ep is None or ep < first_ep:
                first_ep = ep
            if last_ep is None or ep > last_ep:
                last_ep = ep
        rtype = rec.get("type") or ""
        if rtype == "PLANNER_RESPONSE":
            assistants += 1
            flow_tracker.note_turn(assistants)
            if ep is not None:
                last_assistant_ep = ep
            inp_tok = max(0, safe_int(rec.get("input_tokens"), 0))
            out_tok = max(0, safe_int(rec.get("output_tokens"), 0))
            cr_tok = max(0, safe_int(rec.get("cache_read_tokens"), 0))
            cw_tok = max(0, safe_int(rec.get("cache_write_tokens"), 0))
            turn_in = inp_tok + cr_tok + cw_tok
            tokens_fresh += inp_tok
            tokens_out += out_tok
            tokens_cache_read += cr_tok
            tokens_cache_write += cw_tok
            model = rec.get("model")
            model_tracker.record_turn(
                model if isinstance(model, str) else "",
                inp=turn_in, out=out_tok, cache_read=cr_tok, cache_write=cw_tok,
            )
            resp_txt = truncate_text(rec.get("response") or rec.get("text") or "", 280)
            if resp_txt:
                assistant_tail.append(resp_txt)
                if len(assistant_tail) > 3:
                    assistant_tail.pop(0)
            pending = []
            pending_idx = 0
            tcalls = rec.get("tool_calls")
            for tc in (tcalls if isinstance(tcalls, list) else []):
                if not isinstance(tc, dict) or not tc.get("name"):
                    continue
                tname = str(tc["name"])
                tools[tname] += 1
                args = tc.get("args") if isinstance(tc.get("args"), dict) else {}
                trig = tname
                cmd = ""
                if tname == "run_command":
                    cmd = _unquote(args.get("CommandLine") or "")
                    trig = command_families(cmd) or tname
                pending.append((tname, trig, cmd))
                if tname in ("read_file", "view_file", "edit_file", "write_file", "replace_file_content", "multi_replace_file_content", "write_to_file"):
                    fp = _unquote(args.get("Path") or args.get("AbsolutePath") or args.get("TargetFile") or "")
                    if fp:
                        if tname not in ("read_file", "view_file"):
                            edited_files.add(fp)
                            flow_tracker.record_edit_attempt(
                                f"{assistants}:{len(pending) - 1}", fp, tool_name=tname, turn=assistants, epoch=ep,
                            )
                        sk = skill_from_read_path(tname, fp, read_tools=("read_file", "view_file"))
                        if sk:
                            hooks.skill_attempt((assistants, len(pending) - 1), sk)
                            skill_loads.add(sk)
                            skill_first_turn.setdefault(sk, assistants)
                        lang = lang_from_path(fp)
                        if lang:
                            languages[lang] += 1
                        if fp not in touched_seen and len(touched_files) < 15:
                            touched_seen.add(fp)
                            touched_files.append(fp[-120:])
                elif tname == "run_command":
                    if cmd:
                        model_tracker.record_command(cmd, tool_use_id=f"{assistants}:{len(pending) - 1}", epoch=ep)
                        flow_tracker.record_shell_command(f"{assistants}:{len(pending) - 1}", cmd, turn=assistants, epoch=ep)
                    if re.search(r"\bgit\s+commit\b", cmd):
                        git_commits += 1
                    if re.search(r"\bgit\s+push\b", cmd):
                        git_pushes += 1
                elif tname == "invoke_subagent":
                    subagents += 1
                    max_depth = max(max_depth, nesting + 1)
                    role = _unquote(args.get("TypeName")) or _unquote(args.get("Role")) or "subagent"
                    subagent_roles[role[:80]] += 1
                    if len(subagent_runs) < 10:
                        subagent_runs.append({
                            "role": role[:60],
                            "objective": truncate_text(_unquote(args.get("Prompt") or ""), 160),
                        })
                elif tname == "swarm":
                    sw_count, sw_runs = _swarm_add_runs(args)
                    if sw_count > 0:
                        subagents += sw_count
                        max_depth = max(max_depth, nesting + 1)
                        if len(sw_runs) == sw_count:
                            for sw_role, _ in sw_runs:
                                subagent_roles[sw_role] += 1
                        else:
                            subagent_roles[sw_runs[0][0]] += sw_count
                        for sw_role, sw_obj in sw_runs:
                            if len(subagent_runs) < 10:
                                subagent_runs.append({"role": sw_role[:60], "objective": sw_obj})
                elif tname == "run_workflow":
                    subagents += 1
                    max_depth = max(max_depth, nesting + 1)
                    role = (
                        _unquote(
                            args.get("workflow") or args.get("Workflow")
                            or args.get("name") or args.get("Name")
                            or args.get("workflow_name") or args.get("WorkflowName") or ""
                        )
                        or "workflow"
                    )
                    subagent_roles[role[:80]] += 1
                    if len(subagent_runs) < 10:
                        subagent_runs.append({
                            "role": role[:60],
                            "objective": truncate_text(
                                _unquote(
                                    args.get("Prompt") or args.get("prompt")
                                    or args.get("Input") or args.get("input")
                                    or args.get("description") or args.get("Description") or ""
                                ),
                                160,
                            ),
                        })
            if skill_loads and (turn_in or out_tok):
                n_sk = float(len(skill_loads))
                for sk in skill_loads:
                    post_in[sk] += turn_in / n_sk
                    post_out[sk] += out_tok / n_sk
                    post_cr[sk] += cr_tok / n_sk
                    post_cw[sk] += cw_tok / n_sk
        elif rtype == "GENERIC":
            tname, trig, cmd = pending[pending_idx] if pending_idx < len(pending) else ("unknown", "unknown", "")
            pending_idx += 1
            cmd_uid = f"{assistants}:{pending_idx - 1}"
            hooks.call_result((assistants, pending_idx - 1), not (rec.get("error") or rec.get("status") in ("ERROR", "INVALID")))
            if rec.get("error") or rec.get("status") in ("ERROR", "INVALID"):
                err_txt = str(rec.get("error") or rec.get("output") or rec.get("status") or "")
                # Guard blocks and hook failures/timeouts are tracked separately from tool errors.
                if hooks.tool_error(err_txt, tool=tname, ep=ep, turn=assistants or None, trigger=trig):
                    flow_tracker.record_tool_result(cmd_uid, ok=False, guard_blocked=True, epoch=ep)
                    continue
                hooks.tool_ran()
                errors[tname] += 1
                model_tracker.note_error()
                model_tracker.note_command_error(cmd_uid)
                flow_tracker.record_tool_result(cmd_uid, ok=False, epoch=ep)
                if skill_loads:
                    share = 1.0 / float(len(skill_loads))
                    for sk in skill_loads:
                        post_err[sk] += share
                cat = categorize_error(tname, err_txt)
                error_cats[cat] += 1
                evidence_tracker.record_failure(
                    tname, cat, cmd=cmd, error_text=err_txt,
                    model=model_tracker.active_model(), turn=assistants,
                )
                if len(error_samples) < 8:
                    error_samples.append(f"{tname}: {truncate_text(err_txt, 140)}")
            else:
                hooks.tool_ran()
                model_tracker.note_command_ok(cmd_uid)
                evidence_tracker.record_success(tname, cmd=cmd, turn=assistants)
                flow_tracker.record_tool_result(cmd_uid, ok=True, epoch=ep)
        elif rtype == "USER_INPUT":
            prompts += 1
            flow_tracker.note_user_prompt()
            pending = []
            pending_idx = 0
            hr = epoch_to_utc_hour(ep)
            if hr is not None:
                msg_hours[str(hr)] += 1
            if last_assistant_ep is not None and ep is not None and ep > last_assistant_ep:
                gaps.append(round(ep - last_assistant_ep, 2))
                last_assistant_ep = None
            raw_u = rec.get("text") or rec.get("user_response") or rec.get("content") or ""
            raw_u_str = str(raw_u) if raw_u else ""
            txt = truncate_text(raw_u_str, 260)
            if prompts >= 2 and raw_u_str.strip():
                record_interjection(interjection_reasons, interjection_by_skill, raw_u_str, skill_loads)
            if txt and len(user_prompts) < 8:
                user_prompts.append(txt)
        elif rtype == "CHECKPOINT":
            # The harness writes "# Resuming from a compaction" at the top of a compaction checkpoint.
            if str(rec.get("content") or "").lstrip("# \n").lower().startswith("resuming from a compaction"):
                hooks.note_compaction()
            pending = []
            pending_idx = 0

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
        error_categories=error_cats, base_branch="", base_commit="",
        assistant_turns=assistants,
    )
    meta = {
        "meta_version": META_SCHEMA_VERSION,
        "id": cid,
        "harness": "agy",
        "source_path": path,
        "source_mtime": mtime,
        "project": smeta.get("project") or "",
        "workspaces": smeta.get("workspaces") or [],
        "branch": "",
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
        "max_depth": max_depth,
        "parent_session": smeta.get("parent_session"),
        "child_sessions": [],
        "response_gaps": gaps,
        "message_hours": dict(msg_hours),
        "hook_blocks": dict(hooks.blocked),
        "hook_health": hooks.to_meta(),
        "git_commits": git_commits,
        "git_pushes": git_pushes,
        **canonical_token_fields(
            fresh=tokens_fresh,
            cache_read=tokens_cache_read,
            cache_write=tokens_cache_write,
            out=tokens_out,
        ),
        "turns_after_skill_load": turns_after_skill_load,
        "post_load_attribution": {
            sk: {
                "tokens_in": round(post_in[sk], 2),
                "tokens_out": round(post_out[sk], 2),
                "tokens_cache_read": round(post_cr[sk], 2),
                "tokens_cache_write": round(post_cw[sk], 2),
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
        "session_id": cid,
        "harness": "agy",
        "source_mtime": mtime,
        "project": meta["project"],
        "agent_name": smeta.get("agent_name") or "",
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
