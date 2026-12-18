#!/usr/bin/env python3
"""Muse session extractor (Stage 1 rich metadata + bounded Stage 2 digest)."""
import json
import os
import re
import stat
from collections import Counter, defaultdict

from debrief_common import (
    META_SCHEMA_VERSION,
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
    skill_from_read_path,
    truncate_text,
    ts_to_epoch,
)
from debrief_evidence import FailureEvidenceTracker
from debrief_flow import FlowTracker
from debrief_hook_causes import command_families
from debrief_hook_health import HookTracker, is_guard_block_text
from debrief_routing import ModelTurnTracker, finalize_routing_meta


def default_roots():
    base = os.environ.get("XDG_DATA_HOME") or os.path.expanduser("~/.local/share")
    return [os.path.join(base, "muse", "sessions")]


_MUSE_MAX_SUBAGENT_DEPTH = 4


def _probe_muse_session_dir(sdir, out, seen, since_epoch, subagent_depth=0):
    """Probe <sdir>/session.jsonl and pruned <sdir>/subagent/<child>/... without walking artifacts."""
    found_here = False
    cand = os.path.join(sdir, "session.jsonl")
    try:
        st = os.stat(cand)
        if stat.S_ISREG(st.st_mode):
            found_here = True
            mt = float(st.st_mtime)
            if not since_epoch or mt >= since_epoch:
                ap = os.path.abspath(cand)
                if ap not in seen:
                    seen.add(ap)
                    out.append((cand, mt))
    except OSError:
        pass
    if subagent_depth >= _MUSE_MAX_SUBAGENT_DEPTH:
        return found_here
    for sub_name in ("subagent", "subagents"):
        sub_root = os.path.join(sdir, sub_name)
        if not os.path.isdir(sub_root):
            continue
        try:
            with os.scandir(sub_root) as it:
                for entry in it:
                    try:
                        if not entry.is_dir():
                            continue
                    except OSError:
                        continue
                    _probe_muse_session_dir(
                        entry.path, out, seen, since_epoch, subagent_depth=subagent_depth + 1
                    )
        except OSError:
            pass
    return found_here


_YEAR_DIR_RE = re.compile(r"^\d{4}$")
_TWO_DIGIT_DIR_RE = re.compile(r"^\d{2}$")


def _scan_muse_date_sharded_year(year_dir, out, seen, since_epoch):
    """Fixed-depth scan of <year_dir>/<MM>/<DD>/<sid>/session.jsonl (+ bounded subagents)."""
    try:
        with os.scandir(year_dir) as mit:
            for m_entry in mit:
                if not _TWO_DIGIT_DIR_RE.match(m_entry.name):
                    continue
                try:
                    if not m_entry.is_dir():
                        continue
                except OSError:
                    continue
                try:
                    with os.scandir(m_entry.path) as dit:
                        for d_entry in dit:
                            if not _TWO_DIGIT_DIR_RE.match(d_entry.name):
                                continue
                            try:
                                if not d_entry.is_dir():
                                    continue
                            except OSError:
                                continue
                            _scan_muse_sessions_dir(d_entry.path, out, seen, since_epoch)
                except OSError:
                    pass
    except OSError:
        pass


def _scan_muse_sessions_dir(sessions_dir, out, seen, since_epoch):
    """Fixed-depth scan of <sessions_dir>/<sid>/session.jsonl and date-sharded YYYY/MM/DD/<sid>/session.jsonl."""
    try:
        with os.scandir(sessions_dir) as sit:
            for sub in sit:
                try:
                    if not sub.is_dir():
                        continue
                except OSError:
                    continue
                if _YEAR_DIR_RE.match(sub.name):
                    _scan_muse_date_sharded_year(sub.path, out, seen, since_epoch)
                else:
                    _probe_muse_session_dir(sub.path, out, seen, since_epoch, subagent_depth=0)
    except OSError:
        pass


def discover(roots, since_epoch):
    """Yield (path, mtime) for Muse session.jsonl files via pruned fixed-depth scandir."""
    out = []
    seen = set()
    for root in roots:
        if not root or not os.path.isdir(root):
            continue
        _probe_muse_session_dir(root, out, seen, since_epoch, subagent_depth=0)
        try:
            with os.scandir(root) as it:
                for entry in it:
                    name = entry.name
                    if name in ("subagent", "subagents"):
                        continue
                    try:
                        if not entry.is_dir():
                            continue
                    except OSError:
                        continue
                    if name == "sessions":
                        _scan_muse_sessions_dir(entry.path, out, seen, since_epoch)
                    elif _YEAR_DIR_RE.match(name):
                        _scan_muse_date_sharded_year(entry.path, out, seen, since_epoch)
                    else:
                        _probe_muse_session_dir(entry.path, out, seen, since_epoch, subagent_depth=0)
                        nested_sessions = os.path.join(entry.path, "sessions")
                        if os.path.isdir(nested_sessions):
                            _scan_muse_sessions_dir(nested_sessions, out, seen, since_epoch)
        except OSError:
            pass
    out.sort(key=lambda x: x[1], reverse=True)
    return out


def _extract_path_from_args(args):
    if isinstance(args, str):
        try:
            args = json.loads(args)
        except ValueError:
            return ""
    if not isinstance(args, dict):
        return ""
    for k in ("path", "file_path", "Path", "target_file", "filename"):
        v = args.get(k)
        if isinstance(v, str) and v.strip():
            return v.strip()
    return ""


def _extract_cmd_from_args(args):
    if isinstance(args, str):
        try:
            args = json.loads(args)
        except ValueError:
            return ""
    if isinstance(args, dict):
        for k in ("command", "cmd"):
            v = args.get(k)
            if isinstance(v, str) and v.strip():
                return v.strip()
    return ""


_NON_SKILL_SEGMENTS = frozenset({"", ".", "..", "skill", "skills"})


def _skill_from_read_skill(args):
    raw_name = ""
    if isinstance(args, dict):
        if isinstance(args.get("name"), str):
            raw_name = args["name"]
    elif isinstance(args, str):
        s = args.strip()
        if s.startswith("{"):
            try:
                parsed = json.loads(s)
            except ValueError:
                return ""
            if not isinstance(parsed, dict) or not isinstance(parsed.get("name"), str):
                return ""
            raw_name = parsed["name"]
        else:
            raw_name = s
    else:
        return ""

    cleaned = raw_name.strip().strip("\"'").replace("\\", "/").rstrip("/")
    if not cleaned:
        return ""
    parts = [seg.strip() for seg in cleaned.split("/") if seg.strip()]
    if not parts:
        return ""
    if parts[-1].lower() == "skill.md":
        if len(parts) < 2:
            return ""
        cand = parts[-2]
    else:
        cand = parts[-1]
    if cand.lower() in _NON_SKILL_SEGMENTS:
        return ""
    return canon_skill(cand)


_ANTHROPIC_MODEL_RE = re.compile(r"(?:^|[^a-z0-9])(claude|anthropic)(?:$|[^a-z0-9])", re.IGNORECASE)


def _is_anthropic_model(model):
    return isinstance(model, str) and bool(_ANTHROPIC_MODEL_RE.search(model))


def _usage_key_flags(usage):
    pt_det = usage.get("prompt_tokens_details") if isinstance(usage.get("prompt_tokens_details"), dict) else {}
    in_det = usage.get("input_tokens_details") if isinstance(usage.get("input_tokens_details"), dict) else {}
    has_ant_raw = (
        usage.get("cache_read_input_tokens") is not None
        or usage.get("cache_creation_input_tokens") is not None
    )
    has_oai_inc = (
        usage.get("prompt_tokens") is not None
        or usage.get("cached_tokens") is not None
        or usage.get("cached_input_tokens") is not None
        or pt_det.get("cached_tokens") is not None
        or in_det.get("cached_tokens") is not None
    )
    return pt_det, in_det, has_ant_raw, has_oai_inc


def _usage_proves_exclusive(usage):
    """Return True when a Muse usage dict proves exclusive (Anthropic) input semantics."""
    if not isinstance(usage, dict):
        return False
    _, _, has_ant_raw, has_oai_inc = _usage_key_flags(usage)
    if has_ant_raw and not has_oai_inc:
        return True
    if has_oai_inc:
        return False
    cr = max(0, safe_int(usage.get("cache_read_tokens"), 0))
    cw_raw = (
        usage.get("cache_write_tokens")
        if usage.get("cache_write_tokens") is not None
        else usage.get("cache_write_input_tokens")
    )
    cw = max(0, safe_int(cw_raw, 0))
    if not (cr + cw):
        return False
    raw_in = max(0, safe_int(usage.get("input_tokens"), 0))
    out_tok = max(0, safe_int(
        usage.get("output_tokens") if usage.get("output_tokens") is not None else usage.get("completion_tokens"), 0
    ))
    tot_tok = safe_int(usage.get("total_tokens"), 0)
    if tot_tok > 0:
        if tot_tok == raw_in + out_tok + cr + cw:
            return True
        if tot_tok == raw_in + out_tok:
            return False
    return raw_in < cr + cw


def _session_exclusive_modes(path):
    """Pre-scan Muse records to decide (mc_exclusive, fb_exclusive) consistently per stream."""
    mc_exclusive = False
    fb_exclusive = False
    for rec in load_json_lines(path):
        pt = rec.get("payload_type") or ""
        pl = rec.get("payload") if isinstance(rec.get("payload"), dict) else {}
        inner = pl.get("record") if isinstance(pl.get("record"), dict) else pl
        if pt == "run.model.configured":
            if _is_anthropic_model(inner.get("model_id")):
                return True, True
        elif pt == "subagent.control.runtime_observed" and not fb_exclusive:
            if _is_anthropic_model(inner.get("model_id") or inner.get("model")) or _usage_proves_exclusive(inner.get("usage")):
                fb_exclusive = True
        ev = pl.get("event") if isinstance(pl.get("event"), dict) else None
        if ev and not mc_exclusive and (ev.get("kind") or ev.get("type") or "") == "model_completed":
            if _is_anthropic_model(ev.get("model_id") or ev.get("model")) or _usage_proves_exclusive(ev.get("usage")):
                mc_exclusive = True
        if mc_exclusive and fb_exclusive:
            break
    return mc_exclusive, fb_exclusive


def _parse_muse_usage(usage, exclusive=False):
    """Return disjoint (fresh_in, out, cache_read, cache_write) from Muse usage."""
    if not isinstance(usage, dict):
        return 0, 0, 0, 0
    out_tok = max(0, safe_int(
        usage.get("output_tokens") if usage.get("output_tokens") is not None else usage.get("completion_tokens"), 0
    ))
    pt_det, in_det, has_ant_raw, has_oai_inc = _usage_key_flags(usage)
    ant_cr = max(0, safe_int(usage.get("cache_read_input_tokens"), 0))
    ant_cw = max(0, safe_int(usage.get("cache_creation_input_tokens"), 0))
    cw_raw = (
        usage.get("cache_write_tokens")
        if usage.get("cache_write_tokens") is not None
        else usage.get("cache_write_input_tokens")
    )
    norm_cw = max(0, safe_int(cw_raw, 0))

    # 1. Unambiguous Anthropic raw keys -> exclusive.
    if has_ant_raw and not has_oai_inc:
        fresh = max(0, safe_int(usage.get("input_tokens"), 0))
        return fresh, out_tok, ant_cr, ant_cw

    # 2. Unambiguous OpenAI inclusive keys -> inclusive.
    if has_oai_inc:
        raw_in = max(0, safe_int(
            usage.get("prompt_tokens") if usage.get("prompt_tokens") is not None else usage.get("input_tokens"), 0
        ))
        oai_cr = (
            max(0, safe_int(usage.get("cached_tokens"), 0))
            or max(0, safe_int(usage.get("cached_input_tokens"), 0))
            or max(0, safe_int(pt_det.get("cached_tokens"), 0))
            or max(0, safe_int(in_det.get("cached_tokens"), 0))
        )
        cr = oai_cr or max(0, safe_int(usage.get("cache_read_tokens"), 0)) or ant_cr
        cw = norm_cw or ant_cw
        return max(0, raw_in - cr - cw), out_tok, cr, cw

    # 3 & 4. Muse normalized keys: disambiguate via total_tokens, else consistent session-level mode.
    raw_in = max(0, safe_int(usage.get("input_tokens"), 0))
    cr = max(0, safe_int(usage.get("cache_read_tokens"), 0))
    cw = norm_cw
    tot_tok = safe_int(usage.get("total_tokens"), 0)
    if tot_tok > 0 and (cr + cw) > 0:
        if tot_tok == raw_in + out_tok:
            return max(0, raw_in - cr - cw), out_tok, cr, cw
        if tot_tok == raw_in + out_tok + cr + cw:
            return raw_in, out_tok, cr, cw
    fresh = raw_in if exclusive else max(0, raw_in - cr - cw)
    return fresh, out_tok, cr, cw


def extract_session(path, mtime=0.0):
    """Return (meta_dict, digest_dict) for one Muse session.jsonl."""
    sess_id = None
    parent_id = None
    child_ids = set()
    project = ""
    branch = ""
    commit = ""
    prompts = 0
    assistants = 0
    tools = Counter()
    errors = Counter()
    error_cats = Counter()
    languages = Counter()
    subagents = 0
    subagent_roles = Counter()
    skill_loads = set()
    skill_first_model_turn = {}
    skill_first_asst = {}
    hooks = HookTracker(tracks_skill_loads=True)
    mc_tracker, fb_tracker = ModelTurnTracker(), ModelTurnTracker()
    evidence_tracker = FailureEvidenceTracker()
    flow_tracker = FlowTracker()
    edited_files = set()
    batch_turn = 0
    call_tools, hook_tools, skill_calls = {}, {}, {}
    call_cmds, call_models = {}, {}
    msg_hours = Counter()
    fallback_hours = Counter()
    gaps = []
    started = {}
    read_seen = set()
    first_ep = None
    last_ep = None
    last_assistant_ep = None
    git_commits = 0
    git_pushes = 0
    model_turns = 0
    has_model_completed = False
    mc_tokens_fresh = mc_tokens_out = mc_cache_read = mc_cache_write = 0
    fb_tokens_fresh = fb_tokens_out = fb_cache_read = fb_cache_write = 0
    model_duration_ms = 0
    post_in = defaultdict(float)
    post_out = defaultdict(float)
    post_cr = defaultdict(float)
    post_cw = defaultdict(float)
    fb_post_in = defaultdict(float)
    fb_post_out = defaultdict(float)
    fb_post_cr = defaultdict(float)
    fb_post_cw = defaultdict(float)
    post_err = defaultdict(float)
    max_depth = 0

    user_prompts = []
    seen_user_msgs = set()
    interjection_reasons = Counter()
    interjection_by_skill = defaultdict(lambda: defaultdict(float))
    intent_classified = 0
    assistant_tail = []
    subagent_runs = []
    error_samples = []
    touched_files = []
    touched_seen = set()

    # Check path-based child detection (.../<parent>/subagent/<child>/session.jsonl)
    norm_parts = os.path.normpath(path).split(os.sep)
    if len(norm_parts) >= 4 and norm_parts[-3] == "subagent":
        parent_id = norm_parts[-4]

    mc_exclusive, fb_exclusive = _session_exclusive_modes(path)

    for rec in load_json_lines(path):
        ep = ts_to_epoch(rec.get("recorded_at"))
        if ep is not None:
            if first_ep is None or ep < first_ep:
                first_ep = ep
            if last_ep is None or ep > last_ep:
                last_ep = ep
        stream = rec.get("stream")
        if isinstance(stream, dict) and stream.get("id") and sess_id is None:
            sess_id = str(stream["id"])
        pt = rec.get("payload_type") or ""
        pl = rec.get("payload") if isinstance(rec.get("payload"), dict) else {}
        inner = pl.get("record") if isinstance(pl.get("record"), dict) else pl

        if pt == "runtime.user_intent.accepted":
            prompts += 1
            flow_tracker.note_user_prompt()
            raw_u = inner.get("text") or inner.get("prompt") or inner.get("content") or inner.get("message") or ""
            raw_u_str = str(raw_u) if raw_u else ""
            utxt = truncate_text(raw_u_str, 260)
            if prompts >= 2 and raw_u_str.strip():
                record_interjection(interjection_reasons, interjection_by_skill, raw_u_str, skill_loads)
                intent_classified += 1
            if utxt and utxt not in seen_user_msgs:
                seen_user_msgs.add(utxt)
                if len(user_prompts) < 8:
                    user_prompts.append(utxt)
            hr = epoch_to_utc_hour(ep)
            if hr is not None:
                msg_hours[str(hr)] += 1
            if last_assistant_ep is not None and ep is not None and ep > last_assistant_ep:
                gaps.append(round(ep - last_assistant_ep, 2))
                last_assistant_ep = None
        elif pt == "session.workspace_branch.observed":
            ws = inner.get("workspace_root")
            if isinstance(ws, str) and ws and not project:
                project = ws[:240]
            ref = inner.get("reference")
            if isinstance(ref, dict) and isinstance(ref.get("name"), str) and not branch:
                branch = ref["name"][:120]
            cm = inner.get("commit")
            if isinstance(cm, str) and cm and not commit:
                commit = cm[:40]
        elif pt == "runtime.session.metadata" and not project:
            ws = inner.get("workspace_root")
            if isinstance(ws, str) and ws:
                project = ws[:240]
        elif pt == "run.model.configured":
            mid = inner.get("model_id")
            if isinstance(mid, str) and mid:
                mc_tracker.set_model(mid[:60])
                fb_tracker.set_model(mid[:60])
        elif pt == "subagent.control.spawn_accepted":
            subagents += 1
            role = str(inner.get("role") or "")[:80]
            if role:
                subagent_roles[role] += 1
            try:
                d = int(inner.get("depth") or 0)
                if d > max_depth:
                    max_depth = d
            except (TypeError, ValueError):
                pass
            obj = truncate_text(inner.get("objective") or "", 180)
            if len(subagent_runs) < 12:
                subagent_runs.append({"role": role or "subagent", "objective": obj})
        elif pt == "subagent.control.child_session_bound":
            cid = inner.get("child_session_id")
            if isinstance(cid, str) and cid:
                child_ids.add(cid)
        elif pt == "subagent.control.result_ready":
            summ = truncate_text(inner.get("summary") or "", 200)
            errk = str(inner.get("error_kind") or "")
            if subagent_runs and "summary" not in subagent_runs[-1]:
                subagent_runs[-1]["summary"] = summ
                if errk:
                    subagent_runs[-1]["error_kind"] = errk
            elif len(subagent_runs) < 12 and (summ or errk):
                subagent_runs.append({"role": "subagent", "summary": summ, "error_kind": errk})
        elif pt == "subagent.control.runtime_observed":
            f_fresh, f_out, f_cr, f_cw = _parse_muse_usage(inner.get("usage"), exclusive=fb_exclusive)
            f_in = f_fresh + f_cr + f_cw
            fb_tokens_fresh += f_fresh
            fb_tokens_out += f_out
            fb_cache_read += f_cr
            fb_cache_write += f_cw
            fb_tracker.record_turn(
                str(inner.get("model_id") or inner.get("model") or ""),
                inp=f_in, out=f_out, cache_read=f_cr, cache_write=f_cw,
            )
            if skill_loads and (f_in or f_out):
                n_sk = float(len(skill_loads))
                for sk in skill_loads:
                    fb_post_in[sk] += f_in / n_sk
                    fb_post_out[sk] += f_out / n_sk
                    fb_post_cr[sk] += f_cr / n_sk
                    fb_post_cw[sk] += f_cw / n_sk
        elif pt == "tool_batch.effect.started":
            cid = inner.get("call_id")
            if cid:
                started[str(cid)] = str(inner.get("tool_name") or "unknown")
        elif pt == "tool_batch.effect.terminal":
            tcid = str(inner.get("call_id") or "")
            tool = started.get(tcid, "unknown")
            tcmd = call_cmds.get(tcid, "")
            tturn = max(assistants, model_turns, batch_turn)
            tools[tool] += 1
            outcome = inner.get("outcome")
            kind = outcome.get("kind") if isinstance(outcome, dict) else outcome
            err_txt = str(outcome) if outcome else str(kind)
            if kind == "completed":
                hooks.tool_ran()
                hooks.skill_loaded(skill_calls.get(tcid))
                mc_tracker.note_command_ok(tcid)
                fb_tracker.note_command_ok(tcid)
                evidence_tracker.record_success(tool, cmd=tcmd, turn=tturn)
                flow_tracker.record_tool_result(tcid, ok=True, epoch=ep)
            elif is_guard_block_text(err_txt):
                flow_tracker.record_tool_result(tcid, ok=False, guard_blocked=True, epoch=ep)
            else:
                # A call rejected by a guard hook is the guard working; hook_run_terminal records it.
                hooks.tool_ran()
                errors[tool] += 1
                mc_tracker.note_error()
                fb_tracker.note_error()
                mc_tracker.note_command_error(tcid)
                fb_tracker.note_command_error(tcid)
                flow_tracker.record_tool_result(tcid, ok=False, epoch=ep)
                if skill_loads:
                    share = 1.0 / float(len(skill_loads))
                    for sk in skill_loads:
                        post_err[sk] += share
                cat = categorize_error(tool, err_txt)
                error_cats[cat] += 1
                ev_err_txt = (
                    str(outcome.get("error") or outcome.get("message") or outcome.get("stderr") or err_txt)
                    if isinstance(outcome, dict)
                    else err_txt
                )
                evidence_tracker.record_failure(
                    tool, cat, cmd=tcmd, error_text=ev_err_txt,
                    model=call_models.get(tcid) or mc_tracker.active_model() or fb_tracker.active_model(),
                    turn=tturn,
                )
                if len(error_samples) < 8:
                    error_samples.append(f"{tool}: {truncate_text(err_txt, 140)}")

        # runtime.session nested events (user messages, tool args, hooks, skills, assistant text)
        ev = pl.get("event") if isinstance(pl.get("event"), dict) else None
        if ev:
            ek = ev.get("kind") or ev.get("type") or ""
            if ek == "model_user_messages":
                msgs = ev.get("messages")
                if isinstance(msgs, list):
                    for m in msgs:
                        raw_m = str(m or "")
                        txt = truncate_text(raw_m, 260)
                        if txt and txt not in seen_user_msgs:
                            seen_user_msgs.add(txt)
                            if len(seen_user_msgs) >= 2 and intent_classified == 0:
                                record_interjection(interjection_reasons, interjection_by_skill, raw_m, skill_loads)
                            if len(user_prompts) < 8:
                                user_prompts.append(txt)
                            hr = epoch_to_utc_hour(ep)
                            if hr is not None:
                                fallback_hours[str(hr)] += 1
            elif ek == "model_completed":
                has_model_completed = True
                model_turns += 1
                t_fresh, t_out, t_cr, t_cw = _parse_muse_usage(ev.get("usage"), exclusive=mc_exclusive)
                t_in = t_fresh + t_cr + t_cw
                mc_tokens_fresh += t_fresh
                mc_tokens_out += t_out
                mc_cache_read += t_cr
                mc_cache_write += t_cw
                mc_tracker.record_turn(
                    str(ev.get("model_id") or ev.get("model") or ""),
                    inp=t_in, out=t_out, cache_read=t_cr, cache_write=t_cw,
                )
                model_duration_ms += max(0, safe_int(ev.get("duration_ms"), 0))
                if skill_loads and (t_in or t_out):
                    n_sk = float(len(skill_loads))
                    for sk in skill_loads:
                        post_in[sk] += t_in / n_sk
                        post_out[sk] += t_out / n_sk
                        post_cr[sk] += t_cr / n_sk
                        post_cw[sk] += t_cw / n_sk
            elif ek == "assistant_message_committed":
                assistants += 1
                if ep is not None:
                    last_assistant_ep = ep
                txt = truncate_text(ev.get("text") or "", 280)
                if txt:
                    assistant_tail.append(txt)
                    if len(assistant_tail) > 3:
                        assistant_tail.pop(0)
            elif ek == "skill_read_observed":
                sk = canon_skill(ev.get("skill_id") or "")
                if sk:
                    hooks.skill_loaded(sk)
                    skill_loads.add(sk)
                    skill_first_model_turn.setdefault(sk, max(1, model_turns))
                    skill_first_asst.setdefault(sk, assistants)
            elif ek == "hook_run_started":
                held = ev.get("held_call") if isinstance(ev.get("held_call"), dict) else {}
                run_id = str(ev.get("run_id") or "")
                held_id = str(held.get("tool_call_id") or "")
                if run_id and held_id:
                    hook_tools[run_id] = call_tools.get(held_id, "")
            elif ek == "hook_run_terminal":
                run_id = str(ev.get("run_id") or "")
                hooks.muse_event(ev, ep, turn=batch_turn or None, trigger=hook_tools.get(run_id, "") if run_id else "")
            elif ek == "context_compaction_installed":
                hooks.note_compaction()
            elif ek == "assistant_tool_calls_committed":
                batch_turn += 1
                flow_tracker.note_turn(batch_turn)
                tcalls = ev.get("tool_calls")
                for tc in (tcalls if isinstance(tcalls, list) else []):
                    if not isinstance(tc, dict):
                        continue
                    tname = str(tc.get("name") or "")
                    cid = str(tc.get("call_id") or "")
                    args = tc.get("args")
                    if cid:
                        call_tools[cid] = (command_families(_extract_cmd_from_args(args)) or tname) if tname in ("bash", "run_command", "shell") else tname
                        call_models[cid] = mc_tracker.active_model() or fb_tracker.active_model()
                    if tname == "read_skill":
                        if not cid or cid not in read_seen:
                            if cid:
                                read_seen.add(cid)
                            sk = _skill_from_read_skill(args)
                            if sk:
                                if cid:
                                    skill_calls[cid] = sk
                                skill_loads.add(sk)
                                skill_first_model_turn.setdefault(sk, max(1, model_turns))
                                skill_first_asst.setdefault(sk, assistants)
                    elif tname in ("read_file", "edit_file", "write_file", "apply_patch", "patch"):
                        fp = _extract_path_from_args(args)
                        if fp:
                            if tname != "read_file":
                                edited_files.add(fp)
                                flow_tracker.record_edit_attempt(cid, fp, tool_name=tname, turn=batch_turn, epoch=ep)
                            sk = skill_from_read_path(tname, fp, read_tools=("read_file",))
                            if sk:
                                if cid:
                                    skill_calls[cid] = sk
                                skill_loads.add(sk)
                                skill_first_model_turn.setdefault(sk, max(1, model_turns))
                                skill_first_asst.setdefault(sk, assistants)
                            lang = lang_from_path(fp)
                            if lang:
                                languages[lang] += 1
                            if fp not in touched_seen and len(touched_files) < 15:
                                touched_seen.add(fp)
                                touched_files.append(fp[-120:])
                    elif tname in ("bash", "run_command", "shell"):
                        cmd = _extract_cmd_from_args(args)
                        if cmd:
                            mc_tracker.record_command(cmd, tool_use_id=cid, epoch=ep)
                            fb_tracker.record_command(cmd, tool_use_id=cid, epoch=ep)
                            flow_tracker.record_shell_command(cid, cmd, turn=batch_turn, epoch=ep)
                            if cid:
                                call_cmds[cid] = cmd
                        if re.search(r"\bgit\s+commit\b", cmd):
                            git_commits += 1
                        if re.search(r"\bgit\s+push\b", cmd):
                            git_pushes += 1

    if not sess_id:
        sess_id = os.path.basename(os.path.dirname(path))
    if prompts == 0 and user_prompts:
        prompts = len(user_prompts)
        if not msg_hours:
            msg_hours.update(fallback_hours)
    error_cats.update(hooks.error_categories())
    error_samples = hooks.samples + error_samples
    dur_min = round((last_ep - first_ep) / 60.0, 2) if (first_ep and last_ep and last_ep >= first_ep) else 0.0
    if has_model_completed:
        tokens_fresh, tokens_out = mc_tokens_fresh, mc_tokens_out
        tokens_cache_read, tokens_cache_write = mc_cache_read, mc_cache_write
        attr_in, attr_out, attr_cr, attr_cw = post_in, post_out, post_cr, post_cw
    else:
        tokens_fresh, tokens_out = fb_tokens_fresh, fb_tokens_out
        tokens_cache_read, tokens_cache_write = fb_cache_read, fb_cache_write
        attr_in, attr_out, attr_cr, attr_cw = fb_post_in, fb_post_out, fb_post_cr, fb_post_cw
    turns_after_skill_load = {
        sk: (
            max(1, model_turns - skill_first_model_turn.get(sk, 1) + 1)
            if model_turns > 0
            else max(1, assistants - skill_first_asst.get(sk, 0))
        )
        for sk in sorted(skill_loads)
    }

    routing_meta = finalize_routing_meta(
        mc_tracker if has_model_completed else fb_tracker,
        tools=tools, errors=errors, edited_files=edited_files,
        prompts=user_prompts, interjection_reasons=interjection_reasons, subagents=subagents,
        error_categories=error_cats, base_branch=branch, base_commit=commit,
        assistant_turns=max(assistants, model_turns),
    )
    meta = {
        "meta_version": META_SCHEMA_VERSION,
        "id": sess_id,
        "harness": "muse",
        "source_path": path,
        "source_mtime": mtime,
        "project": project,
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
        "max_depth": max_depth,
        "parent_session": parent_id,
        "child_sessions": sorted(child_ids),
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
        "model_duration_ms": model_duration_ms,
        "turns_after_skill_load": turns_after_skill_load,
        "post_load_attribution": {
            sk: {
                "tokens_in": round(attr_in[sk], 2),
                "tokens_out": round(attr_out[sk], 2),
                "tokens_cache_read": round(attr_cr[sk], 2),
                "tokens_cache_write": round(attr_cw[sk], 2),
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
        "harness": "muse",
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
