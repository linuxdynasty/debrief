#!/usr/bin/env python3
"""Deterministic offline HTML renderer for /debrief v2 (aggregate + synthesis JSON)."""
import argparse
import datetime
import json
import os
import shutil
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from debrief_agent_brief import build_agent_brief, render_agent_brief_panel  # noqa: E402
from debrief_common import atomic_write_json, default_reports_dir, read_json, safe_float, safe_int  # noqa: E402
from debrief_coaching import render_coaching_playbook_card, render_session_health_section  # noqa: E402
from debrief_format import html_escape as _e  # noqa: E402
from debrief_html_assets import REPORT_CSS, REPORT_JS  # noqa: E402
from debrief_insights import (  # noqa: E402
    render_interjection_reasons_card,
    render_repo_activity_section,
    render_skill_recommendations_card,
)
from debrief_changepoints import render_changepoint_card  # noqa: E402
from debrief_diff import (  # noqa: E402
    build_snapshot,
    find_scope_matched_snapshot,
    resolve_snapshot_file_path,
    save_snapshot,
    snapshot_recommendations_match,
)
from debrief_history import build_history_model  # noqa: E402
from debrief_pareto import render_pareto_card  # noqa: E402
from debrief_radar import render_diff_accountability_card, render_radar_card  # noqa: E402
from debrief_render_flow import render_flow_determinism_card  # noqa: E402
from debrief_render_history import (  # noqa: E402
    render_delta_strip,
    render_history_masthead,
    render_history_nav_links,
    render_history_panel,
    render_mode_switcher,
)
from debrief_render_reviews import render_review_escapes_card  # noqa: E402
from debrief_render_skills import render_friction_cards, render_harness_skill_section  # noqa: E402
from debrief_render_trends import render_skill_trends_card  # noqa: E402
from debrief_repos import repo_paths_from_aggregate  # noqa: E402
from debrief_routing import render_model_routing_card  # noqa: E402
from debrief_scope import render_single_session_banner  # noqa: E402
from debrief_summary import format_terminal_summary, resolve_briefing  # noqa: E402
from debrief_triggers import render_trigger_card  # noqa: E402


def _safe_js_json(obj):
    raw = json.dumps(obj, sort_keys=True)
    return raw.replace("&", "\\u0026").replace("<", "\\u003c").replace(">", "\\u003e")


_ACRONYMS = {
    "api": "API", "aws": "AWS", "ci": "CI", "cli": "CLI", "eks": "EKS",
    "html": "HTML", "json": "JSON", "mcp": "MCP", "pr": "PR", "qa": "QA",
    "sql": "SQL", "sso": "SSO", "ui": "UI", "yaml": "YAML",
}
_RESPONSE_BUCKET_ORDER = ("2-10s", "10-30s", "30s-1m", "1-2m", "2-5m", "5-15m", ">15m")
_PROMPT_DIST_ORDER = ("1", "2-3", "4-9", "10+")
_OUTCOME_ORDER = ("fully_achieved", "mostly_achieved", "partially_achieved", "not_achieved", "unclear")
_SATISFACTION_ORDER = ("satisfied", "likely_satisfied", "unsure", "dissatisfied", "frustrated")


def _label(key):
    """Humanize a data key while keeping common acronyms uppercase: 'pr_review' -> 'PR review'."""
    raw = str(key or "").replace("_", " ").strip()
    if not raw:
        return raw
    words = raw.split()
    out = []
    for i, word in enumerate(words):
        low = word.lower()
        if low in _ACRONYMS:
            out.append(_ACRONYMS[low])
        elif i == 0:
            out.append(word[:1].upper() + word[1:])
        else:
            out.append(word)
    return " ".join(out)


def _order_chart_data(data, order=None, by_value=False):
    """Order chart dict keys logically (explicit sequence or descending count)."""
    if not isinstance(data, dict) or not data:
        return data
    if order:
        out = {k: data[k] for k in order if k in data}
        for k, v in data.items():
            if k not in out:
                out[k] = v
        return out
    if by_value:
        return dict(sorted(data.items(), key=lambda kv: (-safe_float(kv[1], 0.0), str(kv[0]).lower())))
    return data


def _render_briefing_copy(val):
    """Render a briefing value as either a clean paragraph or bullet list (both str and list supported)."""
    if isinstance(val, list):
        items = [
            str(x).strip()
            for x in val
            if isinstance(x, (str, int, float)) and not isinstance(x, bool) and str(x).strip()
        ]
        if not items:
            return '<p class="briefing-empty">—</p>'
        return '<ul class="briefing-bullets">' + "".join(f"<li>{_e(x)}</li>" for x in items) + "</ul>"
    text = str(val).strip() if (isinstance(val, (str, int, float)) and not isinstance(val, bool)) else ""
    if not text:
        return '<p class="briefing-empty">—</p>'
    return f"<p>{_e(text)}</p>"


def _render_bars(data, color, title_case=True, left_col="", right_col=""):
    if not data or not any(v for v in data.values()):
        return '<div class="card-hint">No observations in this window.</div>'
    mx = max(data.values()) or 1
    out = []
    if left_col or right_col:
        out.append(f'<div class="bar-head"><span>{_e(left_col)}</span><span>{_e(right_col)}</span></div>')
    for k, v in data.items():
        lbl = _label(k) if title_case else str(k)
        pct = (float(v) / float(mx)) * 100.0
        val_txt = f"{v:,}" if isinstance(v, int) else str(v)
        out.append(
            f'<div class="bar-row">'
            f'<div class="bar-label" title="{_e(lbl)}">{_e(lbl)}</div>'
            f'<div class="bar-track"><div class="bar-fill" style="width:{pct:.1f}%;background:{color}"></div></div>'
            f'<div class="bar-value">{_e(val_txt)}</div></div>'
        )
    return "\n".join(out)


def _render_chart_card(title, data, color, title_case=True, footer="", left_col="", right_col="", hint=""):
    hint_html = (
        f'<details class="note"><summary>How to read</summary><p>{_e(hint)}</p></details>'
        if hint else ""
    )
    foot = f'<p class="chart-foot">{footer}</p>' if footer else ""
    return (
        '<div class="chart-card">'
        f'<div class="chart-title">{_e(title)}</div>'
        f'{_render_bars(data, color, title_case=title_case, left_col=left_col, right_col=right_col)}{foot}{hint_html}</div>'
    )


def _render_rules(items):
    if not items:
        return ""
    rows = []
    for i, item in enumerate(items):
        code = str(item.get("snippet") or item.get("code") or "")
        target = str(item.get("target") or "AGENTS.md")
        why = str(item.get("why") or "")
        payload = f"Add to {target}:\n\n{code}"
        rows.append(
            f'<div class="rule-item">'
            f'<input type="checkbox" id="rule-{i}" class="cmd-checkbox" checked data-text="{_e(payload)}">'
            f'<code class="cmd-code">{_e(code)}</code>'
            f'<button class="copy-btn" onclick="copyRuleItem({i})">Copy</button>'
            f'<div class="cmd-why"><strong>{_e(target)}:</strong> {_e(why)}</div></div>'
        )
    return (
        '<div class="rules-section">'
        '<h3>Suggested AGENTS.md, Role &amp; Hook Additions</h3>'
        '<div class="rules-actions"><button class="copy-all-btn" onclick="copyAllCheckedRules()">Copy All Checked</button></div>'
        + "\n".join(rows)
        + "</div>"
    )


def _render_features(items):
    if not items:
        return ""
    cards = []
    for item in items:
        ex = str(item.get("example") or "")
        ex_html = (
            f'<div class="copyable-prompt-row"><code class="copyable-prompt">{_e(ex)}</code>'
            f'<button class="copy-btn" onclick="copyText(this)">Copy</button></div>'
        ) if ex else ""
        cards.append(
            f'<div class="feature-card">'
            f'<div class="feature-title">{_e(item.get("title"))}</div>'
            f'<div class="feature-oneliner">{_e(item.get("oneliner"))}</div>'
            f'<div class="feature-why"><strong>Why for you:</strong> {_e(item.get("why"))}</div>'
            f'{ex_html}</div>'
        )
    return '<div class="features-section">' + "\n".join(cards) + "</div>"


def _render_patterns(items):
    if not items:
        return ""
    cards = []
    for item in items:
        pr = str(item.get("prompt") or "")
        pr_html = (
            f'<div class="prompt-label">Paste into Muse / agy / Claude:</div>'
            f'<div class="copyable-prompt-row"><code class="copyable-prompt">{_e(pr)}</code>'
            f'<button class="copy-btn" onclick="copyText(this)">Copy</button></div>'
        ) if pr else ""
        cards.append(
            f'<div class="pattern-card">'
            f'<div class="pattern-title">{_e(item.get("title"))}</div>'
            f'<div class="pattern-summary">{_e(item.get("summary"))}</div>'
            f'<div class="pattern-detail">{_e(item.get("detail"))}</div>'
            f'{pr_html}</div>'
        )
    return '<div class="patterns-section">' + "\n".join(cards) + "</div>"


def _fallback_horizon_workflows(agg):
    """Build deterministic, evidence-grounded 07 Next cards when --synthesis omits horizon_workflows."""
    items = []
    agg = agg if isinstance(agg, dict) else {}

    rev = agg.get("review_escapes") if isinstance(agg.get("review_escapes"), dict) else {}
    by_cat = [c for c in (rev.get("by_category") or []) if isinstance(c, dict)]
    for top in by_cat:
        cat = str(top.get("category") or "").strip()
        p0 = safe_int(top.get("p0"), 0)
        p1 = safe_int(top.get("p1"), 0)
        p2 = safe_int(top.get("p2"), 0)
        cnt = p0 + p1 + p2
        if not cat or (cat.lower() == "general" and p0 == 0):
            continue
        if p0 >= 1 or cnt >= 2:
            cat_repos = [str(r).strip() for r in (top.get("repos") or []) if str(r).strip()]
            repo_note = (
                f" (top repos: {', '.join(cat_repos[:2])}"
                + (f" +{len(cat_repos) - 2} more" if len(cat_repos) > 2 else "")
                + ")"
                if cat_repos else ""
            )
            hint = str(top.get("hint") or "Add a pre-push verification check targeting this defect class.").strip()
            if hint and not hint.endswith("."):
                hint += "."
            noun = "catch" if cnt == 1 else "catches"
            items.append({
                "title": f"Catch '{cat}' defects before push",
                "possible": f"{cnt:,} post-push PR review {noun} in '{cat}' ({p0} P0, {p1} P1, {p2} P2){repo_note} can be shifted left into local pre-push checks.",
                "tip": hint,
                "prompt": f"Audit our recent '{cat}' PR review findings, add a pre-push check or failing-if-reverted test that catches them locally, and verify it passes.",
            })
            break

    hh = agg.get("hook_health") if isinstance(agg.get("hook_health"), dict) else {}
    hooks_list = [h for h in (hh.get("hooks") or []) if isinstance(h, dict)]
    problem_hooks = [
        h for h in hooks_list
        if str(h.get("verdict") or "") in ("broken", "slow", "friction")
        and not h.get("resolved_historical")
        and h.get("ongoing") is not False
        and (str(h.get("verdict") or "") != "broken" or h.get("failing") is not False)
    ]
    if problem_hooks:
        top_h = problem_hooks[0]
        hname = str(top_h.get("hook") or "hook").strip()
        verdict = str(top_h.get("verdict") or "").strip()
        if verdict == "friction":
            loops = safe_int(top_h.get("retry_loops"), 0)
            items.append({
                "title": f"Break retry loops on {hname}",
                "possible": f"{hname} triggered {loops:,} retry loop(s) where agents hit the same guard 3+ times in a row.",
                "tip": "Pre-load the demanded skill in subagent/role briefs or clarify the guard's block message with the exact next command.",
                "prompt": f"Inspect why {hname} triggered repeated guard blocks, update the relevant role brief or guard message so agents comply on the first try, and add a test.",
            })
        elif verdict == "slow":
            touts = safe_int(top_h.get("timed_out"), 0)
            items.append({
                "title": f"Eliminate timeouts in {hname}",
                "possible": f"{hname} timed out {touts:,} time(s), adding avoidable latency and retries to agent turns.",
                "tip": "Profile the slow hook path, cache unchanging lookups, or move heavy checks out of per-tool hooks into pre-push gates.",
                "prompt": f"Profile {hname} to find why it timed out {touts} times, optimize or narrow its matcher, and verify p95 runtime stays well under the hook timeout.",
            })
        else:
            fails = safe_int(top_h.get("failed"), 0)
            items.append({
                "title": f"Repair failing hook {hname}",
                "possible": f"{hname} failed {fails:,} time(s) in this window, creating noisy environment failures.",
                "tip": "Check the hook script path, exit codes, and JSON output schema, then run a smoke check against a sample tool payload.",
            })

    mr = agg.get("model_routing") if isinstance(agg.get("model_routing"), dict) else {}
    mr_recs = [
        r for r in (mr.get("recommendations") or [])
        if isinstance(r, dict) and str(r.get("action") or "").upper() in ("ADD_CHECK", "ESCALATE", "DOWNGRADE")
    ]
    if mr_recs:
        top_mr = mr_recs[0]
        action = str(top_mr.get("action") or "").upper()
        model = str(top_mr.get("model") or "the target model").strip()
        harness = str(top_mr.get("harness") or "").strip()
        shape = str(top_mr.get("task_shape") or top_mr.get("shape") or "this workflow").replace("_", " ").strip()
        where = f" in {harness}" if harness else ""
        if action == "ADD_CHECK":
            tier_src = str(top_mr.get("tier_source") or "").strip().lower()
            prefix = "Fast-tier " if tier_src == "override" else ""
            shape_note = f" ({shape})" if shape and "irreversible" not in shape.lower() else ""
            fallback_possible = f"{prefix}{model}{where} ran irreversible actions{shape_note} without passing verification checks or a stronger-tier gate."
            raw_ac = top_mr.get("action_counts") if isinstance(top_mr.get("action_counts"), dict) else {}
            ac_cmds = [
                str(k).strip()
                for k, v in sorted(raw_ac.items(), key=lambda kv: (-safe_int(kv[1], 0), str(kv[0])))
                if str(k).strip() and safe_int(v, 0) > 0
            ][:3]
            action_phrase = ", ".join(ac_cmds) if ac_cmds else "irreversible actions"
            items.append({
                "title": f"Gate irreversible actions on {model}",
                "possible": str(top_mr.get("reason") or fallback_possible).strip(),
                "tip": str(top_mr.get("suggestion") or "Require a passing test/check command or stronger-tier review before irreversible actions.").strip(),
                "prompt": f"Add a pre-action verification check before {model}{where} executes {action_phrase}, and verify it blocks unverified runs.",
            })
        elif action in ("ESCALATE", "DOWNGRADE"):
            verb = "Route harder tasks up" if action == "ESCALATE" else "Save spend on routine tasks"
            items.append({
                "title": f"{verb} for {shape}{where}",
                "possible": str(top_mr.get("reason") or f"Model routing evidence suggests adjusting {model} on {shape}{where}.").strip(),
                "tip": str(top_mr.get("suggestion") or "Keep model routing changes within the same harness and verify on the next debrief run.").strip(),
            })

    if len(items) < 4:
        srecs = [r for r in (agg.get("skill_recommendations") or []) if isinstance(r, dict)]
        removals = []
        for r in srecs:
            if str(r.get("action") or "").lower() != "remove":
                continue
            name = str(r.get("skill") or r.get("target") or "").strip()
            if name:
                removals.append((
                    name,
                    str(r.get("reason") or "").strip(),
                    str(r.get("suggestion") or "").strip(),
                ))
        if removals:
            all_zero_load = all("0 loads" in rsn.lower() for _, rsn, _ in removals)
            if all_zero_load:
                names = [n for n, _, _ in removals[:3]]
                items.append({
                    "title": f"Prune {len(removals)} unused skill(s) to cut prompt overhead",
                    "possible": f"{', '.join(names)}" + (f" (+{len(removals) - len(names)} more)" if len(removals) > len(names) else "") + " had 0 loads in this window while still consuming always-loaded description tokens.",
                    "tip": removals[0][2] or "Confirm whether each zero-load skill is seasonal/rare; retire or archive unused skills so active skills trigger more reliably.",
                })
            else:
                details = [f"{n}: {rsn}" if rsn else n for n, rsn, _ in removals[:2]]
                more = f" (+{len(removals) - len(details)} more)" if len(removals) > len(details) else ""
                title = (
                    f"Review skill {removals[0][0]} flagged for removal"
                    if len(removals) == 1
                    else f"Review {len(removals)} skill(s) flagged for removal"
                )
                items.append({
                    "title": title,
                    "possible": " · ".join(details) + more,
                    "tip": removals[0][2] or "Check each skill's evidence in Skill Recommendations before retiring, rewriting, or merging it.",
                })

    if not items:
        return "", []
    intro = "Recommended next workflow improvements based on this window's PR review catches, hook health, model routing, and skill usage."
    return intro, items[:4]


def _render_horizon(items):
    if not items:
        return ""
    cards = []
    for item in items:
        pr = str(item.get("prompt") or "")
        pr_html = (
            f'<div class="prompt-label">Ready-to-paste workflow prompt:</div>'
            f'<div class="copyable-prompt-row"><code class="copyable-prompt">{_e(pr)}</code>'
            f'<button class="copy-btn" onclick="copyText(this)">Copy</button></div>'
        ) if pr else ""
        tip = str(item.get("tip") or "")
        tip_html = f'<div class="horizon-tip"><strong>Getting started:</strong> {_e(tip)}</div>' if tip else ""
        cards.append(
            f'<div class="horizon-card">'
            f'<div class="horizon-title">{_e(item.get("title"))}</div>'
            f'<div class="horizon-possible">{_e(item.get("possible"))}</div>'
            f'{tip_html}{pr_html}</div>'
        )
    return '<div class="horizon-section">' + "\n".join(cards) + "</div>"


def render_html(agg, syn=None, reports_dir=None, snapshots=None, history=None, current_snap=None):
    agg = agg if isinstance(agg, dict) else {}
    syn = syn if isinstance(syn, dict) else {}
    hist = (
        history
        if isinstance(history, dict)
        else build_history_model(
            agg,
            reports_dir=reports_dir,
            snapshots=snapshots,
            current_snap=current_snap,
        )
    )
    has_history = bool(hist.get("has_history"))
    mode_switcher_html = render_mode_switcher(agg, hist)
    history_subtitle_html, history_kpi_html = render_history_masthead(agg, hist)
    history_nav_html = render_history_nav_links(hist)
    history_panel_html = render_history_panel(hist)
    delta_strip_html = render_delta_strip(hist.get("delta_strip"))
    cur_panel_attr = ' data-view-panel="current"' if has_history else ""
    cur_panel_open = (
        '\n  <div id="panel-current" role="tabpanel" aria-labelledby="tab-current" data-view-panel="current">\n'
        if has_history
        else "\n"
    )
    cur_panel_close = "\n  </div>\n" if has_history else "\n"
    meta = agg.get("meta") or {}
    charts = agg.get("charts") or {}
    briefing = resolve_briefing(agg, syn)
    glance = briefing.get("at_a_glance") or {}
    repos = [r for r in (meta.get("repos") or []) if not r.get("unreadable")]
    lines_added = sum(r.get("added", 0) for r in repos)
    lines_del = sum(r.get("deleted", 0) for r in repos)
    merges = sum(r.get("merges", 0) for r in repos)
    lines_str = f"+{lines_added:,}/-{lines_del:,}" if repos else "—"
    repo_names = [str(r.get("name") or "").strip() for r in repos if str(r.get("name") or "").strip()]
    git_scope_lbl = ""
    git_scope_title = ""
    if repo_names and not meta.get("project"):
        if len(repo_names) == 1:
            git_scope_lbl = f" ({repo_names[0]})"
        else:
            git_scope_lbl = f" ({len(repo_names)} repos)"
            git_scope_title = f' title="{_e(", ".join(repo_names))}"'
    elif len(repo_names) > 1:
        git_scope_title = f' title="{_e(", ".join(repo_names))}"'

    areas_html = "\n".join(
        f'<div class="project-area"><div class="area-header">'
        f'<span class="area-name">{_e(a.get("name"))}</span>'
        f'<span class="area-count">{_e(a.get("sessions_label"))}</span></div>'
        f'<div class="area-desc">{_e(a.get("description"))}</div></div>'
        for a in (syn.get("project_areas") or [])
    )
    narr_paras = "\n".join(f"<p>{_e(p)}</p>" for p in (syn.get("narrative_paragraphs") or []))
    key_ins = briefing.get("key_insight") or ""
    wins_html = "\n".join(
        f'<div class="big-win"><div class="big-win-title">{_e(w.get("title"))}</div>'
        f'<div class="big-win-desc">{_e(w.get("description"))}</div></div>'
        for w in (syn.get("big_wins") or [])
    )
    fric_intro, fric_html = render_friction_cards(agg, syn)
    raw_pdist = _order_chart_data(charts.get("prompt_distribution") or {}, order=_PROMPT_DIST_ORDER)
    pdist_labels = {"1": "1 prompt (one-shot)", "2-3": "2-3 prompts", "4-9": "4-9 prompts", "10+": "10+ prompts"}
    prompt_dist_disp = {pdist_labels.get(str(k), str(k)): v for k, v in raw_pdist.items()}
    resp_buckets = _order_chart_data(charts.get("response_time_buckets") or {}, order=_RESPONSE_BUCKET_ORDER)
    wanted_chart = _order_chart_data(charts.get("what_you_wanted") or {}, by_value=True)
    tools_chart = _order_chart_data(charts.get("top_tools") or {}, by_value=True)
    langs_chart = _order_chart_data(charts.get("languages") or {}, by_value=True)
    types_chart = _order_chart_data(charts.get("session_types") or {}, by_value=True)
    helped_chart = _order_chart_data(charts.get("what_helped_most") or {}, by_value=True)
    outcomes_chart = _order_chart_data(charts.get("outcomes") or {}, order=_OUTCOME_ORDER)
    friction_chart = _order_chart_data(charts.get("primary_friction_types") or {}, by_value=True)
    satisfaction_chart = _order_chart_data(charts.get("satisfaction") or {}, order=_SATISFACTION_ORDER)
    tool_err_chart = _order_chart_data(charts.get("tool_error_categories") or {}, by_value=True)
    ov = charts.get("multi_agent_overlap") or {}
    med_g = charts.get("median_response_gap_s")
    avg_g = charts.get("avg_response_gap_s")
    med_by_h = charts.get("median_response_gap_s_by_harness") or {}
    gap_rows = []
    for h in sorted(med_by_h):
        cell = f'{_e(med_by_h[h])}s' if med_by_h[h] is not None else "—"
        gap_rows.append(f'<tr><td><code>{_e(h)}</code></td><td class="num">{cell}</td></tr>')
    gap_harness_table = (
        '<div class="chart-card">'
        '<div class="chart-title">Median Response Gap by Harness</div>'
        '<table><thead><tr><th>Harness</th><th class="num">Median gap</th></tr></thead>'
        f'<tbody>{"".join(gap_rows) or "<tr><td colspan=2>No multi-turn gaps observed.</td></tr>"}</tbody></table></div>'
    )
    if med_g is not None:
        per_h = ", ".join(
            f'{h}: {med_by_h[h]}s' if med_by_h.get(h) is not None else f'{h}: —'
            for h in sorted(med_by_h)
        )
        gap_foot = (f"Median: {_e(med_g)}s &bull; Average: {_e(avg_g)}s"
                    + (f" &bull; Per harness — {_e(per_h)}" if per_h else ""))
    else:
        gap_foot = "No multi-turn gaps observed."
    ij = agg.get("interjections") or {}
    ij_rate = ij.get("follow_up_rate_pct")
    ij_bearing = safe_int(ij.get("prompt_bearing_sessions"), 0)
    ij_zero = safe_int(ij.get("zero_prompt_sessions"), 0)
    ij_foot = (
        f"{_e(ij_rate)}% of {ij_bearing:,} sessions with user prompts had follow-ups"
        f" &bull; {ij_zero:,} sessions had no recorded prompts"
        if ij_rate is not None else "No sessions with user prompts in this window."
    )
    caveats_li = "".join(f"<li>{_e(c)}</li>" for c in (agg.get("not_tracked") or []))
    raw_hours = charts.get("hour_counts_utc") if isinstance(charts.get("hour_counts_utc"), dict) else {}
    clean_hours = {str(h): safe_int(raw_hours.get(str(h)), 0) for h in range(24)}
    utc_hours_json = _safe_js_json(clean_hours)
    harnesses_lbl = ", ".join(str(x) for x in (meta.get("harnesses") or ["muse", "agy", "claude"]))
    proj_lbl = f" &middot; Project: {_e(meta['project'])}" if meta.get("project") else " &middot; All projects"
    m_prompts = safe_int(meta.get("prompts"), 0)
    m_tools = safe_int(meta.get("tool_calls"), 0)
    m_top = safe_int(meta.get("top_level_sessions"), 0)
    m_sub_total = safe_int(meta.get("total_sessions"), 0)
    session_sub = f'<span class="meta-sub"> of {m_sub_total:,}</span>' if m_sub_total > m_top else ""
    m_tot = safe_int(meta.get("total_sessions"), 0)
    m_fac = safe_int(meta.get("facets_analyzed"), 0)
    m_days = safe_int(meta.get("days_active"), 1)
    m_mpd = safe_float(meta.get("msgs_per_day"), 0.0)
    m_commits = safe_int(meta.get("git_commits_in_transcripts"), 0)
    m_fix = safe_int(meta.get("fixtures_excluded"), 0)
    ov_ev = safe_int(ov.get("overlap_events"), 0)
    ov_sess = safe_int(ov.get("sessions_involved"), 0)
    ov_pct = safe_int(ov.get("pct_of_messages"), 0)
    agent_brief_json = _safe_js_json(build_agent_brief(agg, syn))
    flow_card_html = render_flow_determinism_card(agg)
    routing_card_html = render_model_routing_card(agg)
    review_card_html = render_review_escapes_card(agg)
    coaching_html = render_coaching_playbook_card(agg)
    rules_html = _render_rules(syn.get("agents_md_additions"))
    features_html = _render_features(syn.get("features_to_try"))
    coach_rules_section = (
        '\n      <h2 id="section-coach-rules">Rules, Skills &amp; Hooks to Add or Tune</h2>\n'
        f'      {rules_html}\n      {features_html}'
        if (rules_html or features_html) else ""
    )
    patterns_html = _render_patterns(syn.get("usage_patterns"))
    patterns_section = (
        '\n      <h2 id="section-patterns">New Ways to Use Your Harnesses</h2>\n'
        f'      {patterns_html}'
        if patterns_html else ""
    )
    horizon_intro = str(syn.get("horizon_intro") or "").strip()
    horizon_items = syn.get("horizon_workflows") or []
    if not horizon_intro and not horizon_items:
        horizon_intro, horizon_items = _fallback_horizon_workflows(agg)
    horizon_html = _render_horizon(horizon_items)
    horizon_section = (
        '\n      <h2 id="section-horizon">On the Horizon</h2>\n'
        + (f'      <p class="section-intro">{_e(horizon_intro)}</p>\n' if horizon_intro else "")
        + f'      {horizon_html}'
        if (horizon_intro or horizon_html) else ""
    )
    fixes_href = "#section-coach-rules" if coach_rules_section else ("#section-coaching" if coaching_html else "#g-skills")
    next_href = "#section-horizon" if horizon_section else ("#section-patterns" if patterns_section else "#g-skills")
    insight_banner = (
        '<div class="briefing-insight">'
        '<span class="briefing-label">Key insight</span>'
        f'<p class="briefing-statement">{_e(key_ins)}</p>'
        '</div>'
    ) if key_ins else ""
    working_stmt_cls = "briefing-statement" if not key_ins else ""

    return f"""<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Multi-Harness Agent Debrief ({_e(meta.get("from"))} to {_e(meta.get("to"))})</title>
<style>{REPORT_CSS}</style>
</head>
<body>
<svg class="grain" aria-hidden="true" focusable="false">
  <filter id="grain-filter"><feTurbulence type="fractalNoise" baseFrequency="0.82" numOctaves="3" stitchTiles="stitch"></feTurbulence></filter>
  <rect width="100%" height="100%" filter="url(#grain-filter)"></rect>
</svg>
<div class="container">
  <header class="masthead">
    <div class="masthead-top">
      <p class="eyebrow">Operational debrief</p>
      <div class="theme-control">
        <label class="theme-label" for="theme-select">Theme</label>
        <span class="theme-swatches" aria-hidden="true">
          <i style="background:var(--evidence)"></i>
          <i style="background:var(--direction)"></i>
          <i style="background:var(--adverse)"></i>
        </span>
        <select id="theme-select" class="theme-select" aria-label="Color theme">
          <option value="auto">Auto (System)</option>
          <optgroup label="Light Themes">
            <option value="classic">Classic (Vibrant Slate)</option>
            <option value="light">Editorial Paper</option>
            <option value="github-light">GitHub Light</option>
            <option value="catppuccin-latte">Catppuccin Latte</option>
            <option value="solarized-light">Solarized Light</option>
            <option value="gruvbox-light">Gruvbox Light</option>
          </optgroup>
          <optgroup label="Dark Themes">
            <option value="dark">Editorial Dark</option>
            <option value="tokyo-night">Tokyo Night</option>
            <option value="catppuccin-mocha">Catppuccin Mocha</option>
            <option value="dracula">Dracula</option>
            <option value="nord">Nord</option>
            <option value="one-dark">One Dark Pro</option>
            <option value="gruvbox-dark">Gruvbox Dark</option>
            <option value="github-dark">GitHub Dark</option>
          </optgroup>
        </select>
      </div>
    </div>
    <h1>Multi-Harness Agent Debrief</h1>
    {mode_switcher_html}
    <p class="subtitle"{cur_panel_attr}>{_e(meta.get("from"))} to {_e(meta.get("to"))} &middot; Harnesses: {_e(harnesses_lbl)}{proj_lbl}</p>
    {history_subtitle_html}
    <dl class="masthead-meta"{cur_panel_attr}>
      <div><dt>Prompts</dt><dd>{m_prompts:,}</dd></div>
      <div><dt>Tool calls</dt><dd>{m_tools:,}</dd></div>
      <div><dt>Sessions</dt><dd>{m_top:,}{session_sub}</dd></div>
      <div><dt{git_scope_title}>Lines changed{_e(git_scope_lbl)}</dt><dd>{_e(lines_str)}</dd></div>
      <div><dt{git_scope_title}>{"Merges" + _e(git_scope_lbl) if repos else "Commits"}</dt><dd>{merges if repos else m_commits:,}</dd></div>
      <div><dt>Active days</dt><dd>{m_days}d</dd></div>
    </dl>
    {history_kpi_html}
  </header>

  <nav class="site-nav" aria-label="Report sections">
    <div class="nav-links"{cur_panel_attr}>
      <a href="#g-summary" data-index="01">Summary</a>
      <a href="#g-health" data-index="02">Health</a>
      <a href="#g-work" data-index="03">Work</a>
      <a href="#g-flow" data-index="04">Flow</a>
      <a href="#g-skills" data-index="05">Skills</a>
      <a href="#g-coach" data-index="06">Coach</a>
      <a href="#g-next" data-index="07">Next</a>
    </div>
    {history_nav_html}
    <div class="nav-actions">
      <button class="nav-action nav-action-accent" id="copy-brief-nav" type="button" onclick="copyAgentBrief(this)">Copy brief</button>
      <button class="nav-action" id="expand-toggle" type="button" aria-expanded="false"{cur_panel_attr}>Expand all</button>
    </div>
  </nav>
{cur_panel_open}{render_single_session_banner(agg)}

  <details class="group" id="g-summary" open>
    <summary>
      <span class="group-num">01</span>
      <span class="group-title">Summary</span>
      <span class="group-hint">What the window produced, in the order it matters.</span>
    </summary>
    <div class="group-body">
      {delta_strip_html}
      <section class="briefing" aria-label="Briefing">
        {insight_banner}
        <div class="briefing-grid">
          <div class="briefing-item briefing-working">
            <span class="briefing-label">What's working</span>
            <div class="briefing-copy {working_stmt_cls}">{_render_briefing_copy(glance.get("working"))}</div>
            <a href="#section-wins" class="see-more">The wins &rarr;</a>
          </div>
          <div class="briefing-item briefing-hindering">
            <span class="briefing-label">What's hindering you</span>
            <div class="briefing-copy">{_render_briefing_copy(glance.get("hindering"))}</div>
            <a href="#section-friction" class="see-more">See the friction &rarr;</a>
          </div>
          <div class="briefing-item briefing-quick">
            <span class="briefing-label">Quick wins to try</span>
            <div class="briefing-copy">{_render_briefing_copy(glance.get("quick_wins"))}</div>
            <a href="{fixes_href}" class="see-more">See the fixes &rarr;</a>
          </div>
          <div class="briefing-item briefing-ambitious">
            <span class="briefing-label">Ambitious workflows</span>
            <div class="briefing-copy">{_render_briefing_copy(glance.get("ambitious"))}</div>
            <a href="{next_href}" class="see-more">See what's next &rarr;</a>
          </div>
        </div>
        {render_agent_brief_panel(agg, syn)}
        <p class="briefing-note">{m_top:,} main sessions &middot; {m_fac:,} sessions reviewed &middot; {m_days} active days</p>
      </section>
    </div>
  </details>

  <details class="group" id="g-health">
    <summary>
      <span class="group-num">02</span>
      <span class="group-title">Health</span>
      <span class="group-hint">The six-axis profile, and what moved since the last report.</span>
    </summary>
    <div class="group-body">
      {render_radar_card(agg)}
      {render_diff_accountability_card(agg)}
      {render_changepoint_card(agg)}{("" if not flow_card_html else "\n      " + flow_card_html)}
      {render_session_health_section(agg)}{("" if not routing_card_html else "\n      " + routing_card_html)}
    </div>
  </details>

  <details class="group" id="g-work">
    <summary>
      <span class="group-num">03</span>
      <span class="group-title">Work</span>
      <span class="group-hint">Where the time went, by project, repository, and language.</span>
    </summary>
    <div class="group-body">
      <h2 id="section-work">What You Work On</h2>
      <div class="project-areas">{areas_html}</div>
      {render_repo_activity_section(agg)}
      <div class="charts-row">
        {_render_chart_card("What You Wanted", wanted_chart, "var(--evidence)", left_col="Goal", right_col="Occurrences")}
        {_render_chart_card("Top Tools Used", tools_chart, "var(--evidence)", title_case=False, left_col="Tool", right_col="Calls")}
      </div>
      <div class="charts-row">
        {_render_chart_card("Languages Touched", langs_chart, "var(--evidence)", title_case=False, left_col="Language", right_col="File touches")}
        {_render_chart_card("Session Types", types_chart, "var(--evidence)", left_col="Type", right_col="Sessions")}
      </div>
    </div>
  </details>

  <details class="group" id="g-flow">
    <summary>
      <span class="group-num">04</span>
      <span class="group-title">Flow</span>
      <span class="group-hint">How you steered, how fast you answered, and where the loop broke.</span>
    </summary>
    <div class="group-body">
      <h2 id="section-usage">How You Use Your Harnesses</h2>
      {('<div class="narrative">' + narr_paras + (f'<div class="key-insight"><span class="key-insight-label">Key pattern</span><br>{_e(key_ins)}</div>' if key_ins else '') + '</div>') if (narr_paras or key_ins) else ''}

      <div class="charts-row">
        {_render_chart_card("User Response Time Distribution", resp_buckets, "var(--evidence)", title_case=False, footer=gap_foot, left_col="Time until your next reply", right_col="Replies", hint="How long you took to reply after an agent finished a turn. Fast (2s-1m) = live back-and-forth; 1-5m = reviewing output or switching agents; over 5m = async or parallel delegation. The average includes overnight pauses, so read the median for active pace.")}
        {_render_chart_card("Prompts Per Session", prompt_dist_disp, "var(--evidence)", title_case=False, footer=ij_foot, left_col="Prompts in session", right_col="Sessions", hint="How many messages you sent in a single main chat. One prompt is an autonomous one-shot, two or three is a light nudge, four or more is interactive iteration or heavy steering.")}
      </div>

      {gap_harness_table}

      {render_interjection_reasons_card(agg)}

      <div class="chart-card">
        <div class="chart-title">Multi-Agent Parallelism</div>
        <div class="overlap-stats">
          <div><div class="overlap-num">{ov_ev}</div><div class="stat-label">Overlap Events</div></div>
          <div><div class="overlap-num">{ov_sess}</div><div class="stat-label">Sessions Involved</div></div>
          <div><div class="overlap-num">{ov_pct}%</div><div class="stat-label">Of Prompts</div></div>
        </div>
        <details class="note"><summary>How to read</summary><p>Sessions overlap in wall-clock time across the harnesses in this window. Overlap is not a problem by itself; it explains fast reply gaps and split attention.</p></details>
      </div>

      <div class="charts-row">
        <div class="chart-card">
          <div class="chart-title chart-title-row">
            <span>Prompts by Time of Day</span>
            <select id="timezone-select">
              <option value="-8">PT (UTC-8)</option>
              <option value="-5" selected>ET (UTC-5)</option>
              <option value="0">UTC</option>
              <option value="1">CET (UTC+1)</option>
              <option value="9">Tokyo (UTC+9)</option>
            </select>
          </div>
          <div id="hour-histogram"></div>
        </div>
        {_render_chart_card("Tool Errors Encountered", tool_err_chart, "var(--adverse)", title_case=False, left_col="Error type", right_col="Occurrences")}
      </div>
    </div>
  </details>

  <details class="group" id="g-skills">
    <summary>
      <span class="group-num">05</span>
      <span class="group-title">Skills</span>
      <span class="group-hint">Load counts, cost, and the skills worth changing.</span>
    </summary>
    <div class="group-body">
      {render_harness_skill_section(agg)}{("" if not review_card_html else "\n      " + review_card_html)}
      {render_skill_trends_card(agg)}
      {render_trigger_card(agg)}
      {render_pareto_card(agg)}
      {render_skill_recommendations_card(agg)}
    </div>
  </details>

  <details class="group" id="g-coach">
    <summary>
      <span class="group-num">06</span>
      <span class="group-title">Coach</span>
      <span class="group-hint">What worked, what failed, and the rules that would have prevented it.</span>
    </summary>
    <div class="group-body">
      <h2 id="section-wins">Impressive Things You Did</h2>
      <p class="section-intro">{_e(syn.get("wins_intro"))}</p>
      <div class="big-wins">{wins_html}</div>
      <div class="charts-row">
        {_render_chart_card("What Helped Most", helped_chart, "var(--evidence)", left_col="Factor", right_col="Sessions")}
        {_render_chart_card("Session Outcomes", outcomes_chart, "var(--evidence)", left_col="Outcome", right_col="Sessions")}
      </div>

      <h2 id="section-friction">Where Things Go Wrong</h2>
      <p class="section-intro">{_e(fric_intro)}</p>
      <div class="friction-categories">{fric_html}</div>
      <div class="charts-row">
        {_render_chart_card("Primary Friction Types", friction_chart, "var(--adverse)", left_col="Friction type", right_col="Occurrences")}
        {_render_chart_card("Inferred Satisfaction", satisfaction_chart, "var(--evidence)", left_col="Rating", right_col="Sessions")}
      </div>

      <h2 id="section-coaching">Coaching Playbook</h2>
      {coaching_html}{coach_rules_section}
    </div>
  </details>

  <details class="group" id="g-next">
    <summary>
      <span class="group-num">07</span>
      <span class="group-title">Next</span>
      <span class="group-hint">Patterns to keep, workflows to try, and what this report cannot see.</span>
    </summary>
    <div class="group-body">{patterns_section}{horizon_section}

      <div class="caveats">
        <strong>Not tracked on purpose</strong>
        <ul>{caveats_li}</ul>
        <p class="chart-foot">Fixtures excluded from the hook log: {m_fix}. Generated offline with zero external requests.</p>
      </div>
    </div>
  </details>{cur_panel_close}{history_panel_html}
</div>
<script type="application/json" id="debrief-agent-brief">{agent_brief_json}</script>
<script>
const rawUtcHours = {utc_hours_json};
{REPORT_JS}
</script>
</body>
</html>
"""


def main(argv=None):
    ap = argparse.ArgumentParser(prog="debrief-render")
    ap.add_argument("--aggregate", required=True)
    ap.add_argument("--synthesis", default="", help="Optional path to synthesis.json")
    ap.add_argument("--out", default="")
    ap.add_argument("--reports-dir", default="")
    ap.add_argument("--snapshot-out", default="", help="Optional extra path for the content-free report snapshot JSON")
    ap.add_argument("--no-snapshot", action="store_true", help="Skip persisting a report snapshot")
    ap.add_argument("--force-snapshot", action="store_true", help="Force writing a fresh snapshot even when unchanged since previous snapshot")
    ap.add_argument("--repo", action="append", default=[])
    ap.add_argument("--skills-dir", action="append", default=[])
    ap.add_argument("--json", action="store_true", help="Emit compact JSON paths instead of human-legible summary")
    args = ap.parse_args(argv)

    agg = read_json(args.aggregate)
    if not isinstance(agg, dict):
        raise SystemExit(f"debrief-render: --aggregate must be a valid JSON object: {args.aggregate}")
    if args.synthesis:
        syn = read_json(args.synthesis)
        if not isinstance(syn, dict):
            raise SystemExit(f"debrief-render: --synthesis must be a valid JSON object: {args.synthesis}")
    else:
        syn = {}

    rdir = args.reports_dir or default_reports_dir()
    eff_repos = repo_paths_from_aggregate(agg, explicit_repos=args.repo)
    snap = build_snapshot(agg, syn=syn, repo_paths=eff_repos, skills_dirs=args.skills_dir)
    doc = render_html(agg, syn, reports_dir=rdir, current_snap=snap)
    snap_path = None
    snapshot_reused = False
    if not args.no_snapshot:
        agg_meta = agg.get("meta") or {}
        agg_fp = str(agg_meta.get("run_fingerprint") or "").strip()
        scope_key = str((agg_meta.get("scope") or {}).get("scope_key") or "").strip()
        existing_path, existing_snap = find_scope_matched_snapshot(reports_dir=rdir, scope_key=scope_key)
        can_reuse = (
            not args.force_snapshot
            and existing_snap is not None
            and (
                (agg_fp and str(existing_snap.get("run_fingerprint") or "").strip() == agg_fp)
                or (not agg_fp and agg_meta.get("unchanged_since_prev") is True)
            )
            and snapshot_recommendations_match(existing_snap, snap)
        )
        if can_reuse:
            snap_path = resolve_snapshot_file_path(existing_path, existing_snap, reports_dir=rdir)
            snapshot_reused = True
            if args.snapshot_out:
                atomic_write_json(args.snapshot_out, snap)
        else:
            snap_path = save_snapshot(snap, reports_dir=rdir, explicit_out=args.snapshot_out)
    elif args.snapshot_out:
        atomic_write_json(args.snapshot_out, snap)
        snap_path = args.snapshot_out

    latest = None
    if args.out:
        out_path = args.out
        os.makedirs(os.path.dirname(os.path.abspath(out_path)), exist_ok=True)
        with open(out_path, "w", encoding="utf-8") as fh:
            fh.write(doc)
        res = {"report": out_path}
    else:
        os.makedirs(rdir, exist_ok=True)
        ts = datetime.datetime.now().strftime("%Y-%m-%d-%H%M%S")
        out_path = os.path.join(rdir, f"report-{ts}.html")
        latest = os.path.join(rdir, "report-latest.html")
        with open(out_path, "w", encoding="utf-8") as fh:
            fh.write(doc)
        shutil.copyfile(out_path, latest)
        res = {"report": out_path, "latest": latest}
    if snap_path:
        res["snapshot"] = snap_path
    if snapshot_reused:
        res["snapshot_reused"] = True
        res["unchanged_since_prev"] = True
        if args.snapshot_out:
            res["snapshot_out"] = args.snapshot_out
    if args.json:
        sys.stdout.write(json.dumps(res) + "\n")
    else:
        sys.stdout.write(
            format_terminal_summary(
                agg,
                syn=syn,
                report_path=out_path,
                latest_path=latest,
                snapshot_path=snap_path,
                snapshot_reused=snapshot_reused,
            )
        )


if __name__ == "__main__":
    main()
