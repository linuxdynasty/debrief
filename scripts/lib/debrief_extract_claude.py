#!/usr/bin/env python3
"""Claude Code transcript extractor + native ~/.claude/usage-data/facets importer."""
import os
import re
from collections import Counter, defaultdict
from pathlib import Path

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
    read_json,
    record_interjection,
    safe_int,
    session_models_from_tokens_by_model,
    skill_from_path,
    skill_from_read_path,
    truncate_text,
    ts_to_epoch,
    validate_facet,
)
from debrief_evidence import FailureEvidenceTracker
from debrief_flow import FlowTracker
from debrief_hook_causes import command_families
from debrief_hook_health import HookTracker
from debrief_routing import ModelTurnTracker, clean_model_name, finalize_routing_meta


def _claude_config_dir():
    override = (os.environ.get("CLAUDE_CONFIG_DIR") or "").strip()
    if override:
        return os.path.abspath(os.path.expanduser(override))
    return os.path.expanduser("~/.claude")


def default_roots():
    return [os.path.join(_claude_config_dir(), "projects")]


def default_claude_facets_dir():
    return os.path.join(_claude_config_dir(), "usage-data", "facets")


def _load_team_config(team_id):
    """Safely read ~/.claude/teams/<team>/config.json with path-traversal protection."""
    tid = str(team_id or "").strip()
    if not tid or tid in (".", "..") or "/" in tid or "\\" in tid or "\x00" in tid:
        return None
    teams_dir = os.path.realpath(os.path.join(_claude_config_dir(), "teams"))
    cfg_path = os.path.realpath(os.path.join(teams_dir, tid, "config.json"))
    if not cfg_path.startswith(teams_dir + os.sep):
        return None
    return read_json(cfg_path)


def _resolve_team_lead(cfg):
    """Extract lead session ID from a Claude team config.json dict, if present."""
    if not isinstance(cfg, dict):
        return ""
    for key in ("leadSessionId", "lead_session_id", "lead_session", "teamLeadSessionId"):
        val = cfg.get(key)
        if isinstance(val, str) and val.strip():
            return val.strip()[:120]
    lead_agent = str(cfg.get("leadAgentId") or cfg.get("lead_agent_id") or "").strip()
    for mem in (cfg.get("members") if isinstance(cfg.get("members"), list) else []):
        if not isinstance(mem, dict):
            continue
        role = str(mem.get("role") or mem.get("agentType") or "").strip().lower()
        aid = str(mem.get("agentId") or mem.get("id") or "").strip()
        if mem.get("isLead") is True or role in ("lead", "leader", "coordinator", "team-lead") or (lead_agent and aid == lead_agent):
            for key in ("sessionId", "session_id"):
                val = mem.get(key)
                if isinstance(val, str) and val.strip():
                    return val.strip()[:120]
    return ""


def discover(roots, since_epoch):
    """Yield (path, mtime) for Claude *.jsonl transcripts newer than since_epoch."""
    out = []
    for root in roots:
        if not os.path.isdir(root):
            continue
        for dp, _, fns in os.walk(root):
            norm_dp = dp.replace("\\", "/")
            if "/.system_generated" in norm_dp or "/subagent/" in norm_dp or "/agent-transcripts" in norm_dp:
                continue
            for fn in fns:
                if not fn.endswith(".jsonl") or fn.startswith("rollout-") or fn in (
                    "journal.jsonl",
                    "session.jsonl",
                    "transcript.jsonl",
                    "transcript_full.jsonl",
                    "history.jsonl",
                ):
                    continue
                p = os.path.join(dp, fn)
                try:
                    mt = os.path.getmtime(p)
                except OSError:
                    continue
                if since_epoch and mt < since_epoch:
                    continue
                out.append((p, mt))
    out.sort(key=lambda x: x[1], reverse=True)
    return out


def _parent_from_path(path):
    """Detect <parent-id> under .../<parent-id>/subagents/**/agent-*.jsonl at any depth."""
    parts = Path(os.path.normpath(path)).parts
    for i in range(len(parts) - 2, 0, -1):
        if parts[i] == "subagents":
            cand = parts[i - 1]
            if cand and cand not in ("/", os.sep, ".", ".."):
                return cand
    return None


def _project_from_path(path):
    parts = Path(os.path.normpath(path)).parts
    for i in range(2, len(parts) - 1):
        if parts[i] == "subagents":
            cand = parts[i - 2]
            if cand and cand not in ("/", os.sep, ".", ".."):
                return cand
    return os.path.basename(os.path.dirname(path))


def import_native_claude_facets(facets_dir=None):
    """Load native ~/.claude/usage-data/facets/*.json into canonical facet dicts."""
    fdir = facets_dir or default_claude_facets_dir()
    imported = {}
    if not os.path.isdir(fdir):
        return imported
    for fn in os.listdir(fdir):
        if not fn.endswith(".json"):
            continue
        p = os.path.join(fdir, fn)
        raw = read_json(p)
        if not raw:
            continue
        sid = str(raw.get("session_id") or os.path.splitext(fn)[0]).strip()
        sat = "likely_satisfied"
        sc = raw.get("user_satisfaction_counts")
        if isinstance(sc, dict) and sc:
            scored = [(str(k), safe_int(v, 0)) for k, v in sc.items()]
            scored = [kv for kv in scored if kv[1] > 0]
            if scored:
                sat = max(scored, key=lambda kv: kv[1])[0]
        try:
            mt = os.path.getmtime(p)
        except OSError:
            mt = 0.0
        cand = {
            "session_id": sid,
            "harness": "claude",
            "source_mtime": mt,
            "underlying_goal": raw.get("underlying_goal") or "",
            "goal_categories": raw.get("goal_categories") or {},
            "outcome": raw.get("outcome") or "unclear",
            "session_type": raw.get("session_type") or "single_task",
            "friction_counts": raw.get("friction_counts") or {},
            "friction_detail": raw.get("friction_detail") or "",
            "primary_success": raw.get("primary_success") or "none",
            "satisfaction": sat,
            "brief_summary": raw.get("brief_summary") or "",
            "imported_from": "claude-native-facets",
        }
        norm, err = validate_facet(cand)
        if not err and norm:
            imported[sid] = norm
    return imported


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


# User-role records the harness generates itself: slash-command records,
# hook feedback, delivery notices, goal check-ins, teammate relays, task
# notifications, skill-load reminders, context summaries, injected skill
# bodies. None of these is the owner interjecting.
_SYSTEM_TURN_MARKERS = (
    "Base directory for this skill:",
    "local-command",
    "<command-",
    "Stop hook feedback",
    "Cross-session delivery",
    "Goal check-in",
    "session-scoped Stop hook",
    "Another Claude session sent a message",
    "was loaded earlier",
    "is already loaded above",
    "<task-notification>",
    "continued from a previous conversation",
    "<artifact-",
    "<bash-input>",
)


_BASE_DIR_SKILL_RE = re.compile(r"Base directory for this skill:\s*([^\r\n]+)")
_COMMAND_NAME_RE = re.compile(r"<command-name>\s*/?([A-Za-z0-9_.:-]+)\s*</command-name>")
_CLAUDE_BUILTIN_COMMANDS = frozenset({
    "add-dir", "agents", "bashes", "bug", "chrome", "clear", "compact", "config", "context", "copy",
    "cost", "desktop", "doctor", "effort", "exit", "export", "extra-usage", "fast", "feedback", "help",
    "hooks", "ide", "init", "insights", "install-github-app", "keybindings", "login", "logout", "mcp",
    "memory", "model", "output-style", "passes", "permissions", "plan", "plugin", "pr-comments", "quit",
    "rate-limit-options", "release-notes", "remote-control", "rename", "resume", "review", "rewind",
    "sandbox", "security-review", "stats", "status", "stickers", "tasks", "terminal-setup", "theme",
    "todos", "upgrade", "usage", "vim", "voice",
})


def _extract_user_skill_loads(text):
    """Extract observed skill loads from Claude skill injections or non-builtin slash commands."""
    if not text:
        return []
    found, seen = [], set()
    if "Base directory for this skill:" in text:
        for m in _BASE_DIR_SKILL_RE.finditer(text):
            raw = m.group(1).strip().strip("\"'`").replace("\\", "/").rstrip("/")
            sk = skill_from_path(raw)
            if not sk and raw:
                tail = raw.rsplit("/", 1)[-1]
                if tail.lower() not in ("", ".", "..", "skill", "skills"):
                    sk = canon_skill(tail)
            if sk and sk not in seen:
                seen.add(sk)
                found.append(sk)
    if "<command-name>" in text:
        for m in _COMMAND_NAME_RE.finditer(text):
            raw_cmd = m.group(1).strip()
            if not raw_cmd or raw_cmd.lower() in _CLAUDE_BUILTIN_COMMANDS:
                continue
            sk = canon_skill(raw_cmd)
            if sk and sk not in seen:
                seen.add(sk)
                found.append(sk)
    return found


def _is_owner_turn(rec, text, has_tool_result):
    """True when a user-role record is the owner's own turn (issue #77).

    System turnOrigin/promptSource always excludes; otherwise known
    harness-generated shapes are excluded by marker. Unmarked,
    unattributed turns count: new notice formats inflate until listed
    in _SYSTEM_TURN_MARKERS.
    """
    if not text or has_tool_result:
        return False
    if rec.get("turnOrigin") in ("task_notification", "system"):
        return False
    if rec.get("promptSource") == "system":
        return False
    if any(m in text for m in _SYSTEM_TURN_MARKERS):
        return False
    return True


def extract_session(path, mtime=0.0):
    """Return (meta_dict, digest_dict) for one Claude JSONL transcript."""
    sess_id = os.path.splitext(os.path.basename(path))[0]
    parent_id = _parent_from_path(path)
    project = _project_from_path(path)
    branch = ""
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
    use_id_to_tool = {}
    use_id_to_turn = {}
    use_id_to_cmd = {}
    use_id_to_model = {}
    assistant_turn = 0
    seen_mids = set()
    counted_mids = set()
    seen_any_model = False
    flushed_usage = {}
    pending_msg = None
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

    def _flush_pending():
        nonlocal pending_msg, tokens_fresh, tokens_out, tokens_cache_read, tokens_cache_write
        if pending_msg is None:
            return
        mid = pending_msg["mid"]
        mdl = pending_msg["mdl"]
        f = pending_msg["fresh"]
        cr = pending_msg["cr"]
        cw = pending_msg["cw"]
        out = pending_msg["out"]
        turn_counted = pending_msg["turn_counted"]
        pending_msg = None
        if not turn_counted and (clean_model_name(mdl) or (not mdl and seen_any_model)):
            model_tracker.record_turn(mdl, count_turn=True)
            if mid:
                counted_mids.add(mid)
        if mid:
            pf, pcr, pcw, po = flushed_usage.get(mid, (0, 0, 0, 0))
            df = max(0, f - pf)
            dcr = max(0, cr - pcr)
            dcw = max(0, cw - pcw)
            do = max(0, out - po)
            flushed_usage[mid] = (max(f, pf), max(cr, pcr), max(cw, pcw), max(out, po))
        else:
            df, dcr, dcw, do = f, cr, cw, out
        turn_in = df + dcr + dcw
        if not (turn_in or do):
            return
        tokens_fresh += df
        tokens_cache_read += dcr
        tokens_cache_write += dcw
        tokens_out += do
        model_tracker.record_turn(
            mdl, inp=turn_in, out=do, cache_read=dcr, cache_write=dcw, count_turn=False,
        )
        if skill_loads:
            n_sk = float(len(skill_loads))
            for sk in skill_loads:
                post_in[sk] += turn_in / n_sk
                post_out[sk] += do / n_sk
                post_cr[sk] += dcr / n_sk
                post_cw[sk] += dcw / n_sk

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
    bash_family, skill_uses = {}, {}
    touched_files = []
    touched_seen = set()
    team_id = ""
    created_team = False

    for rec in load_json_lines(path):
        if not parent_id and (rec.get("isSidechain") is True or sess_id.startswith("agent-")):
            rec_sid = rec.get("sessionId")
            if isinstance(rec_sid, str):
                rec_sid = rec_sid.strip()[:120]
                if rec_sid and rec_sid != sess_id:
                    parent_id = rec_sid
        if not team_id:
            tn = rec.get("teamName") or rec.get("team_name")
            if isinstance(tn, str) and tn.strip():
                team_id = tn.strip()[:80]
        gb = rec.get("gitBranch")
        if isinstance(gb, str) and gb.strip():
            gb_s = gb.strip()[:120]
            if not branch or (branch == "HEAD" and gb_s != "HEAD"):
                branch = gb_s
        ep = ts_to_epoch(rec.get("timestamp"))
        if ep is not None:
            if first_ep is None or ep < first_ep:
                first_ep = ep
            if last_ep is None or ep > last_ep:
                last_ep = ep
        rtype = rec.get("type") or ""
        if rtype == "system" and rec.get("subtype") == "compact_boundary":
            hooks.note_compaction()
        if isinstance(rec.get("attachment"), dict):
            att = rec["attachment"]
            att_uid = str(att.get("toolUseID") or "")
            hooks.claude_attachment(
                att, ep, turn=use_id_to_turn.get(att_uid, assistant_turn),
                trigger=bash_family.get(att_uid) or use_id_to_tool.get(att_uid, ""),
            )
        if rtype == "assistant":
            msg = rec.get("message") if isinstance(rec.get("message"), dict) else {}
            raw_mid = msg.get("id") if (isinstance(msg.get("id"), str) and msg.get("id").strip()) else rec.get("requestId")
            mid = raw_mid.strip() if isinstance(raw_mid, str) else ""
            if pending_msg is not None and (not mid or mid != pending_msg["mid"]):
                _flush_pending()
            is_new_turn = not mid or mid not in seen_mids
            if is_new_turn:
                assistants += 1
                assistant_turn += 1
                flow_tracker.note_turn(assistant_turn)
                if mid:
                    seen_mids.add(mid)
            if ep is not None:
                last_assistant_ep = ep
            mdl = msg.get("model")
            mdl_s = mdl.strip() if isinstance(mdl, str) else ""
            cleaned_mdl = clean_model_name(mdl_s)
            usage = msg.get("usage") if isinstance(msg.get("usage"), dict) else {}
            inp_tok = max(0, safe_int(usage.get("input_tokens"), 0))
            cw_tok = max(0, safe_int(usage.get("cache_creation_input_tokens"), 0))
            cr_tok = max(0, safe_int(usage.get("cache_read_input_tokens"), 0))
            out_tok = max(0, safe_int(usage.get("output_tokens"), 0))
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
                pending_msg["fresh"] = max(pending_msg["fresh"], inp_tok)
                pending_msg["cr"] = max(pending_msg["cr"], cr_tok)
                pending_msg["cw"] = max(pending_msg["cw"], cw_tok)
                pending_msg["out"] = max(pending_msg["out"], out_tok)
            else:
                turn_counted = bool(mid and mid in counted_mids)
                if not turn_counted and cleaned_mdl:
                    model_tracker.record_turn(cleaned_mdl, count_turn=True)
                    seen_any_model = True
                    turn_counted = True
                    if mid:
                        counted_mids.add(mid)
                pending_msg = {
                    "mid": mid,
                    "mdl": cleaned_mdl or mdl_s,
                    "fresh": inp_tok,
                    "cr": cr_tok,
                    "cw": cw_tok,
                    "out": out_tok,
                    "turn_counted": turn_counted,
                }
            txt_parts = []
            blocks = msg.get("content")
            for block in (blocks if isinstance(blocks, list) else []):
                if not isinstance(block, dict):
                    continue
                btype = block.get("type")
                if btype == "text" and isinstance(block.get("text"), str):
                    txt_parts.append(block["text"])
                elif btype == "tool_use" and block.get("name"):
                    tname = str(block["name"])
                    tools[tname] += 1
                    uid = str(block.get("id") or "")
                    if uid:
                        use_id_to_tool[uid] = tname
                        use_id_to_turn[uid] = assistant_turn
                        use_id_to_model[uid] = cleaned_mdl or model_tracker.active_model()
                    inp = block.get("input") if isinstance(block.get("input"), dict) else {}
                    if tname in ("Agent", "Task"):
                        subagents += 1
                        role = str(inp.get("subagent_type") or "subagent")[:80]
                        subagent_roles[role] += 1
                        if not team_id:
                            tn = inp.get("team_name") or inp.get("teamName")
                            if isinstance(tn, str) and tn.strip():
                                team_id = tn.strip()[:80]
                        if len(subagent_runs) < 10:
                            subagent_runs.append({
                                "role": role,
                                "objective": truncate_text(inp.get("description") or inp.get("prompt") or "", 160),
                            })
                    elif tname == "TeamCreate":
                        tn = inp.get("team_name") or inp.get("teamName") or inp.get("name")
                        if isinstance(tn, str) and tn.strip():
                            team_id = tn.strip()[:80]
                        created_team = True
                    elif tname == "Skill":
                        sk = canon_skill(inp.get("skill") or "")
                        if sk:
                            if uid:
                                skill_uses[uid] = sk
                            skill_loads.add(sk)
                            skill_first_turn.setdefault(sk, assistants)
                    elif tname in ("Read", "Edit", "Write", "MultiEdit", "NotebookEdit"):
                        fp = str(inp.get("file_path") or inp.get("notebook_path") or "")
                        if fp:
                            if tname != "Read":
                                edited_files.add(fp)
                                flow_tracker.record_edit_attempt(uid, fp, tool_name=tname, turn=assistant_turn, epoch=ep)
                            sk = skill_from_read_path(tname, fp, read_tools=("read",))
                            if sk:
                                if uid:
                                    skill_uses[uid] = sk
                                skill_loads.add(sk)
                                skill_first_turn.setdefault(sk, assistants)
                            lang = lang_from_path(fp)
                            if lang:
                                languages[lang] += 1
                            if fp not in touched_seen and len(touched_files) < 15:
                                touched_seen.add(fp)
                                touched_files.append(fp[-120:])
                    elif tname == "Bash":
                        cmd = str(inp.get("command") or "")
                        if cmd:
                            model_tracker.record_command(cmd, tool_use_id=uid, epoch=ep)
                            flow_tracker.record_shell_command(uid, cmd, turn=assistant_turn, epoch=ep)
                        if uid:
                            bash_family[uid] = command_families(cmd)
                            if cmd:
                                use_id_to_cmd[uid] = cmd
                        if re.search(r"\bgit\s+commit\b", cmd):
                            git_commits += 1
                        if re.search(r"\bgit\s+push\b", cmd):
                            git_pushes += 1
            if not mid:
                _flush_pending()
            joined = truncate_text(" ".join(txt_parts), 280)
            if joined:
                assistant_tail.append(joined)
                if len(assistant_tail) > 3:
                    assistant_tail.pop(0)
        elif rtype == "user":
            _flush_pending()
            msg = rec.get("message") if isinstance(rec.get("message"), dict) else {}
            content = msg.get("content") or []
            user_txt = ""
            has_tool_result = False
            if isinstance(content, str):
                user_txt = content
            elif isinstance(content, list):
                tparts = [
                    b["text"]
                    for b in content
                    if isinstance(b, dict) and b.get("type") == "text" and isinstance(b.get("text"), str)
                ]
                user_txt = "\n".join(tparts)
                has_tool_result = any(
                    isinstance(block, dict) and block.get("type") == "tool_result" for block in content
                )
                for block in content:
                    if not isinstance(block, dict) or block.get("type") != "tool_result":
                        continue
                    tuid = str(block.get("tool_use_id") or "")
                    etxt = _block_text(block.get("content")) if block.get("is_error") else ""
                    # A call rejected by a guard hook is the guard working, not a tool error.
                    if block.get("is_error") and hooks.claude_tool_error(
                        etxt, ep, turn=use_id_to_turn.get(tuid, assistant_turn), call_id=tuid,
                        trigger=bash_family.get(tuid) or use_id_to_tool.get(tuid, ""),
                    ):
                        flow_tracker.record_tool_result(tuid, ok=False, guard_blocked=True, epoch=ep)
                        continue
                    hooks.tool_ran()
                    tool = use_id_to_tool.get(tuid, "unknown")
                    tcmd = use_id_to_cmd.get(tuid, "")
                    tturn = use_id_to_turn.get(tuid, assistants)
                    if not block.get("is_error"):
                        hooks.skill_loaded(skill_uses.get(tuid))
                        model_tracker.note_command_ok(tuid)
                        evidence_tracker.record_success(tool, cmd=tcmd, turn=tturn)
                        flow_tracker.record_tool_result(tuid, ok=True, epoch=ep)
                    if block.get("is_error"):
                        flow_tracker.record_tool_result(tuid, ok=False, epoch=ep)
                        errors[tool] += 1
                        model_tracker.note_error()
                        model_tracker.note_command_error(tuid)
                        if skill_loads:
                            share = 1.0 / float(len(skill_loads))
                            for sk in skill_loads:
                                post_err[sk] += share
                        cat = categorize_error(tool, etxt)
                        error_cats[cat] += 1
                        evidence_tracker.record_failure(
                            tool, cat, cmd=tcmd, error_text=etxt,
                            model=use_id_to_model.get(tuid) or model_tracker.active_model(),
                            turn=tturn,
                        )
                        if len(error_samples) < 8:
                            error_samples.append(f"{tool}: {truncate_text(etxt, 140)}")
            for sk in _extract_user_skill_loads(user_txt):
                hooks.skill_loaded(sk)
                skill_loads.add(sk)
                skill_first_turn.setdefault(sk, max(1, assistants))
            clean_u = truncate_text(user_txt, 260)
            if _is_owner_turn(rec, clean_u, has_tool_result):
                prompts += 1
                flow_tracker.note_user_prompt()
                if prompts >= 2 and user_txt.strip():
                    record_interjection(interjection_reasons, interjection_by_skill, user_txt, skill_loads)
                hr = epoch_to_utc_hour(ep)
                if hr is not None:
                    msg_hours[str(hr)] += 1
                if last_assistant_ep is not None and ep is not None and ep > last_assistant_ep:
                    gaps.append(round(ep - last_assistant_ep, 2))
                    last_assistant_ep = None
                if len(user_prompts) < 8:
                    user_prompts.append(clean_u)

    _flush_pending()

    team_lead = ""
    is_team_lead = False
    if team_id:
        lead_sid = _resolve_team_lead(_load_team_config(team_id))
        if lead_sid:
            team_lead = lead_sid
            if lead_sid == sess_id:
                is_team_lead = True
            elif not parent_id:
                parent_id = lead_sid
        elif created_team:
            is_team_lead = True
            team_lead = sess_id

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
        "harness": "claude",
        "source_path": path,
        "source_mtime": mtime,
        "project": project,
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
        "team_id": team_id,
        "team_lead": team_lead,
        "is_team_lead": is_team_lead,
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
        "session_id": sess_id,
        "harness": "claude",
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
