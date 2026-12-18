#!/usr/bin/env python3
"""Deterministic report-truth invariant auditor for /debrief (zero external deps).

Verifies mathematical conservation laws, cross-section consistency, recency
guards, scope disclosures, and HTML/label hygiene on any (aggregate.json,
report.html) pair — both synthetic fixtures in CI and real live reports via
``debrief audit --aggregate ... [--html ...]``.
"""
import argparse
import json
import math
import os
import re
import sys
from html.parser import HTMLParser

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from debrief_agent_brief import build_agent_brief, format_agent_brief_markdown  # noqa: E402
from debrief_common import safe_float, safe_int  # noqa: E402
from debrief_evidence import _HOME_PATH_RE, _TOKEN_PREFIX_RE, _URL_USERINFO_RE  # noqa: E402

_RAW_DICT_RE = re.compile(r"""\{\s*['"][A-Za-z_][A-Za-z0-9_.-]{0,63}['"]\s*:""")
_NEG_ZERO_RE = re.compile(r"(?<![A-Za-z0-9_])-0\.0+(?![0-9])")
_SIGNED_ZERO_RE = re.compile(r"(?<![A-Za-z0-9_])[+-]0\.0+(?:%|(?![0-9.]))")
_FACET_PROSE_RE = re.compile(r"\bfacets?\b", re.IGNORECASE)
_SCHEMA_JARGON_RE = re.compile(
    r"(?:auto-deduplicated\s+ledger|\brun_fingerprint\b|\bdiff_from_prev\b|"
    r"\bmissing_path_probe\b|\bby_shape_model\b|\bunchecked_side_effects\b|\bskill_metrics\b|"
    r"\blast_edit_seq\b|\blast_edit_turn\b|\blast_passing_check_turn\b|\bflow_determinism\b|"
    r"\bfalse_green_sessions\b|\bcode_edits_confirmed\b|\bsessions_with_check_failure\b)",
    re.IGNORECASE,
)
_SNAP_ID_RE = re.compile(r"\bsnap-[A-Za-z0-9_-]+")
_NAN_UNDEF_RE = re.compile(r"\b(?:NaN|undefined)\b")
_FAST_TIER_RE = re.compile(r"fast[- ]tier", re.IGNORECASE)
_PRIO_RANK = {"P0": 0, "P1": 1, "P2": 2, "P3": 3}
_VOID_TAGS = frozenset({"area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "param", "source", "track", "wbr"})


class _HtmlInspector(HTMLParser):
    """Single-pass stdlib HTML inspector for anchors, headings, visible text, and embedded brief."""

    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.ids = set()
        self.href_anchors = []
        self.visible_parts = []
        self.history_visible_parts = []
        self.delta_visible_parts = []
        self.css_chunks = []
        self.agent_brief_raw = None
        self.headings = []  # [{"id": ..., "title": ..., "has_body": bool}]
        self.has_tablist = False
        self.tab_views = set()
        self.masthead_views = set()
        self.nav_views = set()
        self.delta_strip_unchanged = None
        self.delta_metrics = {}
        self.det_metrics = {}
        self.history_kpis = {}
        self.journey_cards = {}
        self._skip_depth = 0
        self._in_style = False
        self._in_brief_script = False
        self._brief_chunks = []
        self._in_h2 = False
        self._h2_chunks = []
        self._h2_id = ""
        self._active_h2 = None
        self._history_depth = 0
        self._delta_depth = 0
        self._active_history_kpi = None
        self._history_kpi_chunks = []
        self._active_journey = None
        self._journey_depth = 0
        self._journey_field = None
        self._journey_field_chunks = []

    def handle_starttag(self, tag, attrs):
        t = tag.lower()
        amap = {k.lower(): (v or "") for k, v in attrs}
        el_id = amap.get("id", "")
        if el_id:
            self.ids.add(el_id)
        is_void = t in _VOID_TAGS
        if self._history_depth > 0 and not is_void:
            self._history_depth += 1
        elif el_id == "panel-history" and not is_void:
            self._history_depth = 1
        if self._delta_depth > 0 and not is_void:
            self._delta_depth += 1
        elif el_id == "section-delta-strip" and not is_void:
            self._delta_depth = 1
            self.delta_strip_unchanged = amap.get("data-unchanged", "")
        if amap.get("data-delta-metric"):
            self.delta_metrics[amap["data-delta-metric"]] = {
                "value": amap.get("data-delta-value"),
                "prev": amap.get("data-delta-prev"),
                "curr": amap.get("data-delta-curr"),
            }
        if amap.get("data-det-metric"):
            self.det_metrics[amap["data-det-metric"]] = amap.get("data-det-value", "")
        if amap.get("data-history-kpi"):
            self._active_history_kpi = amap["data-history-kpi"]
            self._history_kpi_chunks = []
        if self._journey_depth > 0 and not is_void:
            self._journey_depth += 1
            cls_tokens = set(amap.get("class", "").split())
            if "journey-value" in cls_tokens:
                self._journey_field = "value"
                self._journey_field_chunks = []
            elif "journey-note" in cls_tokens:
                self._journey_field = "note"
                self._journey_field_chunks = []
        elif amap.get("data-journey-metric") and not is_void:
            self._active_journey = amap["data-journey-metric"]
            self._journey_depth = 1
            self.journey_cards[self._active_journey] = {"value": "", "note": ""}
        if amap.get("role") == "tablist" and "mode-switcher" in amap.get("class", ""):
            self.has_tablist = True
        if amap.get("role") == "tab" and amap.get("data-view"):
            self.tab_views.add(amap["data-view"])
        if t == "dl" and "masthead-meta" in amap.get("class", "") and amap.get("data-view-panel"):
            self.masthead_views.add(amap["data-view-panel"])
        if t == "div" and "nav-links" in amap.get("class", "") and amap.get("data-view-panel"):
            self.nav_views.add(amap["data-view-panel"])
        if t == "a":
            href = amap.get("href", "").strip()
            if href.startswith("#") and len(href) > 1:
                self.href_anchors.append(href[1:])
        if t == "script":
            self._skip_depth += 1
            if el_id == "debrief-agent-brief":
                self._in_brief_script = True
                self._brief_chunks = []
            return
        if t == "style":
            self._skip_depth += 1
            self._in_style = True
            return
        if t == "h2":
            self._in_h2 = True
            self._h2_chunks = []
            self._h2_id = el_id
            self._active_h2 = None

    def handle_endtag(self, tag):
        t = tag.lower()
        if t not in _VOID_TAGS:
            if self._history_depth > 0:
                self._history_depth -= 1
            if self._delta_depth > 0:
                self._delta_depth -= 1
        if t == "dd" and self._active_history_kpi is not None:
            self.history_kpis[self._active_history_kpi] = "".join(self._history_kpi_chunks).strip()
            self._active_history_kpi = None
            self._history_kpi_chunks = []
        if t not in _VOID_TAGS and self._journey_depth > 0:
            if self._journey_field is not None and self._active_journey in self.journey_cards:
                self.journey_cards[self._active_journey][self._journey_field] = " ".join(
                    "".join(self._journey_field_chunks).split()
                )
                self._journey_field = None
                self._journey_field_chunks = []
            self._journey_depth -= 1
            if self._journey_depth == 0:
                self._active_journey = None
        if t == "script":
            if self._in_brief_script:
                self.agent_brief_raw = "".join(self._brief_chunks)
                self._in_brief_script = False
            self._skip_depth = max(0, self._skip_depth - 1)
            return
        if t == "style":
            self._in_style = False
            self._skip_depth = max(0, self._skip_depth - 1)
            return
        if t == "h2" and self._in_h2:
            self._in_h2 = False
            entry = {"id": self._h2_id, "title": "".join(self._h2_chunks).strip(), "has_body": False}
            self.headings.append(entry)
            self._active_h2 = entry
            return
        if t in ("details", "section"):
            self._active_h2 = None

    def handle_data(self, data):
        if self._in_brief_script:
            self._brief_chunks.append(data)
            return
        if self._in_style:
            self.css_chunks.append(data)
            return
        if self._skip_depth > 0:
            return
        if self._in_h2:
            self._h2_chunks.append(data)
        elif self._active_h2 is not None and data.strip():
            self._active_h2["has_body"] = True
        if self._active_history_kpi is not None:
            self._history_kpi_chunks.append(data)
        if self._journey_field is not None:
            self._journey_field_chunks.append(data)
        if self._history_depth > 0:
            self.history_visible_parts.append(data)
        if self._delta_depth > 0:
            self.delta_visible_parts.append(data)
        self.visible_parts.append(data)

    @property
    def visible_text(self):
        return " ".join(self.visible_parts)

    @property
    def history_visible_text(self):
        return " ".join(self.history_visible_parts)

    @property
    def delta_visible_text(self):
        return " ".join(self.delta_visible_parts)

    @property
    def css_text(self):
        return "\n".join(self.css_chunks)


def _add_finding(findings, code, section, message):
    findings.append({"severity": "error", "code": code, "section": section, "message": message})


def _check_conservation(agg, findings):
    """Verify mathematical conservation laws across sessions, skills, tokens, interjections, and reviews."""
    passed = 0
    meta = agg.get("meta") if isinstance(agg.get("meta"), dict) else {}
    by_h = agg.get("by_harness") if isinstance(agg.get("by_harness"), dict) else {}

    # 1. Harness session conservation
    if by_h:
        h_tot = sum(safe_int(v.get("sessions"), 0) for v in by_h.values() if isinstance(v, dict))
        h_top = sum(safe_int(v.get("top_sessions"), 0) for v in by_h.values() if isinstance(v, dict))
        m_tot = safe_int(meta.get("total_sessions"), 0)
        m_top = safe_int(meta.get("top_level_sessions"), 0)
        if m_tot > 0 and h_tot != m_tot:
            _add_finding(findings, "session_sum_mismatch", "meta/by_harness", f"sum(by_harness.sessions)={h_tot} != meta.total_sessions={m_tot}")
        elif m_top > 0 and any(isinstance(v, dict) and "top_sessions" in v for v in by_h.values()) and h_top != m_top:
            _add_finding(findings, "top_session_sum_mismatch", "meta/by_harness", f"sum(by_harness.top_sessions)={h_top} != meta.top_level_sessions={m_top}")
        else:
            passed += 1

    # 2. Skill main/subagent split conservation
    st = [r for r in (agg.get("skill_table") or []) if isinstance(r, dict)]
    split_bad = [
        r.get("skill")
        for r in st
        if "main_loads" in r and "subagent_loads" in r
        and safe_int(r.get("main_loads"), 0) + safe_int(r.get("subagent_loads"), 0) != safe_int(r.get("mined_loads"), 0)
    ]
    if split_bad:
        _add_finding(findings, "skill_load_split_mismatch", "skill_table", f"main_loads + subagent_loads != mined_loads for: {', '.join(map(str, split_bad[:5]))}")
    else:
        passed += 1

    # 3. Token attribution conservation (when skill_costs.totals is present)
    sc = agg.get("skill_costs") if isinstance(agg.get("skill_costs"), dict) else {}
    totals = sc.get("totals") if isinstance(sc.get("totals"), dict) else {}
    if totals and "tokens_total" in totals:
        tot_t = safe_float(totals.get("tokens_total"), 0.0)
        attr_t = sum(safe_float(r.get("attributed_tokens_total"), 0.0) for r in (sc.get("per_skill") or []) if isinstance(r, dict))
        un_t = safe_float((sc.get("unattributed") or {}).get("tokens_total"), 0.0)
        pre_t = safe_float((sc.get("pre_load") or {}).get("tokens_total"), 0.0) if isinstance(sc.get("pre_load"), dict) else safe_float(totals.get("pre_load_tokens_total"), 0.0)
        if tot_t > 0 and (attr_t + un_t + pre_t) > tot_t * 1.005 + 100.0:
            _add_finding(findings, "token_conservation_overflow", "skill_costs", f"attributed+pre_load+unattributed ({attr_t+pre_t+un_t:.1f}) exceeds totals.tokens_total ({tot_t:.1f})")
        else:
            passed += 1

    # 4. Main-only interjection attribution conservation
    charts = agg.get("charts") if isinstance(agg.get("charts"), dict) else {}
    g_ij = charts.get("interjection_reasons") if isinstance(charts.get("interjection_reasons"), dict) else {}
    repos = [r for r in (agg.get("repositories") or []) if isinstance(r, dict)]
    ij_block = agg.get("interjections") if isinstance(agg.get("interjections"), dict) else {}
    ij_unattr = ij_block.get("unattributed_reasons") if isinstance(ij_block.get("unattributed_reasons"), dict) else {}
    ij_err = False
    if g_ij:
        g_red = safe_int(g_ij.get("redirect_goal"), 0)
        g_dbg = safe_int(g_ij.get("debugging"), 0)
        if repos:
            repo_red = sum(safe_int(r.get("unattributed_redirects"), 0) for r in repos)
            repo_dbg = sum(safe_int(r.get("unattributed_debugging"), 0) for r in repos)
            if repo_red > g_red:
                _add_finding(findings, "unattributed_redirects_exceed_global", "repositories", f"sum(repo.unattributed_redirects)={repo_red} > global redirect_goal={g_red}")
                ij_err = True
            if repo_dbg > g_dbg:
                _add_finding(findings, "unattributed_debugging_exceed_global", "repositories", f"sum(repo.unattributed_debugging)={repo_dbg} > global debugging={g_dbg}")
                ij_err = True
            for rk, gv in g_ij.items():
                r_sum = sum(safe_int((r.get("interjection_reasons") or {}).get(rk), 0) for r in repos)
                if r_sum > safe_int(gv, 0):
                    _add_finding(findings, "repo_interjection_overflow", "repositories", f"sum(repo.interjection_reasons[{rk!r}])={r_sum} > global={gv}")
                    ij_err = True
                    break
        for rk, uv in ij_unattr.items():
            gv = safe_int(g_ij.get(rk), 0)
            if safe_float(uv, 0.0) > gv + 0.05:
                _add_finding(findings, "unattributed_reason_exceeds_global", "interjections", f"unattributed_reasons[{rk!r}]={uv} > global={gv}")
                ij_err = True
                break
        sk_red = sum(safe_float(r.get("redirect_interjections"), 0.0) for r in st)
        if sk_red > g_red + 0.5:
            _add_finding(findings, "skill_redirects_exceed_global", "skill_table", f"sum(skill.redirect_interjections)={sk_red:.2f} > global redirect_goal={g_red}")
            ij_err = True
    if not ij_err:
        passed += 1

    # 5. Review escape repos consistency
    rev = agg.get("review_escapes") if isinstance(agg.get("review_escapes"), dict) else {}
    if rev and safe_int(rev.get("prs_reviewed"), 0) == 0 and (rev.get("repos") or []):
        _add_finding(findings, "unreviewed_repo_listed", "review_escapes", f"review_escapes.repos={rev.get('repos')} non-empty while prs_reviewed=0")
    else:
        passed += 1

    return passed


def _check_cross_section(agg, brief, brief_md, findings):
    """Verify hook recency, priority ordering/dedup, <24h diff guard, and routing evidence honesty."""
    passed = 0

    # 6. Hook health recency & verdict integrity
    hh = agg.get("hook_health") if isinstance(agg.get("hook_health"), dict) else {}
    hooks_rows = [h for h in (hh.get("hooks") or []) if isinstance(h, dict)]
    by_name = {str(h.get("hook") or ""): h for h in hooks_rows if h.get("hook")}
    hh_err = False
    for h in hooks_rows:
        if h.get("verdict") == "guarding" and safe_int(h.get("blocked"), 0) == 0:
            _add_finding(findings, "guarding_zero_blocks", "hook_health", f"hook {h.get('hook')!r} has verdict='guarding' with blocked=0")
            hh_err = True
    comp_fail = ((hh.get("compaction") or {}).get("failing_hooks")) or []
    for cname in comp_fail:
        row = by_name.get(cname)
        if row and (row.get("resolved_historical") or row.get("verdict") == "resolved_historical" or row.get("failing") is False):
            _add_finding(findings, "stale_compaction_failing_hook", "hook_health", f"compaction.failing_hooks contains resolved/stopped hook {cname!r}")
            hh_err = True
    brief_hh = brief.get("hook_health") if isinstance(brief.get("hook_health"), dict) else {}
    for srow in (brief_hh.get("top_slow") or []):
        sname = srow.get("hook") if isinstance(srow, dict) else ""
        row = by_name.get(sname)
        if row and (row.get("resolved_historical") or row.get("verdict") == "resolved_historical"):
            _add_finding(findings, "resolved_hook_in_top_slow", "agent_brief", f"agent_brief.hook_health.top_slow contains resolved hook {sname!r}")
            hh_err = True
    if not hh_err:
        passed += 1

    # 7. Agent brief priority ordering and deduplication
    p_acts = [a for a in (brief.get("priority_actions") or []) if isinstance(a, dict)]
    prio_err = False
    ranks = [_PRIO_RANK.get(str(a.get("priority") or ""), 9) for a in p_acts]
    if ranks != sorted(ranks):
        _add_finding(findings, "priority_actions_unsorted", "agent_brief", f"priority_actions out of order: {[a.get('priority') for a in p_acts]}")
        prio_err = True
    seen_kt = set()
    guard_hooks = set()
    escape_cats = set()
    for a in p_acts:
        k, tgt = str(a.get("kind") or ""), str(a.get("target") or "").strip()
        dedup_key = (k, tgt, str(a.get("action") or "").strip()) if k == "rule_addition" else (k, tgt)
        if dedup_key in seen_kt:
            _add_finding(findings, "duplicate_priority_action", "agent_brief", f"duplicate priority_action ({k}, {tgt!r})")
            prio_err = True
        seen_kt.add(dedup_key)
        if k == "guard_upstream_fix":
            guard_hooks.add(tgt)
        elif k == "review_escape_guard" and tgt.startswith("pre-push check (") and tgt.endswith(")"):
            escape_cats.add(tgt[len("pre-push check ("):-1])
        elif k == "flow_promote_to_check" and tgt.startswith("deterministic check (") and tgt.endswith(")"):
            escape_cats.add(tgt[len("deterministic check ("):-1])
    for a in p_acts:
        k, tgt = str(a.get("kind") or ""), str(a.get("target") or "").strip()
        if k == "agent_coaching" and any(tgt == f"Make {h} fire less" for h in guard_hooks):
            _add_finding(findings, "duplicate_guard_coaching_action", "agent_brief", f"agent_coaching {tgt!r} duplicates guard_upstream_fix")
            prio_err = True
        for cat in escape_cats:
            if k in ("agent_coaching", "skill_modify", "skill_create") and f"pre-push guard ({cat})" in tgt:
                _add_finding(findings, "duplicate_escape_guard_action", "agent_brief", f"{k} {tgt!r} duplicates review_escape_guard for ({cat})")
                prio_err = True
    if not prio_err:
        passed += 1

    # 8. <24h diff guard & clock-skew consistency
    diff = agg.get("diff_from_prev") if isinstance(agg.get("diff_from_prev"), dict) else {}
    diff_err = False
    if diff:
        eh = diff.get("elapsed_hours")
        if isinstance(eh, float) and eh == 0.0 and math.copysign(1.0, eh) < 0:
            _add_finding(findings, "negative_zero_elapsed_hours", "diff_from_prev", "diff_from_prev.elapsed_hours is -0.0")
            diff_err = True
        if diff.get("short_interval") is True:
            not_done = [r.get("rec_id") for r in (diff.get("accountability") or []) if isinstance(r, dict) and r.get("status") == "not_done"]
            if not_done:
                _add_finding(findings, "short_interval_not_done", "diff_from_prev", f"short_interval=True still has not_done recs: {not_done[:5]}")
                diff_err = True
            fnote = str(diff.get("freshness_note") or "")
            if not fnote or "24.0h ago (<24h)" in fnote:
                _add_finding(findings, "invalid_freshness_note", "diff_from_prev", f"invalid short_interval freshness_note: {fnote!r}")
                diff_err = True
    if not diff_err:
        passed += 1

    # 9. Routing evidence & fast-tier gating
    mr = agg.get("model_routing") if isinstance(agg.get("model_routing"), dict) else {}
    mr_err = False
    unck_list = [e for e in (mr.get("unchecked_side_effects") or []) if isinstance(e, dict)]
    mr_recs = [r for r in (mr.get("recommendations") or []) if isinstance(r, dict)]
    has_override = any(str(e.get("tier_source") or "").lower() == "override" for e in unck_list) or any(
        str(r.get("action") or "").upper() == "ADD_CHECK" and str(r.get("tier_source") or "").lower() == "override"
        for r in mr_recs
    )
    for rec in mr_recs:
        pkt = rec.get("evidence_packet") if isinstance(rec.get("evidence_packet"), dict) else {}
        for tf in (pkt.get("top_failures") or []):
            if isinstance(tf, dict) and _RAW_DICT_RE.search(str(tf.get("reason") or "")):
                _add_finding(findings, "raw_dict_in_routing_failure", "model_routing", f"raw dict repr in top_failures: {tf.get('reason')!r}")
                mr_err = True
                break
    if safe_int(mr.get("unchecked_side_effects_count"), len(unck_list)) > 0 and not has_override and brief_md:
        if "unchecked fast-tier side effects" in brief_md.lower():
            _add_finding(findings, "guessed_fast_tier_in_brief", "agent_brief", "Agent Brief hardcodes 'unchecked fast-tier side effects' without tier_source=='override'")
            mr_err = True
    if not mr_err:
        passed += 1

    return passed


def _check_html(agg, html, findings):
    """Verify DOM anchors, non-empty headings, scope disclosures, units, and text hygiene."""
    passed = 0
    insp = _HtmlInspector()
    insp.feed(html)
    vis = insp.visible_text
    meta = agg.get("meta") if isinstance(agg.get("meta"), dict) else {}

    # 10. Embedded agent_brief JSON parses cleanly
    parsed_brief = None
    if insp.agent_brief_raw is None:
        _add_finding(findings, "missing_agent_brief_json", "html", "missing <script id='debrief-agent-brief'> JSON payload")
    else:
        try:
            parsed_brief = json.loads(insp.agent_brief_raw)
            passed += 1
        except ValueError as exc:
            _add_finding(findings, "invalid_agent_brief_json", "html", f"malformed debrief-agent-brief JSON: {exc}")

    # 11. Visible HTML text hygiene (NaN, undefined, raw dicts, facets jargon, negative/signed zero)
    hyg_err = False
    if _NAN_UNDEF_RE.search(vis):
        _add_finding(findings, "html_nan_or_undefined", "html", "found 'NaN' or 'undefined' in visible HTML text")
        hyg_err = True
    if _RAW_DICT_RE.search(vis):
        _add_finding(findings, "html_raw_dict_error", "html", "found raw Python/JSON error dict repr in visible HTML text")
        hyg_err = True
    if _FACET_PROSE_RE.search(vis):
        _add_finding(findings, "html_facets_jargon", "html", "found internal 'facet(s)' jargon in visible HTML text")
        hyg_err = True
    m_jargon = _SCHEMA_JARGON_RE.search(vis)
    if m_jargon:
        _add_finding(findings, "html_schema_jargon", "html", f"found internal schema jargon {m_jargon.group(0)!r} in visible HTML text")
        hyg_err = True
    for surface_name, surface_txt in (("history", insp.history_visible_text), ("delta_strip", insp.delta_visible_text)):
        m_snap = _SNAP_ID_RE.search(surface_txt)
        if m_snap:
            _add_finding(findings, "html_snapshot_id_jargon", surface_name, f"found raw snapshot ID {m_snap.group(0)!r} in plain-English {surface_name} text")
            hyg_err = True
    # Check visible text + <title> tooltips for rendered -0.0 / -0.00 / +0.00 / +0.0% / -0.0%
    if _NEG_ZERO_RE.search(vis) or _SIGNED_ZERO_RE.search(vis):
        m = _NEG_ZERO_RE.search(vis) or _SIGNED_ZERO_RE.search(vis)
        _add_finding(findings, "html_signed_zero", "html", f"found signed zero {m.group(0)!r} in visible HTML text")
        hyg_err = True
    if not hyg_err:
        passed += 1

    # 12. Internal # anchor links & non-empty <h2> headings
    dom_err = False
    missing_anchors = sorted({a for a in insp.href_anchors if a not in insp.ids})
    if missing_anchors:
        _add_finding(findings, "broken_internal_anchors", "html", f"dangling # anchors: {', '.join(missing_anchors[:8])}")
        dom_err = True
    empty_h2 = [h["id"] or h["title"] for h in insp.headings if not h["has_body"]]
    if empty_h2:
        _add_finding(findings, "empty_h2_sections", "html", f"empty <h2> sections: {', '.join(empty_h2[:8])}")
        dom_err = True
    if not dom_err:
        passed += 1

    # 13. Scope disclosure under All projects (project is None)
    scope_err = False
    if not meta.get("project"):
        named_repos = [r for r in (meta.get("repos") or []) if isinstance(r, dict) and not r.get("unreadable") and str(r.get("name") or "").strip()]
        if named_repos and ("Lines changed (" not in html or "Merges (" not in html):
            _add_finding(findings, "missing_git_repo_scope", "masthead", "Masthead omits repo scope on Lines changed / Merges under All projects")
            scope_err = True
        rev = agg.get("review_escapes") if isinstance(agg.get("review_escapes"), dict) else {}
        if safe_int(rev.get("prs_reviewed"), 0) > 0 and (rev.get("repos") or []):
            if "Post-Push PR Review Catches &amp; Escape Rate (" not in html:
                _add_finding(findings, "missing_review_repo_scope", "skills", "PR Review Catches card omits repo scope under All projects")
                scope_err = True
        pc = agg.get("papercuts") if isinstance(agg.get("papercuts"), dict) else {}
        if pc and (pc.get("repos") or []):
            if "Papercut Issues (" not in html:
                _add_finding(findings, "missing_papercuts_repo_scope", "skills", "Papercut Issues tile omits repo scope under All projects")
                scope_err = True
    cp_h = ((agg.get("changepoints") or {}).get("hooks")) if isinstance(agg.get("changepoints"), dict) else None
    by_h = agg.get("by_harness") if isinstance(agg.get("by_harness"), dict) else {}
    if isinstance(cp_h, dict) and (cp_h.get("harnesses") or []) and by_h:
        if set(cp_h["harnesses"]) < set(by_h) and 'hooks/</strong> <span class="meta-sub">(' not in html:
            _add_finding(findings, "missing_changepoint_harness_scope", "changepoints", "Post-Edit Impact hooks/ row omits matched harness scope")
            scope_err = True
    if not scope_err:
        passed += 1

    # 14. Chart headers, units, and honest labels
    lbl_err = False
    for title in ("Primary Friction Types", "What You Wanted"):
        idx = html.find(f'<div class="chart-title">{title}</div>')
        if idx != -1:
            snip = html[idx:idx + 450]
            if "bar-row" in snip and (">Sessions<" in snip or "Occurrences" not in snip):
                _add_finding(findings, "wrong_occurrence_header", "charts", f"{title!r} chart uses Sessions instead of Occurrences")
                lbl_err = True
    if 'id="section-hook-health"' in html:
        if ">Last Seen<" in html or "Last Issue / Activity" not in html:
            _add_finding(findings, "wrong_hook_date_header", "hook_health", "Hook Health table must use 'Last Issue / Activity' header")
            lbl_err = True
    if "Skill Quality Flywheel" in html and ">Tokens Tracked<" in html:
        _add_finding(findings, "ambiguous_flywheel_tokens_label", "skills", "Skill Quality Flywheel uses 'Tokens Tracked' instead of 'Skill-Attributed Tokens'")
        lbl_err = True
    if "(active median:" in vis:
        _add_finding(findings, "misleading_active_median", "coaching", "Coaching Playbook uses 'active median:' instead of 'overall median:'")
        lbl_err = True
    mr = agg.get("model_routing") if isinstance(agg.get("model_routing"), dict) else {}
    unck_list = [e for e in (mr.get("unchecked_side_effects") or []) if isinstance(e, dict)]
    mr_recs = [r for r in (mr.get("recommendations") or []) if isinstance(r, dict)]
    has_override = any(str(e.get("tier_source") or "").lower() == "override" for e in unck_list) or any(
        str(r.get("action") or "").upper() == "ADD_CHECK" and str(r.get("tier_source") or "").lower() == "override"
        for r in mr_recs
    )
    if safe_int(mr.get("unchecked_side_effects_count"), len(unck_list)) > 0 and not has_override:
        if "Unchecked Fast-Tier Side Effects" in vis or "fast-tier session(s) ran irreversible side effects" in vis:
            _add_finding(findings, "guessed_fast_tier_in_html", "model_routing", "HTML hardcodes 'fast-tier' on heuristic unchecked side-effect session")
            lbl_err = True
    if not lbl_err:
        passed += 1

    # 15. Delta Strip presence & mathematical consistency
    delta_err = False
    diff = agg.get("diff_from_prev") if isinstance(agg.get("diff_from_prev"), dict) else {}
    has_diff = bool(diff and diff.get("prev_snapshot_id"))
    is_unchanged = bool(
        (diff.get("unchanged_since_prev") if has_diff else False)
        or (meta.get("unchanged_since_prev") is True and has_diff)
    )
    if "section-delta-strip" in insp.ids:
        if is_unchanged:
            if insp.delta_strip_unchanged != "true" or "Nothing Changed Since Your Last Run" not in insp.delta_visible_text:
                _add_finding(findings, "delta_strip_unchanged_mismatch", "delta_strip", "unchanged_since_prev=True must render calm 'Nothing Changed Since Your Last Run' state")
                delta_err = True
            nc_entry = insp.delta_metrics.get("new-chats")
            if nc_entry and safe_int(nc_entry.get("value"), 0) != 0:
                _add_finding(findings, "delta_strip_fake_chats_on_unchanged", "delta_strip", f"unchanged run claimed new-chats={nc_entry.get('value')!r}")
                delta_err = True
        elif has_diff:
            dvis_low = insp.delta_visible_text.lower()
            if "new chats" in dvis_low or "new pr catches" in dvis_low:
                _add_finding(
                    findings,
                    "misleading_delta_strip_window_label",
                    "delta_strip",
                    "Delta Strip must label rolling-window changes as net window changes, not literal 'New chats' / 'New PR catches'",
                )
                delta_err = True
            kd = diff.get("kpi_deltas") if isinstance(diff.get("kpi_deltas"), dict) else {}
            nc_entry = insp.delta_metrics.get("new-chats")
            ts_kd = kd.get("top_level_sessions") if isinstance(kd.get("top_level_sessions"), dict) else {}
            if nc_entry and ts_kd.get("prev") is not None and ts_kd.get("curr") is not None:
                exp_nc = safe_int(ts_kd["curr"], 0) - safe_int(ts_kd["prev"], 0)
                got_nc = safe_int(nc_entry.get("value"), exp_nc + 1)
                if got_nc != exp_nc:
                    _add_finding(findings, "delta_strip_chats_mismatch", "delta_strip", f"Delta Strip new-chats={got_nc} != diff_from_prev expected {exp_nc}")
                    delta_err = True
            vf_entry = insp.delta_metrics.get("verified-fixes")
            if vf_entry is not None:
                acct_rows = diff.get("accountability")
                if isinstance(acct_rows, list) and acct_rows:
                    exp_vf = sum(1 for r in acct_rows if isinstance(r, dict) and r.get("status") == "implemented_verified")
                else:
                    exp_vf = safe_int((diff.get("accountability_counts") or {}).get("implemented_verified"), 0)
                got_vf = safe_int(vf_entry.get("value"), -1)
                if got_vf != exp_vf:
                    _add_finding(findings, "delta_strip_verified_fixes_mismatch", "delta_strip", f"Delta Strip verified-fixes={got_vf} != diff_from_prev expected {exp_vf}")
                    delta_err = True
            epc_entry = insp.delta_metrics.get("errors-per-chat")
            epc_kd = kd.get("errors_per_chat") if isinstance(kd.get("errors_per_chat"), dict) else {}
            if epc_kd.get("prev") is None or epc_kd.get("curr") is None:
                epc_kd = kd.get("errors_per_session") if isinstance(kd.get("errors_per_session"), dict) else {}
            if epc_entry and epc_kd.get("prev") is not None and epc_kd.get("curr") is not None:
                exp_p = round(safe_float(epc_kd["prev"], 0.0), 2)
                exp_c = round(safe_float(epc_kd["curr"], 0.0), 2)
                got_p = safe_float(epc_entry.get("prev"), -999.0)
                got_c = safe_float(epc_entry.get("curr"), -999.0)
                if abs(got_p - exp_p) > 0.011 or abs(got_c - exp_c) > 0.011:
                    _add_finding(findings, "delta_strip_errors_mismatch", "delta_strip", f"Delta Strip errors/chat ({got_p} -> {got_c}) != expected ({exp_p} -> {exp_c})")
                    delta_err = True
            pr_entry = insp.delta_metrics.get("new-pr-catches")
            sp_kd = kd.get("serious_pr_bugs") if isinstance(kd.get("serious_pr_bugs"), dict) else {}
            if pr_entry and sp_kd.get("prev") is not None and sp_kd.get("curr") is not None:
                exp_pr = safe_int(sp_kd["curr"], 0) - safe_int(sp_kd["prev"], 0)
                got_pr = safe_int(pr_entry.get("value"), exp_pr + 1)
                if got_pr != exp_pr:
                    _add_finding(findings, "delta_strip_pr_catches_mismatch", "delta_strip", f"Delta Strip new-pr-catches={got_pr} != diff_from_prev expected {exp_pr}")
                    delta_err = True
            hs_entry = insp.delta_metrics.get("health-score")
            rd = diff.get("radar_diff") if isinstance(diff.get("radar_diff"), dict) else {}
            mp = rd.get("mean_score_prev") if rd.get("mean_score_prev") is not None else rd.get("area_prev")
            mc = rd.get("mean_score_curr") if rd.get("mean_score_curr") is not None else rd.get("area_curr")
            if hs_entry and mp is not None and mc is not None:
                exp_sp = round(safe_float(mp, 0.0) * 100.0, 1)
                exp_sc = round(safe_float(mc, 0.0) * 100.0, 1)
                exp_sd = round(exp_sc - exp_sp, 1)
                got_sp = safe_float(hs_entry.get("prev"), -999.0)
                got_sc = safe_float(hs_entry.get("curr"), -999.0)
                got_sd = safe_float(hs_entry.get("value"), -999.0)
                if abs(got_sp - exp_sp) > 0.11 or abs(got_sc - exp_sc) > 0.11 or abs(got_sd - exp_sd) > 0.11:
                    _add_finding(
                        findings,
                        "delta_strip_health_score_mismatch",
                        "delta_strip",
                        f"Delta Strip health-score ({got_sp} -> {got_sc}, delta={got_sd}) != expected ({exp_sp} -> {exp_sc}, delta={exp_sd})",
                    )
                    delta_err = True
    elif is_unchanged and has_diff:
        _add_finding(findings, "missing_delta_strip_unchanged", "delta_strip", "unchanged_since_prev=True with diff_from_prev but #section-delta-strip is missing")
        delta_err = True
    if not delta_err:
        passed += 1

    # 16. Two-tab / History & Progress structural integrity
    hist_err = False
    has_hist_tab = "tab-history" in insp.ids
    has_hist_panel = "panel-history" in insp.ids
    if has_hist_tab != has_hist_panel:
        _add_finding(findings, "broken_history_tabs", "history", f"mismatched history tab ({has_hist_tab}) vs panel ({has_hist_panel})")
        hist_err = True
    elif has_hist_panel:
        if not insp.has_tablist or not {"current", "history"}.issubset(insp.tab_views):
            _add_finding(findings, "invalid_mode_switcher", "history", "History tab present without accessible role='tablist' current/history tabs")
            hist_err = True
        css_low = insp.css_text.lower()
        for tok in ("--direction", "--subtle", "--line", "#ffffff"):
            if tok not in css_low:
                _add_finding(findings, "missing_high_contrast_tab_tokens", "history", f"CSS missing required mode-switcher theme token {tok!r}")
                hist_err = True
                break
        if not {"current", "history"}.issubset(insp.masthead_views):
            _add_finding(findings, "missing_history_masthead", "history", f"expected both current and history masthead KPI sets, got {sorted(insp.masthead_views)}")
            hist_err = True
        if not {"current", "history"}.issubset(insp.nav_views):
            _add_finding(findings, "missing_history_nav", "history", f"expected both current and history .site-nav link sets, got {sorted(insp.nav_views)}")
            hist_err = True
        req_hist_sections = ("history-start-now", "history-mistakes", "history-pr-bugs", "history-fixes")
        missing_hs = [sid for sid in req_hist_sections if sid not in insp.ids]
        if missing_hs:
            _add_finding(findings, "missing_history_sections", "history", f"missing History sections: {', '.join(missing_hs)}")
            hist_err = True
        cp_txt = (insp.history_kpis.get("checkpoints") or "").replace(",", "").strip()
        cp_val = safe_int(cp_txt, 0)
        if cp_val < 2:
            _add_finding(findings, "invalid_history_checkpoint_count", "history", f"History tab rendered with checkpoints={cp_val} (<2)")
            hist_err = True
        for kpi_key, card_key in (
            ("errors-per-chat", "errors-per-chat"),
            ("clean-prs", "clean-prs-pct"),
            ("skills-self-loaded", "skills-self-loaded-pct"),
            ("fixes-verified", "fixes-verified"),
        ):
            has_kpi = kpi_key in insp.history_kpis
            has_card = card_key in insp.journey_cards
            if not has_kpi or not has_card:
                missing_parts = []
                if not has_kpi:
                    missing_parts.append(f"masthead KPI {kpi_key!r}")
                if not has_card:
                    missing_parts.append(f"Section 01 card {card_key!r}")
                _add_finding(
                    findings,
                    "history_kpi_journey_missing",
                    "history",
                    f"History tab missing {' and '.join(missing_parts)}",
                )
                hist_err = True
                continue
            kpi_v = " ".join(insp.history_kpis[kpi_key].split())
            card_v = " ".join(insp.journey_cards[card_key]["value"].split())
            if kpi_v != card_v:
                _add_finding(
                    findings,
                    "history_kpi_journey_mismatch",
                    "history",
                    f"History masthead {kpi_key}={kpi_v!r} disagrees with Section 01 {card_key}={card_v!r}",
                )
                hist_err = True
        for card_key, card in insp.journey_cards.items():
            card_v = card.get("value", "").strip()
            card_note = card.get("note", "").strip().lower()
            if card_v and card_v != "—" and any(
                phrase in card_note for phrase in ("no pr reviews synced yet", "not measured yet", "not enough data yet")
            ):
                _add_finding(
                    findings,
                    "history_measured_metric_empty_note",
                    "history",
                    f"History Section 01 {card_key}={card_v!r} paired with unmeasured note {card.get('note')!r}",
                )
                hist_err = True
    if not hist_err:
        passed += 1

    # 17. Flow Determinism DOM parity (when #section-flow-determinism is rendered).
    fd = agg.get("flow_determinism") if isinstance(agg.get("flow_determinism"), dict) else {}
    fd_k = fd.get("summary_kpis") if isinstance(fd.get("summary_kpis"), dict) else {}
    if "section-flow-determinism" in insp.ids and fd_k:
        det_dom_err = False
        vr_agg = fd_k.get("verification_rate_pct")
        vr_dom = insp.det_metrics.get("verification-rate")
        if vr_agg is not None and vr_dom not in (None, ""):
            if abs(safe_float(vr_dom, -999.0) - safe_float(vr_agg, 0.0)) > 0.15:
                _add_finding(
                    findings,
                    "det_html_consistency",
                    "html",
                    f"Flow Determinism tile verification-rate={vr_dom!r} disagrees with aggregate {vr_agg!r}",
                )
                det_dom_err = True
        rc_dom = insp.det_metrics.get("repeated-chains")
        if rc_dom not in (None, "") and safe_int(rc_dom, -1) != safe_int(fd_k.get("repeated_chains_count"), 0):
            _add_finding(
                findings,
                "det_html_consistency",
                "html",
                f"Flow Determinism tile repeated-chains={rc_dom!r} != {fd_k.get('repeated_chains_count')!r}",
            )
            det_dom_err = True
        if not det_dom_err:
            passed += 1

    return passed, parsed_brief


def _check_flow_determinism(agg, brief, findings):
    """Verify Flow Determinism conservation, false-green bounds, chain privacy, and brief rung ordering."""
    passed = 0
    fd = agg.get("flow_determinism")
    if isinstance(fd, dict):
        kpis = fd.get("summary_kpis") if isinstance(fd.get("summary_kpis"), dict) else {}
        ver = fd.get("verification") if isinstance(fd.get("verification"), dict) else {}
        fg = fd.get("false_green") if isinstance(fd.get("false_green"), dict) else {}

        # 1. Verification conservation + no fabricated rate when code_editing_sessions == 0.
        code_n = safe_int(kpis.get("code_editing_sessions"), 0)
        ver_n = safe_int(kpis.get("verified_after_last_edit"), 0)
        unv_n = safe_int(kpis.get("unverified_finishes"), 0)
        vr = kpis.get("verification_rate_pct")
        ver_err = False
        if ver_n + unv_n != code_n:
            _add_finding(
                findings,
                "det_verification_conservation",
                "flow_determinism",
                f"verified ({ver_n}) + unverified ({unv_n}) != code_editing_sessions ({code_n})",
            )
            ver_err = True
        if code_n == 0 and vr is not None:
            _add_finding(
                findings,
                "det_verification_conservation",
                "flow_determinism",
                f"verification_rate_pct={vr!r} must be None when code_editing_sessions == 0",
            )
            ver_err = True
        elif code_n > 0 and vr is not None:
            expected_vr = round(100.0 * ver_n / float(code_n), 1)
            if abs(safe_float(vr, -1.0) - expected_vr) > 0.15:
                _add_finding(
                    findings,
                    "det_verification_conservation",
                    "flow_determinism",
                    f"verification_rate_pct={vr!r} != expected {expected_vr!r}",
                )
                ver_err = True
        if not ver_err:
            passed += 1

        # 2. False-green bounds & non-timing-noise strictness.
        fg_err = False
        jg = safe_int(fg.get("joined_green_sessions"), 0)
        fgs = safe_int(fg.get("false_green_sessions"), 0)
        ufg = safe_int(fg.get("unverified_false_greens"), 0)
        wfg = safe_int(fg.get("weak_check_false_greens"), 0)
        if fgs > jg or (ufg + wfg) > fgs:
            _add_finding(
                findings,
                "det_false_green_honesty",
                "flow_determinism",
                f"false-green bounds violated: unverified={ufg}, weak={wfg}, false_green={fgs}, joined_green={jg}",
            )
            fg_err = True
        if fg.get("status") != "available" and fg.get("false_green_rate_pct") is not None:
            _add_finding(
                findings,
                "det_false_green_honesty",
                "flow_determinism",
                f"false_green_rate_pct={fg.get('false_green_rate_pct')!r} must be None when status={fg.get('status')!r}",
            )
            fg_err = True
        rev = agg.get("review_escapes") if isinstance(agg.get("review_escapes"), dict) else {}
        if rev and safe_int(rev.get("prs_reviewed"), 0) > 0:
            if safe_int(rev.get("real_p0"), 0) + safe_int(rev.get("real_p1"), 0) == 0 and fgs > 0:
                _add_finding(
                    findings,
                    "det_false_green_honesty",
                    "flow_determinism",
                    f"false_green_sessions={fgs} despite zero real P0/P1 escapes",
                )
                fg_err = True
        if not fg_err:
            passed += 1

        # 3. Command-chain privacy & spread floors.
        chain_err = False
        for ch in (fd.get("repeated_chains") or []):
            if not isinstance(ch, dict):
                continue
            cstr = str(ch.get("chain") or "")
            if safe_int(ch.get("sessions"), 0) < 3 or safe_int(ch.get("steps"), 0) < 2:
                _add_finding(
                    findings,
                    "det_threshold_honesty",
                    "flow_determinism",
                    f"repeated_chains entry {cstr!r} violates spread/length floor (sessions={ch.get('sessions')}, steps={ch.get('steps')})",
                )
                chain_err = True
            if _TOKEN_PREFIX_RE.search(cstr) or _HOME_PATH_RE.search(cstr) or _URL_USERINFO_RE.search(cstr):
                _add_finding(
                    findings,
                    "det_chain_privacy",
                    "flow_determinism",
                    f"repeated_chains entry leaked secret/path pattern: {cstr!r}",
                )
                chain_err = True
        if not chain_err:
            passed += 1

    # 4. Brief determinism-rung ordering within priority tiers + ESCALATE spread guard.
    ord_err = False
    actions = (brief or {}).get("priority_actions") if isinstance(brief, dict) else []
    prev_key = None
    for act in (actions or []):
        if not isinstance(act, dict) or act.get("determinism_rung") is None:
            continue
        cur_key = (_PRIO_RANK.get(act.get("priority"), 9), safe_int(act.get("determinism_rung"), 4))
        if prev_key is not None and cur_key < prev_key:
            _add_finding(
                findings,
                "det_brief_hierarchy",
                "agent_brief",
                f"priority_actions out of determinism order: {cur_key} after {prev_key} ({act.get('kind')})",
            )
            ord_err = True
            break
        prev_key = cur_key
    mr = agg.get("model_routing") if isinstance(agg.get("model_routing"), dict) else {}
    for rec in (mr.get("recommendations") or []):
        if isinstance(rec, dict) and str(rec.get("action") or "").upper() == "ESCALATE":
            epkt = rec.get("evidence_packet") if isinstance(rec.get("evidence_packet"), dict) else {}
            if epkt.get("outlier_session_concentrated") is True:
                _add_finding(
                    findings,
                    "det_threshold_honesty",
                    "model_routing",
                    f"ESCALATE emitted for outlier-concentrated target {rec.get('target')!r}",
                )
                ord_err = True
    if not ord_err:
        passed += 1
    return passed


def audit_report(agg, html=None, syn=None):
    """Run all deterministic report-truth invariant checks and return a structured result dict."""
    if not isinstance(agg, dict):
        raise ValueError("aggregate must be a JSON object")
    findings = []
    passed = _check_conservation(agg, findings)
    parsed_brief = None
    if html is not None:
        html_passed, parsed_brief = _check_html(agg, html, findings)
        passed += html_passed
    brief = parsed_brief if isinstance(parsed_brief, dict) else build_agent_brief(agg, syn)
    brief_md = format_agent_brief_markdown(agg, syn)
    passed += _check_cross_section(agg, brief, brief_md, findings)
    passed += _check_flow_determinism(agg, brief, findings)
    return {
        "ok": len(findings) == 0,
        "checks_passed": passed,
        "checks_failed": len(findings),
        "findings": findings,
    }


def _load_json(path, label):
    try:
        with open(path, encoding="utf-8") as fh:
            data = json.load(fh)
    except (OSError, ValueError) as exc:
        sys.stderr.write(f"debrief audit: cannot read {label} {path!r}: {exc}\n")
        raise SystemExit(2)
    if not isinstance(data, dict):
        sys.stderr.write(f"debrief audit: {label} {path!r} must be a JSON object\n")
        raise SystemExit(2)
    return data


def main(argv=None):
    ap = argparse.ArgumentParser(prog="debrief-audit", description="Verify deterministic report-truth invariants.")
    ap.add_argument("--aggregate", required=True, help="Path to aggregate.json")
    ap.add_argument("--html", default="", help="Optional path to rendered report.html")
    ap.add_argument("--synthesis", default="", help="Optional path to synthesis.json")
    ap.add_argument("--json", action="store_true", dest="as_json", help="Emit JSON result")
    args = ap.parse_args(argv)

    agg = _load_json(args.aggregate, "--aggregate")
    syn = _load_json(args.synthesis, "--synthesis") if args.synthesis else None
    html = None
    if args.html:
        try:
            with open(args.html, encoding="utf-8") as fh:
                html = fh.read()
        except OSError as exc:
            sys.stderr.write(f"debrief audit: cannot read --html {args.html!r}: {exc}\n")
            return 2

    res = audit_report(agg, html=html, syn=syn)
    if args.as_json:
        sys.stdout.write(json.dumps(res, indent=2, sort_keys=True) + "\n")
    else:
        if res["ok"]:
            sys.stdout.write(f"AUDIT PASS: {res['checks_passed']} invariant groups verified, 0 findings.\n")
        else:
            sys.stdout.write(f"AUDIT FAIL: {res['checks_failed']} finding(s) ({res['checks_passed']} groups passed):\n")
            for f in res["findings"]:
                sys.stdout.write(f"  - [{f['code']}] ({f['section']}): {f['message']}\n")
    return 0 if res["ok"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
