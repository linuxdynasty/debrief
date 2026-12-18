#!/usr/bin/env python3
"""Humanized two-sided coaching playbook, session health outliers, and model/cache telemetry."""
import os
import re
from collections import Counter

from debrief_common import canon_skill, read_json, safe_float, safe_int, safe_key, truncate_text
from debrief_evidence import _redact_secrets_and_paths, sanitize_command, sanitize_error_reason
from debrief_format import fmt_tokens as _fmt_tok, html_escape as _e
from debrief_hook_report import hook_coaching_cards
from debrief_insights import INTERJECTION_LABELS, _SYNTHETIC_REPOS, normalize_repo_name

_FOOTPRINT_LIGHT_B = 15_360   # 15 KB (~3.8K tokens)
_FOOTPRINT_HEAVY_B = 51_200   # 50 KB (~12.8K tokens)
_SLUG_RE = re.compile(r"[^a-zA-Z0-9_-]+")
_SYS_REMINDER_RE = re.compile(r"<system-reminder>.*?(?:</system-reminder>|$)", re.S | re.I)


def _median(vals):
    if not vals:
        return 0.0
    s = sorted(vals)
    n = len(s)
    mid = n // 2
    return float(s[mid]) if (n % 2 == 1) else (float(s[mid - 1]) + float(s[mid])) / 2.0


def _fmt_kb(b):
    kb = safe_float(b, 0.0) / 1024.0
    return f"{kb:.1f} KB" if kb < 100 else f"{kb:.0f} KB"


def _fmt_dur(minutes):
    m = safe_float(minutes, 0.0)
    if m >= 120:
        return f"{m / 60.0:.1f}h"
    if m >= 1:
        return f"{m:.0f}m"
    return "<1m"


def _sanitize_snippet(text, limit=180):
    s = _SYS_REMINDER_RE.sub(" ", str(text or ""))
    s = re.sub(r"\s+", " ", s).strip()
    if not s:
        return ""
    return truncate_text(_redact_secrets_and_paths(s), limit)


def _outlier_details(m, skill_sizes, facets, digests_dir):
    """Build sanitized drill-down payloads (skills, errors, prompts) for one top outlier."""
    harness = str(m.get("harness") or "unknown")
    full_id = str(m.get("id") or "")
    key = safe_key(harness, full_id) if full_id else ""
    raw_skills = [canon_skill(s) for s in (m.get("skill_loads") or []) if canon_skill(s)]
    uniq_skills = sorted(set(raw_skills))
    sk_detail = [
        {"skill": s, "bytes": safe_int(skill_sizes[s], 0) if (skill_sizes and s in skill_sizes) else None}
        for s in uniq_skills
    ]
    sk_detail.sort(key=lambda x: (-(x["bytes"] if x["bytes"] is not None else -1), x["skill"]))
    sk_bytes = sum(x["bytes"] for x in sk_detail if x["bytes"] is not None)
    sk_sized = sum(1 for x in sk_detail if x["bytes"] is not None)

    err_cats = sorted(
        ((str(k), safe_int(v, 0)) for k, v in (m.get("error_categories") or {}).items() if safe_int(v, 0) > 0),
        key=lambda kv: (-kv[1], kv[0]),
    )
    err_tools = sorted(
        ((str(k), safe_int(v, 0)) for k, v in (m.get("errors") or {}).items() if safe_int(v, 0) > 0),
        key=lambda kv: (-kv[1], kv[0]),
    )
    fe_rows = []
    for fe in (m.get("failure_evidence") or []):
        if not isinstance(fe, dict) or safe_int(fe.get("count"), 0) <= 0:
            continue
        cnt = safe_int(fe.get("count"), 0)
        rec = min(cnt, max(0, safe_int(fe.get("recovered"), 0)))
        fe_rows.append({
            "command": sanitize_command(fe.get("command") or fe.get("tool") or "", max_len=90),
            "category": str(fe.get("category") or "Other"),
            "reason": sanitize_error_reason(fe.get("reason") or "", max_len=140),
            "count": cnt,
            "recovered": rec,
        })
    fe_rows.sort(key=lambda x: (-x["count"], x["command"]))

    ij = sorted(
        ((str(k), safe_int(v, 0)) for k, v in (m.get("interjection_reasons") or {}).items() if safe_int(v, 0) > 0),
        key=lambda kv: (-kv[1], kv[0]),
    )
    facet = (facets or {}).get(key) if key else None
    goal_raw = ""
    if isinstance(facet, dict):
        goal_raw = facet.get("brief_summary") or facet.get("underlying_goal") or ""
    goal_summary = _sanitize_snippet(goal_raw, limit=220)

    prompt_samples = []
    if digests_dir and key and os.path.isdir(digests_dir):
        dig = read_json(os.path.join(digests_dir, key + ".json"))
        if isinstance(dig, dict):
            for p in (dig.get("user_prompts") or [])[:6]:
                sp = _sanitize_snippet(p, limit=180)
                if sp:
                    prompt_samples.append(sp)
            if not fe_rows:
                for es in (dig.get("error_samples") or [])[:6]:
                    se = sanitize_error_reason(es, max_len=140)
                    if se:
                        fe_rows.append({"command": "", "category": "Error", "reason": se, "count": 1, "recovered": 0})
    return {
        "skill_bytes": sk_bytes,
        "skill_sized_count": sk_sized,
        "skills_detail": sk_detail,
        "error_categories": dict(err_cats[:6]),
        "error_tools": dict(err_tools[:6]),
        "failure_samples": fe_rows[:8],
        "interjection_reasons": dict(ij),
        "goal_summary": goal_summary,
        "prompt_samples": prompt_samples,
    }


def session_health_stats(metas, skill_costs, skill_sizes=None, facets=None, digests_dir=None):
    """Compute skill context footprint, model mix, cache efficiency, and runaway outliers with drill-downs."""
    stack_buckets = {
        "0 skills": 0,
        "1-2 skills (focused)": 0,
        "3-5 skills (busy)": 0,
        "6+ skills (bloated)": 0,
    }
    fp_order = (
        "0 KB (no skills)",
        "< 15 KB (~<4K tok)",
        "15-50 KB (~4-12K tok)",
        "50+ KB (~12K+ tok)",
        "Size partial/unknown",
    )
    fp_acc = {lbl: {"sessions": 0, "skills": [], "kb": [], "tokens": [], "errors": []} for lbl in fp_order}
    sk_sizes = {canon_skill(k): safe_int(v, 0) for k, v in (skill_sizes or {}).items() if canon_skill(k)}
    loaded_skill_counts = Counter()
    models = Counter()
    outliers = []
    bloated_cnt = 0
    heavy_fp_cnt = 0
    mega_tok_cnt = 0
    high_err_cnt = 0
    any_sized_session = False

    meta_list = list(metas.values()) if isinstance(metas, dict) else list(metas or [])
    for m in meta_list:
        raw_sk = [canon_skill(s) for s in (m.get("skill_loads") or []) if canon_skill(s)]
        uniq_sk = sorted(set(raw_sk))
        n_sk = len(m.get("skill_loads") or [])
        if n_sk == 0:
            stack_buckets["0 skills"] += 1
        elif n_sk <= 2:
            stack_buckets["1-2 skills (focused)"] += 1
        elif n_sk <= 5:
            stack_buckets["3-5 skills (busy)"] += 1
        else:
            stack_buckets["6+ skills (bloated)"] += 1
            bloated_cnt += 1

        for s in uniq_sk:
            loaded_skill_counts[s] += 1

        for mod, cnt in (m.get("session_models") or {}).items():
            c = safe_int(cnt, 0)
            if mod and c > 0 and mod != "<synthetic>":
                models[str(mod)] += c

        tin_raw = m.get("tokens_in_total") if m.get("tokens_in_total") is not None else m.get("tokens_in")
        tok = max(0, safe_int(tin_raw, 0)) + max(0, safe_int(m.get("tokens_out"), 0))
        errs = sum(safe_int(v, 0) for v in (m.get("errors") or {}).values())
        dur = safe_float(m.get("duration_minutes"), 0.0)
        prompts = safe_int(m.get("prompts"), 0)

        known_b = sum(sk_sizes[s] for s in uniq_sk if s in sk_sizes)
        sized_n = sum(1 for s in uniq_sk if s in sk_sizes)
        fully_sized = bool(uniq_sk) and sized_n == len(uniq_sk)
        if not uniq_sk:
            fb = "0 KB (no skills)"
        elif known_b >= _FOOTPRINT_HEAVY_B:
            any_sized_session = True
            fb = "50+ KB (~12K+ tok)"
            heavy_fp_cnt += 1
        elif not fully_sized:
            fb = "Size partial/unknown"
        else:
            any_sized_session = True
            if known_b < _FOOTPRINT_LIGHT_B:
                fb = "< 15 KB (~<4K tok)"
            else:
                fb = "15-50 KB (~4-12K tok)"
        bkt = fp_acc[fb]
        bkt["sessions"] += 1
        bkt["skills"].append(n_sk)
        if fully_sized:
            bkt["kb"].append(known_b / 1024.0)
        bkt["tokens"].append(tok)
        bkt["errors"].append(errs)

        flags = []
        if tok >= 500_000_000:
            mega_tok_cnt += 1
            flags.append(f"Mega-thread ({_fmt_tok(tok)})")
        if sized_n > 0 and known_b >= _FOOTPRINT_HEAVY_B:
            suffix = "+" if not fully_sized else ""
            flags.append(f"{n_sk} skills ({_fmt_kb(known_b)}{suffix})")
        elif n_sk >= 6:
            flags.append(f"{n_sk} skills stacked")
        if errs >= 20:
            high_err_cnt += 1
            flags.append(f"Error loop ({errs} errs)")
        if flags or tok >= 250_000_000 or errs >= 15:
            outliers.append((
                {
                    "session_id": str(m.get("id") or "")[:12],
                    "harness": str(m.get("harness") or "unknown"),
                    "repo": normalize_repo_name(m.get("project") or ""),
                    "tokens_total": tok,
                    "duration_min": round(dur, 1),
                    "prompts": prompts,
                    "errors": errs,
                    "skills_loaded": n_sk,
                    "flags": flags or [f"Heavy ({_fmt_tok(tok)})"],
                },
                m,
            ))

    outliers.sort(key=lambda pair: (-pair[0]["tokens_total"], -pair[0]["errors"], -pair[0]["skills_loaded"], pair[0]["session_id"]))
    top_outliers = []
    for row, src_m in outliers[:6]:
        row.update(_outlier_details(src_m, sk_sizes, facets, digests_dir))
        top_outliers.append(row)

    skill_footprint = []
    if any_sized_session:
        for lbl in fp_order:
            b = fp_acc[lbl]
            if lbl == "Size partial/unknown" and b["sessions"] == 0:
                continue
            n = b["sessions"]
            skill_footprint.append({
                "bucket": lbl,
                "sessions": n,
                "avg_skills": round(sum(b["skills"]) / float(n), 1) if n else 0.0,
                "avg_kb": round(sum(b["kb"]) / float(len(b["kb"])), 1) if b["kb"] else None,
                "median_tokens": int(round(_median(b["tokens"]))) if n else 0,
                "median_errors": round(_median(b["errors"]), 1) if n else 0.0,
            })

    heaviest_skills = []
    for sk, cnt in loaded_skill_counts.items():
        if sk in sk_sizes and sk_sizes[sk] > 0:
            b = sk_sizes[sk]
            heaviest_skills.append({
                "skill": sk,
                "bytes": b,
                "kb": round(b / 1024.0, 1),
                "est_tokens": int(round(b / 4.0)),
                "loads": cnt,
                "total_kb": round((b * cnt) / 1024.0, 1),
            })
    heaviest_skills.sort(key=lambda x: (-x["bytes"], -x["loads"], x["skill"]))

    cache_by_harness = {}
    for h, c in sorted(((skill_costs or {}).get("by_harness") or {}).items()):
        tin_raw = max(
            0.0,
            safe_float(
                c.get("tokens_in_total") if c.get("tokens_in_total") is not None else c.get("tokens_in"),
                0.0,
            ),
        )
        cr = max(0.0, safe_float(c.get("tokens_cache_read"), 0.0))
        cw = max(0.0, safe_float(c.get("tokens_cache_write"), 0.0))
        denom = max(tin_raw, cr + cw)
        if denom > 0:
            hit_pct = round(100.0 * cr / denom, 1)
            write_pct = round(100.0 * cw / denom, 1)
            if hit_pct + write_pct > 100.0:
                write_pct = round(max(0.0, 100.0 - hit_pct), 1)
            fresh_pct = round(max(0.0, 100.0 - hit_pct - write_pct), 1)
        else:
            hit_pct = write_pct = fresh_pct = 0.0
        cache_by_harness[h] = {
            "tokens_in": int(round(denom)),
            "cache_hit_pct": hit_pct,
            "cache_write_pct": write_pct,
            "fresh_pct": fresh_pct,
        }

    return {
        "skill_stacking": stack_buckets,
        "skill_footprint": skill_footprint,
        "heaviest_loaded_skills": heaviest_skills[:5],
        "heavy_footprint_sessions": heavy_fp_cnt,
        "models": dict(models.most_common(8)),
        "cache_by_harness": cache_by_harness,
        "bloated_skill_sessions": bloated_cnt,
        "mega_token_sessions": mega_tok_cnt,
        "high_error_sessions": high_err_cnt,
        "outliers": top_outliers,
    }


def build_coaching_playbook(agg, health):
    """Build a plain-English two-sided action plan: For You vs. For Your Agents."""
    for_you = []
    for_agents = []
    charts = agg.get("charts") or {}
    meta = agg.get("meta") or {}
    repos = agg.get("repositories") or []
    recs = agg.get("skill_recommendations") or []
    reasons = charts.get("interjection_reasons") or {}
    err_cats = charts.get("tool_error_categories") or {}
    pdist = charts.get("prompt_distribution") or {}
    gaps = charts.get("response_time_buckets") or {}

    # --- FOR YOU (end-user habits & prompting) ---
    bloated = safe_int(health.get("bloated_skill_sessions"), 0)
    heavy_fp = safe_int(health.get("heavy_footprint_sessions"), 0)
    has_fp = bool(health.get("skill_footprint"))
    megas = safe_int(health.get("mega_token_sessions"), 0)
    top_out = (health.get("outliers") or [None])[0]
    if (heavy_fp if has_fp else bloated) > 0 or megas > 0:
        peak = f" (peak: {_fmt_tok(top_out['tokens_total'])} in one thread)" if top_out and top_out["tokens_total"] > 0 else ""
        if has_fp:
            ev_txt = (
                f"{heavy_fp} sessions loaded 50+ KB (~12K+ tok) of skills and {megas} burned 500M+ tokens{peak}."
                if heavy_fp > 0
                else f"{megas} sessions burned 500M+ tokens{peak}."
            )
        else:
            ev_txt = f"{bloated} sessions stacked 6+ skills and {megas} burned 500M+ tokens{peak}."
        for_you.append({
            "title": "Split long threads before context bloats",
            "evidence": ev_txt,
            "action": "Start a fresh chat or run /compact when switching subtasks or around 20-30 turns so the agent stops re-reading old skills and drifting.",
        })

    redirects = safe_int(reasons.get("redirect_goal"), 0)
    heavy_steer = safe_int(pdist.get("10+"), 0)
    if redirects > 0 or heavy_steer > 0:
        for_you.append({
            "title": "Front-load the finish line on complex tasks",
            "evidence": f"You stepped in {redirects:,} times to pull an agent back on goal and had {heavy_steer:,} threads needing 10+ messages.",
            "action": "State the target files, exact test command, and 'done' bar in prompt #1 — then review your longest threads to codify the rules agents keep missing.",
        })

    slow_gaps = safe_int(gaps.get(">15m"), 0)
    tot_gaps = sum(safe_int(v, 0) for v in gaps.values()) or 1
    if slow_gaps >= 10 and (100.0 * slow_gaps / tot_gaps) >= 20.0:
        med_s = charts.get("median_response_gap_s")
        med_txt = f"{med_s:.0f}s" if isinstance(med_s, (int, float)) else "—"
        for_you.append({
            "title": "Keep active threads warm; hand long waits to /goal",
            "evidence": f"{slow_gaps:,} replies ({round(100.0 * slow_gaps / tot_gaps)}%) came 15+ minutes later (overall median: {med_txt}).",
            "action": "Pauses over ~5-15m expire prompt caches so the next turn re-writes the full context. Batch quick back-and-forth replies together, and use /goal when stepping away.",
        })

    tot_sess = max(1, safe_int(meta.get("total_sessions"), 1))
    unattr_sess = safe_int(((agg.get("skill_costs") or {}).get("unattributed") or {}).get("sessions"), 0)
    has_configured_skills = bool(agg.get("skill_inventory") or agg.get("skill_table"))
    real_repos = [r for r in repos if r.get("repo") not in _SYNTHETIC_REPOS and r.get("unattributed_sessions", 0) > 0]
    fd_kpis = ((agg.get("flow_determinism") or {}).get("summary_kpis")) if isinstance(agg.get("flow_determinism"), dict) else {}
    fd_recs = ((agg.get("flow_determinism") or {}).get("recommendations")) if isinstance(agg.get("flow_determinism"), dict) else []
    if has_configured_skills and unattr_sess > 0 and (100.0 * unattr_sess / tot_sess) >= 35.0:
        top_r = max(real_repos, key=lambda r: r["unattributed_sessions"]) if real_repos else None
        repo_hint = f" (most often in {top_r['repo']}: {top_r['unattributed_sessions']} skill-free sessions)" if top_r else ""
        for_you.append({
            "title": "Stop repeating baseline instructions by hand",
            "evidence": f"{round(100.0 * unattr_sess / tot_sess)}% of sessions ({unattr_sess:,}/{tot_sess:,}) ran with zero skills loaded{repo_hint}.",
            "action": "Load the relevant skill on turn 1 or wrap repeatable repo checks into a deterministic script so you do not re-explain conventions.",
        })
    elif not has_configured_skills and safe_int((fd_kpis or {}).get("unverified_finishes"), 0) >= 3:
        vr = (fd_kpis or {}).get("verification_rate_pct")
        vr_s = f"{vr:.0f}%" if isinstance(vr, (int, float)) else "low"
        for_you.append({
            "title": "Finish code chats with one passing check command",
            "evidence": f"Only {vr_s} of code-editing chats ({safe_int((fd_kpis or {}).get('verified_after_last_edit'), 0)}/{safe_int((fd_kpis or {}).get('code_editing_sessions'), 0)}) ran a passing check after the last edit.",
            "action": "Add a single repo verify command (`make verify` or `scripts/verify.sh`) and run it before committing so verification is mechanical.",
        })

    # --- FOR YOUR AGENTS (deterministic flows, hooks & lean skills to fix) ---
    for frec in (fd_recs or [])[:2]:
        if isinstance(frec, dict) and frec.get("action") in ("ADD_VERIFICATION", "SCRIPT_IT", "SHRINK_TO_CODE", "FALSE_GREEN"):
            for_agents.append({
                "title": f"Deterministic fix ({frec['action'].replace('_', ' ').title()}): {frec.get('target') or 'workflow'}",
                "evidence": str(frec.get("reason") or ""),
                "action": str(frec.get("suggestion") or ""),
            })
    # Guard blocks are the hooks working, never friction: friction cards need a broken, looping, or slow
    # hook. The busiest guard also gets one "Make X fire less" card explaining why it fired.
    for_agents.extend(hook_coaching_cards(agg))

    fnf = safe_int(err_cats.get("File Not Found"), 0)
    edit_fail = safe_int(err_cats.get("Edit Failed"), 0)
    if (fnf + edit_fail) >= 20:
        for_agents.append({
            "title": "Stop blind path guesses and stale edits",
            "evidence": f"{fnf:,} File Not Found reads and {edit_fail:,} Edit Failed target mismatches.",
            "action": "Add an explicit AGENTS.md rule: locate paths before opening them, read target lines immediately before editing, and keep doc/skill path references up to date.",
        })

    cmd_fail = safe_int(err_cats.get("Command Failed"), 0)
    timeouts = safe_int(err_cats.get("Timeout"), 0)
    if (cmd_fail + timeouts) >= 20:
        for_agents.append({
            "title": "Harden recurring shell commands and slow tests",
            "evidence": f"{cmd_fail:,} Command Failed exits and {timeouts:,} tool timeouts ({safe_int(health.get('high_error_sessions'), 0)} sessions hit 20+ errors).",
            "action": "Put copy-pasteable working commands inside your top skills, run slow suites asynchronously, and document or fix brittle repo scripts.",
        })

    top_rec = next(
        (
            r for r in recs
            if r.get("action") in ("modify", "create")
            and not str(r.get("target") or "").startswith("pre-push ")
            and str(r.get("target") or "") != "PR reviewer / CI timing"
        ),
        None,
    )
    if top_rec:
        for_agents.append({
            "title": f"Highest-leverage skill fix: {top_rec['target']}",
            "evidence": top_rec["reason"],
            "action": top_rec["suggestion"],
        })

    return {"for_you": for_you[:4], "for_agents": for_agents[:4]}


def render_coaching_playbook_card(agg):
    """Render side-by-side 'For You' vs 'For Your Agents' humanized coaching card."""
    pb = agg.get("coaching_playbook") or {}
    fy = pb.get("for_you") or []
    fa = pb.get("for_agents") or []
    if not fy and not fa:
        return ""

    def _col(items, cls, heading, sub):
        cards = []
        for it in items:
            cards.append(
                f'<div class="coach-item {cls}">'
                f'<div class="coach-title">{_e(it.get("title"))}</div>'
                f'<div class="coach-ev">{_e(it.get("evidence"))}</div>'
                f'<div class="coach-act"><strong>Next step:</strong> {_e(it.get("action"))}</div></div>'
            )
        body = "\n".join(cards) or '<div class="card-hint">No major issues flagged in this window.</div>'
        hint = f'<details class="note"><summary>How to read</summary><p>{_e(sub)}</p></details>' if sub else ''
        return f'<div class="chart-card"><div class="chart-title">{_e(heading)}</div>{body}{hint}</div>'

    return (
        '<div class="chart-title">How You &amp; Your Agents Can Improve</div>'
        '<div class="charts-row">'
        + _col(fy, "coach-user", "For You (Habits & Prompting)", "Changes in how you start, pace, and split chats that immediately save time and tokens.")
        + _col(fa, "coach-agent", "For Your Agents (Skills, Rules & Hooks)", "Changes in skills, AGENTS.md, and hooks that cut errors and stop agents from drifting.")
        + '</div>'
    )


def render_session_health_section(agg):
    """Render Session Health (skill stacking + runaway threads) and Model Mix & Cache Health."""
    h = agg.get("session_health") or {}
    if not h:
        return ""

    def _mini_bars(data, color, left_col, right_col):
        if not data or not any(safe_int(v, 0) > 0 for v in data.values()):
            return '<div class="card-hint">No observations in this window.</div>'
        mx = max(safe_int(v, 0) for v in data.values()) or 1
        out = [f'<div class="bar-head"><span>{_e(left_col)}</span><span>{_e(right_col)}</span></div>']
        for k, v in data.items():
            iv = safe_int(v, 0)
            pct = (float(iv) / float(mx)) * 100.0
            out.append(
                f'<div class="bar-row">'
                f'<div class="bar-label" style="width:170px" title="{_e(k)}">{_e(k)}</div>'
                f'<div class="bar-track"><div class="bar-fill" style="width:{pct:.1f}%;background:{color}"></div></div>'
                f'<div class="bar-value">{iv:,}</div></div>'
            )
        return "\n".join(out)

    fp_rows = h.get("skill_footprint") or []
    if fp_rows:
        f_trs = []
        for row in fp_rows:
            f_trs.append(
                f'<tr><td>{_e(row.get("bucket"))}</td>'
                f'<td class="num">{safe_int(row.get("sessions"), 0):,}</td>'
                f'<td class="num">{safe_float(row.get("avg_skills"), 0.0):.1f}</td>'
                f'<td class="num">{_e(_fmt_tok(row.get("median_tokens")))}</td>'
                f'<td class="num">{safe_float(row.get("median_errors"), 0.0):.1f}</td></tr>'
            )
        heavy_sk = h.get("heaviest_loaded_skills") or []
        heavy_html = ""
        if heavy_sk:
            chips = "".join(
                f'<span class="skill-chip">{_e(s["skill"])}<span>{_e(_fmt_kb(s["bytes"]))} (~{_e(_fmt_tok(s["est_tokens"]))}) &middot; {safe_int(s["loads"], 0):,}x</span></span>'
                for s in heavy_sk
            )
            heavy_html = (
                '<div class="footprint-sub">'
                '<div class="footprint-sub-title">Heaviest Loaded Skills (on disk)</div>'
                f'<div class="skill-chips">{chips}</div></div>'
            )
        stack_card = (
            '<div class="chart-card" style="overflow-x:auto">'
            '<div class="chart-title">Skill Context Footprint (Size &amp; Impact)</div>'
            '<table><thead><tr>'
            '<th>Loaded Skill Payload</th><th class="num">Sessions</th><th class="num">Avg Skills</th>'
            '<th class="num">Med Tokens</th><th class="num">Med Errors</th>'
            '</tr></thead><tbody>' + "".join(f_trs) + '</tbody></table>'
            + heavy_html
            + '<details class="note"><summary>How to read</summary><p>'
            'Measured from actual SKILL.md byte sizes on disk (~4 bytes/token), not raw skill counts — '
            'six 1 KB skills add ~1.5K tokens, while two 25 KB skills add ~12.5K tokens every turn. '
            'Compare median tokens and errors across buckets to see whether heavy stacks drive friction, '
            'and trim or split references out of the heaviest skills listed above.'
            '</p></details>'
            + '</div>'
        )
    else:
        stack_card = (
            '<div class="chart-card">'
            '<div class="chart-title">Skill Context Footprint (Skills Stacked Per Chat)</div>'
            + _mini_bars(h.get("skill_stacking"), "var(--evidence)", "Skills loaded in one chat", "Sessions")
            + '<details class="note"><summary>How to read</summary><p>'
            'Disk sizes for loaded SKILL.md files were unavailable in this run, so sessions are grouped by skill count.'
            '</p></details>'
            + '</div>'
        )

    cache_rows = []
    for hn, c in sorted((h.get("cache_by_harness") or {}).items()):
        cache_rows.append(
            f'<tr><td><code>{_e(hn)}</code></td>'
            f'<td class="num">{c.get("cache_hit_pct", 0):.1f}%</td>'
            f'<td class="num">{c.get("cache_write_pct", 0):.1f}%</td>'
            f'<td class="num">{c.get("fresh_pct", 0):.1f}%</td></tr>'
        )
    cache_tbl = (
        '<table style="margin-top:12px"><thead><tr>'
        '<th>Harness</th><th class="num" title="Input tokens served cheaply from prompt cache">Cache Hit</th>'
        '<th class="num" title="Input tokens paid to create/rebuild cache">Cache Write</th>'
        '<th class="num" title="Uncached fresh input tokens">Fresh Input</th>'
        '</tr></thead><tbody>' + "".join(cache_rows) + '</tbody></table>'
        if cache_rows else ""
    )
    model_card = (
        '<div class="chart-card">'
        '<div class="chart-title">Model Mix &amp; Prompt Cache Health</div>'
        + _mini_bars(h.get("models"), "var(--evidence-ink)", "Model", "Turns")
        + cache_tbl
        + '<details class="note"><summary>How to read</summary><p>'
        'Which models ran the most turns, and how much input came from warm prompt caches rather than fresh rewrites.'
        '</p></details>'
        + '</div>'
    )

    out_rows = []
    out_drawers = []
    for idx, o in enumerate(h.get("outliers") or [], 1):
        sid = str(o.get("session_id") or "")
        slug = f"outlier-{idx}-{_SLUG_RE.sub('', sid) or 'sess'}"
        p_n = safe_int(o.get("prompts"), 0)
        s_n = safe_int(o.get("skills_loaded"), 0)
        e_n = safe_int(o.get("errors"), 0)
        sk_b = safe_int(o.get("skill_bytes"), 0)
        sk_sz_n = safe_int(o.get("skill_sized_count"), 0)
        sk_tot_n = len(o.get("skills_detail") or []) or s_n
        if sk_sz_n > 0 and sk_sz_n < sk_tot_n:
            sk_size_lbl = f"{_fmt_kb(sk_b)}+ ({sk_sz_n}/{sk_tot_n} sized)"
        elif sk_sz_n > 0:
            sk_size_lbl = f"{_fmt_kb(sk_b)} (~{_fmt_tok(int(round(sk_b / 4.0)))})"
        else:
            sk_size_lbl = ""
        p_cell = f'<a class="metric-link" href="#{slug}-prompts">{p_n:,}</a>' if p_n > 0 else "0"
        s_title = f' title="{_e(sk_size_lbl)}"' if sk_size_lbl else ""
        s_cell = f'<a class="metric-link" href="#{slug}-skills"{s_title}>{s_n:,}</a>' if s_n > 0 else "0"
        e_cell = f'<a class="metric-link" href="#{slug}-errors">{e_n:,}</a>' if e_n > 0 else "0"
        flags = ", ".join(o.get("flags") or [])
        out_rows.append(
            f'<tr><td><a class="metric-link" href="#{slug}"><code>{_e(sid)}</code></a></td>'
            f'<td><code>{_e(o.get("harness"))}</code></td>'
            f'<td><code>{_e(o.get("repo"))}</code></td>'
            f'<td class="num">{_e(_fmt_tok(o.get("tokens_total")))}</td>'
            f'<td class="num">{_e(_fmt_dur(o.get("duration_min")))}</td>'
            f'<td class="num">{p_cell}</td>'
            f'<td class="num">{s_cell}</td>'
            f'<td class="num">{e_cell}</td>'
            f'<td>{_e(flags)}</td></tr>'
        )
        # Prompts subsection
        p_parts = []
        if o.get("goal_summary"):
            p_parts.append(f'<div class="card-hint" style="margin-bottom:6px"><strong>Goal:</strong> {_e(o["goal_summary"])}</div>')
        ij_map = o.get("interjection_reasons") or {}
        if ij_map:
            ij_chips = "".join(
                f'<span class="skill-chip">{_e(INTERJECTION_LABELS.get(k, k))}<span>{safe_int(v, 0):,}</span></span>'
                for k, v in ij_map.items()
            )
            p_parts.append(f'<div class="skill-chips" style="margin-bottom:6px">{ij_chips}</div>')
        p_samps = o.get("prompt_samples") or []
        if p_samps:
            p_parts.append('<ul class="outlier-list">' + "".join(f'<li>{_e(p)}</li>' for p in p_samps) + '</ul>')
        elif not p_parts:
            p_parts.append(f'<div class="card-hint">{p_n:,} prompt(s) recorded; prompt snippets unavailable in cache.</div>')
        # Skills subsection
        sk_det = o.get("skills_detail") or []
        if sk_det:
            sk_chips = "".join(
                f'<span class="skill-chip">{_e(x["skill"])}<span>{_e(_fmt_kb(x["bytes"])) if x.get("bytes") is not None else "size n/a"}</span></span>'
                for x in sk_det
            )
            sk_body = f'<div class="skill-chips">{sk_chips}</div>'
        else:
            sk_body = '<div class="card-hint">No skills loaded.</div>'
        # Errors subsection
        e_parts = []
        ec_map = o.get("error_categories") or {}
        if ec_map:
            ec_chips = "".join(
                f'<span class="skill-chip">{_e(k)}<span>{safe_int(v, 0):,}</span></span>'
                for k, v in ec_map.items()
            )
            e_parts.append(f'<div class="skill-chips" style="margin-bottom:6px">{ec_chips}</div>')
        fe_samps = o.get("failure_samples") or []
        if fe_samps:
            fe_lis = []
            for fe in fe_samps:
                cmd_s = f'<code>{_e(fe["command"])}</code> — ' if fe.get("command") else ""
                rsn_s = _e(fe.get("reason") or fe.get("category") or "error")
                cnt_s = f' ({safe_int(fe.get("count"), 0)}x, {safe_int(fe.get("recovered"), 0)} recovered)'
                fe_lis.append(f'<li>{cmd_s}{rsn_s}<span class="od-meta">{cnt_s}</span></li>')
            e_parts.append('<ul class="outlier-list">' + "".join(fe_lis) + '</ul>')
        elif o.get("error_tools"):
            et_lis = "".join(f'<li><code>{_e(k)}</code>: {safe_int(v, 0):,} error(s)</li>' for k, v in o["error_tools"].items())
            e_parts.append(f'<ul class="outlier-list">{et_lis}</ul>')
        elif not e_parts:
            e_parts.append('<div class="card-hint">No errors recorded.</div>')
        sk_hdr_extra = f" · {_e(sk_size_lbl)}" if sk_size_lbl else ""
        out_drawers.append(
            f'<details class="outlier-drawer" id="{slug}">'
            f'<summary><code>{_e(sid)}</code> <span>{_e(o.get("harness"))} &middot; {_e(o.get("repo"))}</span>'
            f'<span class="od-meta">{_e(_fmt_tok(o.get("tokens_total")))} &middot; {p_n:,} prompts &middot; {s_n:,} skills{sk_hdr_extra} &middot; {e_n:,} errors</span></summary>'
            f'<div class="outlier-grid">'
            f'<div class="outlier-sub" id="{slug}-prompts"><h4>Prompts &amp; Steering ({p_n:,})</h4>{"".join(p_parts)}</div>'
            f'<div class="outlier-sub" id="{slug}-skills"><h4>Loaded Skills ({s_n:,}{sk_hdr_extra})</h4>{sk_body}</div>'
            f'<div class="outlier-sub" id="{slug}-errors"><h4>Errors &amp; Failing Commands ({e_n:,})</h4>{"".join(e_parts)}</div>'
            f'</div></details>'
        )
    outlier_card = (
        '<div class="chart-card" style="overflow-x:auto">'
        '<div class="chart-title">Runaway &amp; High-Friction Threads (Top Outliers)</div>'
        '<div class="card-hint">Click any Session, Prompts, Skills, or Errors count to open that thread\'s full breakdown below.</div>'
        '<table><thead><tr>'
        '<th>Session</th><th>Harness</th><th>Repository</th>'
        '<th class="num">Tokens</th><th class="num">Duration</th><th class="num">Prompts</th>'
        '<th class="num">Skills</th><th class="num">Errors</th><th>Why Flagged</th>'
        '</tr></thead><tbody>'
        + "".join(out_rows)
        + '</tbody></table>'
        + f'<div class="outlier-drawers">{"".join(out_drawers)}</div></div>'
        if out_rows else ""
    )

    return f'<div class="charts-row">{stack_card}{model_card}</div>{outlier_card}'
