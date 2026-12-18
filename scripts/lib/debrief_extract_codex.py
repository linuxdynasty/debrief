#!/usr/bin/env python3
"""Codex rollout transcript extractor (Stage 1 rich meta + Stage 2 digest)."""
import json
import os
import re
import shutil
import subprocess
from collections import Counter, defaultdict

from debrief_common import (
    META_SCHEMA_VERSION,
    READ_FILE_TOOLS,
    canon_skill,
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
    skill_from_path,
    skill_from_read_path,
    skills_from_read_command,
    truncate_text,
    ts_to_epoch,
)
from debrief_evidence import FailureEvidenceTracker
from debrief_flow import FlowTracker
from debrief_hook_causes import command_families
from debrief_hook_health import HookTracker, is_guard_block_text, is_hook_failure_text
from debrief_routing import ModelTurnTracker, finalize_routing_meta

_FILE_PATH_RE = re.compile(r"(?:^|[\s'\"(=])(/[A-Za-z0-9._/-]+\.[A-Za-z0-9]{1,8})(?:[\s'\",:;)\]]|$)")
_EXIT_NZ_RE = re.compile(r"(?:exit(?:ed)?\s+(?:with\s+)?code|exit\s+status)\s*[:=]?\s*([1-9][0-9]*)", re.IGNORECASE)
_SKILL_BLOCK_RE = re.compile(r"<skill(?:\s+([^>]*))?>(.*?)(?:</skill>|$)", re.IGNORECASE | re.DOTALL)
_SKILL_TAG_NAME_RE = re.compile(r"<name>\s*([^<\r\n]+?)\s*</name>", re.IGNORECASE)
_SKILL_ATTR_NAME_RE = re.compile(r'\bname=["\']([^"\']+)["\']', re.IGNORECASE)
_SKILL_TAG_PATH_RE = re.compile(r"<path>\s*([^<\r\n]+?)\s*</path>", re.IGNORECASE)
_CODEX_SHELL_TOOLS = frozenset({"exec", "exec_command", "shell", "shell_command", "bash", "run_command", "container.exec"})
_BOILERPLATE_PREFIXES = (
    "# agents.md instructions",
    "<instructions>",
    "<environment_context>",
    "<permissions instructions>",
    "<collaboration_mode>",
    "<turn_aborted>",
    "<skill>",
    "<skill ",
)


def default_roots():
    home = os.path.expanduser("~/.codex")
    return [os.path.join(home, "sessions"), os.path.join(home, "archived_sessions")]


def session_id_from_path(path):
    base = os.path.basename(path)
    for suf in (".jsonl.zst", ".jsonl"):
        if base.endswith(suf):
            base = base[: -len(suf)]
            break
    m = re.search(r"([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})$", base, re.IGNORECASE)
    return m.group(1) if m else base


def _looks_like_codex(path, fn):
    if fn in ("session.jsonl", "transcript.jsonl", "transcript_full.jsonl", "history.jsonl"):
        return False
    if fn.startswith("rollout-"):
        return True
    for idx, rec in enumerate(_iter_records(path)):
        if rec.get("type") in ("session_meta", "turn_context", "response_item", "token_usage_record", "event_msg"):
            return True
        if idx >= 4:
            break
    return False


def discover(roots, since_epoch, sniff_cache=None):
    """Discover Codex rollout .jsonl (and .jsonl.zst when zstd is available) files."""
    has_zstd = bool(shutil.which("zstd"))
    by_id = {}
    for root in roots:
        if not os.path.isdir(root):
            continue
        for dp, _, fns in os.walk(root):
            for fn in fns:
                if not (fn.endswith(".jsonl") or (fn.endswith(".jsonl.zst") and has_zstd)):
                    continue
                p = os.path.join(dp, fn)
                try:
                    st = os.stat(p)
                except OSError:
                    continue
                mt = st.st_mtime
                if since_epoch and mt < since_epoch:
                    continue
                cached = sniff_cache.get("codex", p, mt, st.st_size) if sniff_cache is not None else None
                if cached is not None:
                    is_ok, sid = cached
                    sid = sid or session_id_from_path(p)
                else:
                    is_ok = _looks_like_codex(p, fn)
                    sid = session_id_from_path(p) if is_ok else ""
                    if sniff_cache is not None:
                        sniff_cache.put("codex", p, mt, st.st_size, sid, is_ok)
                if not is_ok:
                    continue
                prev = by_id.get(sid)
                if prev is None or mt > prev[1]:
                    by_id[sid] = (p, mt)
    out = list(by_id.values())
    out.sort(key=lambda x: x[1], reverse=True)
    return out


def _iter_records(path):
    if not path.endswith(".zst"):
        yield from load_json_lines(path)
        return
    zstd_bin = shutil.which("zstd")
    if not zstd_bin:
        return
    try:
        proc = subprocess.Popen(
            [zstd_bin, "-dc", "--", path],
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, errors="replace",
        )
    except OSError:
        return
    try:
        assert proc.stdout is not None
        for line in proc.stdout:
            s = line.strip()
            if not s:
                continue
            try:
                rec = json.loads(s)
            except ValueError:
                continue
            if isinstance(rec, dict):
                yield rec
    finally:
        if proc.stdout:
            proc.stdout.close()
        proc.wait()


def _extract_skills_from_skill_block(text):
    if not text or "<skill" not in text.lower():
        return []
    found, seen = [], set()
    for m in _SKILL_BLOCK_RE.finditer(text):
        attrs, body = m.group(1) or "", m.group(2) or ""
        nm = _SKILL_TAG_NAME_RE.search(body) or _SKILL_ATTR_NAME_RE.search(attrs)
        sk = canon_skill(nm.group(1)) if nm else ""
        if not sk:
            pm = _SKILL_TAG_PATH_RE.search(body)
            sk = skill_from_path(pm.group(1)) if pm else ""
        if sk and sk not in seen:
            seen.add(sk)
            found.append(sk)
    return found


def _is_owner_prompt(text):
    low = text.strip().lower()
    if not low:
        return False
    return not any(low.startswith(pref) for pref in _BOILERPLATE_PREFIXES)


def _extract_text_blocks(content):
    if isinstance(content, str):
        return content.strip()
    if isinstance(content, list):
        parts = []
        for blk in content:
            if isinstance(blk, dict) and isinstance(blk.get("text"), str):
                parts.append(blk["text"])
            elif isinstance(blk, str):
                parts.append(blk)
        return "\n".join(parts).strip()
    return ""


def _output_text(raw):
    if isinstance(raw, str):
        return raw
    if isinstance(raw, list):
        return "\n".join(
            str(b.get("text") or "") for b in raw if isinstance(b, dict)
        )
    if isinstance(raw, dict):
        return json.dumps(raw)
    return str(raw or "")


def _output_is_error(out_txt):
    if not out_txt:
        return False
    if _EXIT_NZ_RE.search(out_txt):
        return True
    s = out_txt.strip()
    if s.startswith("{"):
        try:
            obj = json.loads(s)
            if isinstance(obj, dict):
                meta = obj.get("metadata") if isinstance(obj.get("metadata"), dict) else {}
                ec = meta.get("exit_code") if "exit_code" in meta else obj.get("exit_code")
                if isinstance(ec, int) and ec != 0:
                    return True
                if obj.get("error") or obj.get("is_error"):
                    return True
        except ValueError:
            pass
    low = s[:300].lower()
    return (
        low.startswith("error:") or "permission denied" in low
        or is_guard_block_text(s[:400]) or is_hook_failure_text(s[:400])
    )


def _parent_from_meta(pl):
    src = pl.get("source")
    if isinstance(src, dict):
        sub = src.get("subagent")
        if isinstance(sub, dict):
            ts = sub.get("thread_spawn")
            if isinstance(ts, dict) and isinstance(ts.get("parent_thread_id"), str):
                return ts["parent_thread_id"]
    for key in ("parent_thread_id", "parent_session_id", "forked_from_id"):
        val = pl.get(key)
        if isinstance(val, str) and val:
            return val
    return None


def _parse_usage_tuple(usage):
    """Return disjoint (fresh_in, out, cache_read, cache_write) from Codex usage."""
    if not isinstance(usage, dict):
        return 0, 0, 0, 0
    t_in = max(0, safe_int(usage.get("input_tokens"), 0))
    t_out = max(0, safe_int(usage.get("output_tokens"), 0))
    has_anthropic_cache = (
        usage.get("cache_read_input_tokens") is not None
        or usage.get("cache_creation_input_tokens") is not None
    ) and usage.get("cached_input_tokens") is None
    if has_anthropic_cache:
        t_cr = max(0, safe_int(usage.get("cache_read_input_tokens"), 0))
        t_cw = max(0, safe_int(usage.get("cache_creation_input_tokens"), 0))
        return t_in, t_out, t_cr, t_cw
    t_cr = max(0, safe_int(usage.get("cached_input_tokens"), 0))
    if not t_cr:
        in_det = usage.get("input_tokens_details")
        if isinstance(in_det, dict):
            t_cr = max(0, safe_int(in_det.get("cached_tokens"), 0))
    t_cw = max(0, safe_int(usage.get("cache_write_input_tokens"), 0))
    fresh = max(0, t_in - t_cr)
    return fresh, t_out, t_cr, t_cw


def extract_session(path, mtime=0.0):
    """Return (meta_dict, digest_dict) for one Codex rollout JSONL/JSONL.zst."""
    sess_id = parent_id = first_ep = last_ep = last_assistant_ep = last_total_seen = None
    project = branch = commit = ""
    workspaces = []
    prompts = assistants = subagents = git_commits = git_pushes = 0
    tools, errors, error_cats, languages = Counter(), Counter(), Counter(), Counter()
    subagent_roles, msg_hours, interjection_reasons = Counter(), Counter(), Counter()
    interjection_by_skill = defaultdict(lambda: defaultdict(float))
    skill_loads, touched_seen = set(), set()
    skill_first_turn, call_tools, call_turns, call_triggers = {}, {}, {}, {}
    call_cmds, call_models = {}, {}
    hooks, call_batch, in_call_batch = HookTracker(tracks_skill_loads=True), 0, False
    model_tracker = ModelTurnTracker()
    evidence_tracker = FailureEvidenceTracker()
    flow_tracker = FlowTracker()
    edited_files = set()
    gaps, user_prompts, assistant_tail, subagent_runs, error_samples, touched_files = [], [], [], [], [], []
    tokens_fresh = tokens_out = tokens_cr = tokens_cw = 0
    post_in, post_out, post_cr, post_cw = defaultdict(float), defaultdict(float), defaultdict(float), defaultdict(float)
    post_err = defaultdict(float)
    last_ur_sig = last_tc_sig = None

    def _accrue_usage(fresh, t_out, t_cr, t_cw):
        nonlocal tokens_fresh, tokens_out, tokens_cr, tokens_cw
        turn_in = fresh + t_cr + t_cw
        if not (turn_in or t_out):
            return
        tokens_fresh += fresh
        tokens_out += t_out
        tokens_cr += t_cr
        tokens_cw += t_cw
        model_tracker.record_turn("", inp=turn_in, out=t_out, cache_read=t_cr, cache_write=t_cw)
        if skill_loads:
            n_sk = float(len(skill_loads))
            for sk in skill_loads:
                post_in[sk] += turn_in / n_sk
                post_out[sk] += t_out / n_sk
                post_cr[sk] += t_cr / n_sk
                post_cw[sk] += t_cw / n_sk

    for rec in _iter_records(path):
        ep = ts_to_epoch(rec.get("timestamp"))
        if ep is not None:
            if first_ep is None or ep < first_ep:
                first_ep = ep
            if last_ep is None or ep > last_ep:
                last_ep = ep
        rtype = rec.get("type") or ""
        pl = rec.get("payload") if isinstance(rec.get("payload"), dict) else {}
        pt = pl.get("type") or ""

        if rtype == "session_meta":
            last_ur_sig = last_tc_sig = None
            sid = pl.get("id") or pl.get("session_id")
            if isinstance(sid, str) and sid and not sess_id:
                sess_id = sid
            if not parent_id:
                parent_id = _parent_from_meta(pl)
            cwd = pl.get("cwd")
            if isinstance(cwd, str) and cwd and not project:
                project = cwd[:240]
            roots = pl.get("runtime_workspace_roots")
            if isinstance(roots, list) and not workspaces:
                workspaces = [str(w)[:240] for w in roots if isinstance(w, str) and w]
            git_info = pl.get("git") if isinstance(pl.get("git"), dict) else {}
            if isinstance(git_info.get("branch"), str) and not branch:
                branch = git_info["branch"][:120]
            if isinstance(git_info.get("commit_hash"), str) and not commit:
                commit = git_info["commit_hash"][:40]
        elif rtype == "turn_context":
            last_ur_sig = last_tc_sig = None
            cwd = pl.get("cwd")
            if isinstance(cwd, str) and cwd and not project:
                project = cwd[:240]
            model = pl.get("model")
            if isinstance(model, str) and model:
                model_tracker.set_model(model[:60])
        elif rtype == "token_usage_record":
            u = _parse_usage_tuple(pl.get("usage"))
            if any(u):
                if last_tc_sig is not None and u == last_tc_sig:
                    last_tc_sig = None
                else:
                    _accrue_usage(*u)
                    last_ur_sig = u
                    last_tc_sig = None
        elif rtype == "event_msg" and pt == "token_count":
            info = pl.get("info") if isinstance(pl.get("info"), dict) else {}
            tot = info.get("total_token_usage") if isinstance(info.get("total_token_usage"), dict) else None
            last_u = info.get("last_token_usage") if isinstance(info.get("last_token_usage"), dict) else None
            sig = _parse_usage_tuple(tot) if tot else None
            if last_u and (sig is None or sig != last_total_seen):
                last_total_seen = sig
                u = _parse_usage_tuple(last_u)
                if any(u):
                    if last_ur_sig is not None and u == last_ur_sig:
                        last_ur_sig = None
                    else:
                        _accrue_usage(*u)
                        last_tc_sig = u
                        last_ur_sig = None
        elif rtype == "response_item" and pt == "message":
            role = pl.get("role") or ""
            txt = _extract_text_blocks(pl.get("content"))
            if role == "user":
                if _is_owner_prompt(txt):
                    prompts += 1
                    flow_tracker.note_user_prompt()
                    hr = epoch_to_utc_hour(ep)
                    if hr is not None:
                        msg_hours[str(hr)] += 1
                    if last_assistant_ep is not None and ep is not None and ep > last_assistant_ep:
                        gaps.append(round(ep - last_assistant_ep, 2))
                        last_assistant_ep = None
                    short = truncate_text(txt, 260)
                    if prompts >= 2 and txt.strip():
                        record_interjection(interjection_reasons, interjection_by_skill, txt, skill_loads)
                    if short and len(user_prompts) < 8:
                        user_prompts.append(short)
                for sk in _extract_skills_from_skill_block(txt):
                    hooks.skill_loaded(sk)
                    skill_loads.add(sk)
                    skill_first_turn.setdefault(sk, max(1, assistants))
            elif role == "assistant":
                assistants += 1
                in_call_batch = False
                if ep is not None:
                    last_assistant_ep = ep
                short = truncate_text(txt, 280)
                if short:
                    assistant_tail.append(short)
                    if len(assistant_tail) > 3:
                        assistant_tail.pop(0)
        elif rtype == "response_item" and pt in ("function_call", "custom_tool_call"):
            if not in_call_batch:
                call_batch += 1
                in_call_batch = True
                flow_tracker.note_turn(call_batch)
            tname = str(pl.get("name") or "unknown")
            tools[tname] += 1
            cid = str(pl.get("call_id") or pl.get("id") or "")
            if cid:
                call_tools[cid] = tname
                call_turns[cid] = call_batch
                call_models[cid] = model_tracker.active_model()
            raw_arg = str(pl.get("arguments") or pl.get("input") or "")
            try:
                parsed = json.loads(raw_arg) if raw_arg.strip().startswith("{") else {}
            except ValueError:
                parsed = {}
            parsed = parsed if isinstance(parsed, dict) else {}
            cmd_val = parsed.get("cmd") or parsed.get("command")
            if isinstance(cmd_val, list):
                cmd_val = cmd_val[-1] if (len(cmd_val) >= 3 and cmd_val[1] in ("-c", "-lc")) else " ".join(str(x) for x in cmd_val)
            if cid and isinstance(cmd_val, str) and cmd_val:
                call_triggers[cid] = command_families(cmd_val) or tname
            low_t = tname.strip().lower()
            read_skills = []
            if low_t in READ_FILE_TOOLS:
                for key in ("path", "file_path", "filePath", "Path", "AbsolutePath"):
                    sk = skill_from_read_path(low_t, parsed.get(key) or "")
                    if sk:
                        read_skills.append(sk)
                if not read_skills and not parsed:
                    sk = skill_from_read_path(low_t, raw_arg)
                    if sk:
                        read_skills.append(sk)
            elif low_t in _CODEX_SHELL_TOOLS:
                cmd_txt = cmd_val if isinstance(cmd_val, str) and cmd_val else raw_arg
                if cmd_txt:
                    model_tracker.record_command(cmd_txt, tool_use_id=cid, epoch=ep)
                    flow_tracker.record_shell_command(cid, cmd_txt, turn=call_batch, epoch=ep)
                    if cid:
                        call_cmds[cid] = cmd_txt
                read_skills = skills_from_read_command(cmd_txt)
            elif low_t in ("edit", "edit_file", "write", "write_file", "apply_patch", "patch", "str_replace", "create_file"):
                edit_paths = []
                for key in ("path", "file_path", "filePath", "Path", "AbsolutePath"):
                    val = parsed.get(key)
                    if isinstance(val, str) and val.strip():
                        edited_files.add(val.strip())
                        edit_paths.append(val.strip())
                patch_texts = [v for v in parsed.values() if isinstance(v, str)] or [raw_arg]
                for ptxt in patch_texts:
                    for pm in re.finditer(r"\*\*\*\s+(?:Update|Add|Delete)\s+File:\s+([^\r\n]+)", ptxt):
                        p_clean = pm.group(1).strip()
                        edited_files.add(p_clean)
                        edit_paths.append(p_clean)
                if edit_paths:
                    chosen_p = next((p for p in edit_paths if p and not p.lower().endswith((".md", ".mdx", ".txt"))), edit_paths[0])
                    flow_tracker.record_edit_attempt(cid, chosen_p, tool_name=low_t, turn=call_batch, epoch=ep)
            for sk in read_skills:
                hooks.skill_attempt(cid, sk)
                skill_loads.add(sk)
                skill_first_turn.setdefault(sk, max(1, assistants))
            if low_t in ("skill", "read_skill"):
                sk = canon_skill(parsed.get("skill") or parsed.get("name") or parsed.get("id") or "")
                if sk:
                    hooks.skill_attempt(cid, sk)
                    skill_loads.add(sk)
                    skill_first_turn.setdefault(sk, max(1, assistants))
            if re.search(r"\bgit\s+commit\b", raw_arg):
                git_commits += 1
            if re.search(r"\bgit\s+push\b", raw_arg):
                git_pushes += 1
            for fm in _FILE_PATH_RE.finditer(raw_arg):
                fp = fm.group(1)
                lang = lang_from_path(fp)
                if lang:
                    languages[lang] += 1
                if fp not in touched_seen and len(touched_files) < 15:
                    touched_seen.add(fp)
                    touched_files.append(fp[-120:])
            if tname == "spawn_agent":
                subagents += 1
                role_s = str(parsed.get("agent_type") or parsed.get("role") or "subagent")[:60]
                subagent_roles[role_s] += 1
                if len(subagent_runs) < 10:
                    subagent_runs.append({"role": role_s})
        elif rtype == "compacted":
            hooks.note_compaction()
        elif rtype == "response_item" and pt in ("function_call_output", "custom_tool_call_output"):
            in_call_batch = False
            cid = str(pl.get("call_id") or "")
            tname = call_tools.get(cid, "exec")
            tcmd = call_cmds.get(cid, "")
            tturn = call_turns.get(cid) or assistants
            out_txt = _output_text(pl.get("output"))
            hooks.call_result(cid, not _output_is_error(out_txt))
            if _output_is_error(out_txt):
                if hooks.tool_error(out_txt, tool=tname, ep=ep, turn=tturn or None, trigger=call_triggers.get(cid, tname)):
                    flow_tracker.record_tool_result(cid, ok=False, guard_blocked=True, epoch=ep)
                    continue
                hooks.tool_ran()
                errors[tname] += 1
                model_tracker.note_error()
                model_tracker.note_command_error(cid)
                flow_tracker.record_tool_result(cid, ok=False, epoch=ep)
                if skill_loads:
                    share = 1.0 / float(len(skill_loads))
                    for sk in skill_loads:
                        post_err[sk] += share
                cat = categorize_error(tname, out_txt)
                error_cats[cat] += 1
                evidence_tracker.record_failure(
                    tname, cat, cmd=tcmd, error_text=out_txt,
                    model=call_models.get(cid) or model_tracker.active_model(),
                    turn=tturn,
                )
                if len(error_samples) < 8:
                    error_samples.append(f"{tname}: {truncate_text(out_txt, 140)}")
            else:
                hooks.tool_ran()
                model_tracker.note_command_ok(cid)
                evidence_tracker.record_success(tname, cmd=tcmd, turn=tturn)
                flow_tracker.record_tool_result(cid, ok=True, epoch=ep)

    error_cats.update(hooks.error_categories())
    error_samples = hooks.samples + error_samples

    if not sess_id:
        sess_id = session_id_from_path(path)
    if project and not workspaces:
        workspaces = [project]
    dur_min = round((last_ep - first_ep) / 60.0, 2) if (first_ep and last_ep and last_ep >= first_ep) else 0.0
    turns_after_skill_load = {
        sk: max(1, assistants - first_t + 1) for sk, first_t in sorted(skill_first_turn.items())
    }
    routing_meta = finalize_routing_meta(
        model_tracker,
        tools=tools, errors=errors, edited_files=edited_files,
        prompts=user_prompts, interjection_reasons=interjection_reasons, subagents=subagents,
        error_categories=error_cats, base_branch=branch, base_commit=commit,
        assistant_turns=assistants,
    )
    meta = {
        "meta_version": META_SCHEMA_VERSION,
        "id": sess_id,
        "harness": "codex",
        "source_path": path,
        "source_mtime": mtime,
        "project": project,
        "workspaces": workspaces,
        "branch": branch,
        "commit": commit,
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
        "max_depth": 1 if subagents else 0,
        "parent_session": parent_id,
        "child_sessions": [],
        "response_gaps": gaps,
        "message_hours": dict(msg_hours),
        "hook_blocks": dict(hooks.blocked),
        "hook_health": hooks.to_meta(),
        "git_commits": git_commits,
        "git_pushes": git_pushes,
        **canonical_token_fields(
            fresh=tokens_fresh,
            cache_read=tokens_cr,
            cache_write=tokens_cw,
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
        "session_id": sess_id,
        "harness": "codex",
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
