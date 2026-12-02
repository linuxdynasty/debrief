#!/usr/bin/env bash
# scripts/tests/test-debrief-pareto-remove.sh — Wave A2 regression suite:
# 1. Top-25 truncation never triggers false-positive REMOVE for active skills #26..#30.
# 2. REMOVE is gated on days_active >= 14 and unfiltered multi-harness scope.
# 3. Observational-only skills produce observational_scatter (zero portfolio_dominated,
#    zero Pareto MODIFY recs, confounding disclaimer in HTML, no "Outperformed by").
# 4. Controlled eval fronts (eval_win_rate / trigger_f1) enforce noise margins and
#    stratify by quality_source / explicit stratum without hardcoded repo skill lists.
# 5. Version fronts keep tool_errors_delta and latency_delta_s separate, preserve
#    negative cost_delta token savings in hypervolume, and never substitute
#    mean_portfolio_hv for absent mean_version_hv in pareto or diff snapshots.
set -euo pipefail

KIT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
DEBRIEF="${KIT_DIR}/scripts/debrief.sh"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# 1. Unit tests: Top-25 active_skills, REMOVE gating (days_active & harness_filter),
#    observational scatter vs controlled eval Pareto fronts, noise bands, and version HV math.
python3 -B - "${KIT_DIR}/scripts/lib" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])

import debrief_common as dc
import debrief_diff as dd
import debrief_hooks as dh
import debrief_insights as di
import debrief_pareto as dp
import debrief_render_pareto as drp

# --- 1a. Top-25 truncation REMOVE protection ---
mined = {f"skill-{i:02d}": 40 - i for i in range(1, 31)}
mined["zero-count-noise"] = 0
skill_table, hooks_summary = dh._aggregate_hooks([], mined)
assert len(skill_table) == 25, f"display skill_table should stay capped at 25: {len(skill_table)}"
active = hooks_summary["active_skills"]
assert len(active) == 30, f"expected 30 active skills, got {len(active)}: {active}"
assert "zero-count-noise" not in active
assert all(f"skill-{i:02d}" in active for i in range(26, 31))

skill_sizes = {f"skill-{i:02d}": 4096 for i in range(1, 31)}
skill_sizes["truly-unused"] = 4096

recs_14 = di.build_skill_recommendations(
    skill_table, [], skill_sizes, {}, days_active=14, active_skills=active
)
rem_targets = [r["target"] for r in recs_14 if r["action"] == "remove"]
assert rem_targets == ["truly-unused"], f"skills #26..#30 must never be flagged REMOVE: {rem_targets}"

# --- 1b. REMOVE gating: days_active < 14 and active harness_filter ---
recs_short = di.build_skill_recommendations(
    skill_table, [], skill_sizes, {}, days_active=13, active_skills=active
)
assert [r for r in recs_short if r["action"] == "remove"] == [], f"days_active<14 must emit 0 REMOVE: {recs_short}"

recs_filtered = di.build_skill_recommendations(
    skill_table, [], skill_sizes, {}, days_active=30, active_skills=active, harness_filter="claude"
)
assert [r for r in recs_filtered if r["action"] == "remove"] == [], f"harness_filter must emit 0 REMOVE: {recs_filtered}"

recs_all = di.build_skill_recommendations(
    skill_table, [], skill_sizes, {}, days_active=14, active_skills=active, harness_filter="all"
)
assert [r["target"] for r in recs_all if r["action"] == "remove"] == ["truly-unused"]

# Direct Python callers passing all 7 VALID_HARNESSES (as list, set, or CSV) are unfiltered; strict subsets are filtered.
for unfiltered in (list(dc.VALID_HARNESSES), set(dc.VALID_HARNESSES), ",".join(dc.VALID_HARNESSES)):
    recs_full = di.build_skill_recommendations(
        skill_table, [], skill_sizes, {}, days_active=14, active_skills=active, harness_filter=unfiltered
    )
    assert [r["target"] for r in recs_full if r["action"] == "remove"] == ["truly-unused"], (
        f"all VALID_HARNESSES ({unfiltered!r}) must be treated as unfiltered: {recs_full}"
    )

for subset in (["claude", "codex"], "claude,codex", list(dc.VALID_HARNESSES)[:-1]):
    recs_sub = di.build_skill_recommendations(
        skill_table, [], skill_sizes, {}, days_active=30, active_skills=active, harness_filter=subset
    )
    assert [r for r in recs_sub if r["action"] == "remove"] == [], (
        f"strict harness subset ({subset!r}) must emit 0 REMOVE: {recs_sub}"
    )

# Even a low-win-rate eval skill emits zero REMOVE when days_active < 14 or harness_filter is active.
bad_eval_table = [{
    "skill": "bad-eval", "mined_loads": 6, "hook_loads": 0, "forced_pct": None,
    "estimated_context_tax_tokens": 1000, "error_rate_per_session": 0.1,
    "papercut_open": 0, "redirect_interjections": 0,
    "eval_win_rate": 0.20, "eval_noise_band": 0.05, "eval_pass_rate": 0.20,
}]
for kwargs in ({"days_active": 7}, {"days_active": 30, "harness_filter": "codex"}):
    r_bad = di.build_skill_recommendations(bad_eval_table, [], {"bad-eval": 2000, "dormant": 2000}, {}, **kwargs)
    assert [r for r in r_bad if r["action"] == "remove"] == [], f"expected 0 REMOVE for {kwargs}: {r_bad}"
    assert any(r["action"] == "modify" and r["target"] == "bad-eval" for r in r_bad), r_bad

# --- 1c. Observational-only skills: scatter only, zero portfolio_dominated, zero Pareto MODIFY ---
obs_rows = [
    {"skill": "easy-skill", "mined_loads": 20, "hook_loads": 10, "forced_pct": 0.0, "estimated_context_tax_tokens": 2_000_000, "error_rate_per_session": 0.0, "redirect_interjections": 0},
    {"skill": "hard-debug-skill", "mined_loads": 15, "hook_loads": 10, "forced_pct": 40.0, "estimated_context_tax_tokens": 30_000_000, "error_rate_per_session": 3.5, "redirect_interjections": 9},
]
obs_res = dp.compute_pareto_analysis(obs_rows)
assert obs_res["portfolio_fronts"] == [], obs_res
assert obs_res["portfolio_dominated"] == [], obs_res
assert obs_res["summary"]["mean_version_hv"] is None
assert obs_res["summary"]["mean_portfolio_hv"] is None
assert obs_res["summary"]["observational_skills_count"] == 2
assert len(obs_res["observational_scatter"]) == 2
for pt in obs_res["observational_scatter"]:
    for key in ("skill", "loads", "overhead_per_load", "friction_per_load", "error_rate_per_session", "redirect_rate_per_load", "forced_rate"):
        assert key in pt, f"missing {key} in observational_scatter point: {pt}"
    assert "effectiveness" not in pt, f"circular effectiveness must not be emitted on observational point: {pt}"

obs_card = dp.render_pareto_card({"pareto": obs_res})
assert "Observational Cost vs. Friction Scatter" in obs_card
assert "confounded by task complexity" in obs_card
assert "Outperformed By" not in obs_card and "Outperformed by" not in obs_card
assert "Strictly Pareto-dominated" not in obs_card

# Direct XSS escaping & zero-loads safety in debrief_render_pareto.py (skill, harness, head_sha, dominated_by).
xss_pareto = {
    "portfolio_fronts": [{
        "stratum": "eval_win_rate",
        "quality_source": "eval_win_rate",
        "skills_count": 2,
        "knee_skill": '<script>alert(1)</script>"f',
        "hypervolume": 0.5,
        "frontier": [{
            "skill": '<script>alert(1)</script>"f',
            "loads": 0,
            "effectiveness": 0.90,
            "overhead_per_load": 1000.0,
            "friction_per_load": 0.10,
            "pareto_status": "frontier",
            "is_knee": True,
            "dominated_by": [],
        }],
        "dominated": [{
            "skill": '<script>dom</script>"d',
            "loads": 0,
            "effectiveness": 0.50,
            "overhead_per_load": 5000.0,
            "friction_per_load": 0.50,
            "pareto_status": "dominated",
            "is_knee": False,
            "dominated_by": ['<script>peer</script>"p'],
        }],
    }],
    "version_fronts": [{
        "skill": '<script>vf</script>"v',
        "harness": '<script>vh</script>"h',
        "head_regressed": True,
        "hypervolume": 0.4,
        "frontier": [{"sha": '<script>ok</script>"1', "is_knee": True}],
        "dominated": [{"sha": '<script>bad</script>"2'}],
    }],
    "head_regressions": [{
        "skill": '<script>reg</script>"r',
        "harness": '<script>rh</script>"h',
        "head_sha": '<script>sha</script>"s',
        "dominated_by": ['<script>base</script>"b'],
    }],
    "observational_scatter": [{
        "skill": '<script>obs</script>"o',
        "loads": 0,
        "overhead_per_load": 1000.0,
        "friction_per_load": 0.25,
        "error_rate_per_session": 0.10,
        "redirect_rate_per_load": 0.10,
        "forced_rate": 0.0,
    }],
}
xss_html = drp.render_pareto_card({"pareto": xss_pareto})
assert "<script>" not in xss_html, f"raw <script> leaked into pareto HTML: {xss_html}"
for expected in (
    "&lt;script&gt;alert(1)&lt;/script&gt;&quot;f",
    "&lt;script&gt;dom&lt;/script&gt;&quot;d",
    "&lt;script&gt;peer&lt;/script&gt;&quot;p",
    "&lt;script&gt;vf&lt;/script&gt;&quot;v",
    "&lt;script&gt;vh&lt;/script&gt;&quot;h",
    "&lt;script&gt;ok&lt;/script&gt;&quot;1*",
    "&lt;script&gt;bad&lt;/script&gt;&quot;2",
    "&lt;script&gt;reg&lt;/script&gt;&quot;r",
    "&lt;script&gt;rh&lt;/script&gt;&quot;h",
    "&lt;script&gt;sha&lt;/script&gt;&quot;s",
    "&lt;script&gt;base&lt;/script&gt;&quot;b",
    "&lt;script&gt;obs&lt;/script&gt;&quot;o",
):
    assert expected in xss_html, f"expected escaped token {expected!r} in rendered pareto HTML"

obs_recs = di.build_skill_recommendations(obs_rows, [], {}, {}, days_active=14, pareto=obs_res)
for r in obs_recs:
    assert "Strictly Pareto-dominated" not in r["reason"], r

# Defense-in-depth: even a legacy operational entry in portfolio_dominated never triggers Pareto MODIFY.
legacy_fake = {
    "portfolio_dominated": [{
        "skill": "hard-debug-skill", "quality_source": "operational", "stratum": "execution",
        "dominated_by": ["easy-skill"], "effectiveness": 0.2, "overhead_per_load": 2_000_000.0, "friction_per_load": 4.5,
    }]
}
legacy_recs = di.build_skill_recommendations(obs_rows, [], {}, {}, days_active=14, pareto=legacy_fake)
for r in legacy_recs:
    assert "Strictly Pareto-dominated" not in r["reason"], r

# --- 1d. Controlled eval fronts: noise bands & unbiased stratification ---
noisy_eval_rows = [
    {"skill": "eval-a", "mined_loads": 10, "hook_loads": 0, "estimated_context_tax_tokens": 5_000_000, "error_rate_per_session": 0.20, "redirect_interjections": 0, "eval_win_rate": 0.801, "eval_noise_band": 0.0},
    {"skill": "eval-b", "mined_loads": 10, "hook_loads": 0, "estimated_context_tax_tokens": 5_001_000, "error_rate_per_session": 0.201, "redirect_interjections": 0, "eval_win_rate": 0.800, "eval_noise_band": 0.0},
]
noisy_res = dp.compute_pareto_analysis(noisy_eval_rows)
assert noisy_res["portfolio_dominated"] == [], f"0.001 jitter must not trigger dominance: {noisy_res}"
assert len(noisy_res["portfolio_fronts"][0]["frontier"]) == 2

# Clear separation above noise band DOES dominate, and eshu skill names are NOT segregated into review_diagnostic.
clear_eval_rows = [
    {"skill": "code-review", "mined_loads": 10, "hook_loads": 0, "estimated_context_tax_tokens": 5_000_000, "error_rate_per_session": 0.2, "redirect_interjections": 0, "eval_win_rate": 0.90, "eval_noise_band": 0.05},
    {"skill": "other-skill", "mined_loads": 10, "hook_loads": 0, "estimated_context_tax_tokens": 25_000_000, "error_rate_per_session": 1.2, "redirect_interjections": 3, "eval_win_rate": 0.65, "eval_noise_band": 0.05},
]
clear_res = dp.compute_pareto_analysis(clear_eval_rows)
assert len(clear_res["portfolio_fronts"]) == 1, f"hardcoded review_diagnostic split must be gone: {clear_res}"
assert clear_res["portfolio_fronts"][0]["stratum"] == "eval_win_rate"
assert [d["skill"] for d in clear_res["portfolio_dominated"]] == ["other-skill"]
assert clear_res["summary"]["mean_portfolio_hv"] is not None
assert clear_res["summary"]["mean_version_hv"] is None, "absent version evals must leave mean_version_hv=None"

# Trigger F1 controlled front respects default 0.05 floor and dominates on clear separation.
trig_noisy = [
    {"skill": "t-a", "mined_loads": 10, "hook_loads": 0, "estimated_context_tax_tokens": 1_000_000, "error_rate_per_session": 0.1, "redirect_interjections": 0, "trigger_f1": 0.86},
    {"skill": "t-b", "mined_loads": 10, "hook_loads": 0, "estimated_context_tax_tokens": 1_000_000, "error_rate_per_session": 0.1, "redirect_interjections": 0, "trigger_f1": 0.85},
]
assert dp.compute_pareto_analysis(trig_noisy)["portfolio_dominated"] == []
trig_clear = [
    {"skill": "t-a", "mined_loads": 10, "hook_loads": 0, "estimated_context_tax_tokens": 1_000_000, "error_rate_per_session": 0.1, "redirect_interjections": 0, "trigger_f1": 0.92},
    {"skill": "t-b", "mined_loads": 10, "hook_loads": 0, "estimated_context_tax_tokens": 1_000_000, "error_rate_per_session": 0.1, "redirect_interjections": 0, "trigger_f1": 0.72},
]
trig_res = dp.compute_pareto_analysis(trig_clear)
assert [d["skill"] for d in trig_res["portfolio_dominated"]] == ["t-b"]

# --- 1e. Version-front math: separate error vs latency axes, negative cost_delta savings, diff HV isolation ---
# Errors vs latency trade-off must NOT sum counts and seconds or collapse into dominance.
trends_axes = {
    "per_skill": {
        "axis-skill": [
            {"harness": "claude", "skill_sha": "aaaa1111", "sha_short": "aaaa1111", "win_rate": 0.80, "noise_band": 0.05, "cost_delta_in": 0, "cost_delta_out": 0, "tool_errors_delta": 0.0, "latency_delta_s": 4.0, "last_recorded_at": "2026-11-01T00:00:00Z"},
            {"harness": "claude", "skill_sha": "bbbb2222", "sha_short": "bbbb2222", "win_rate": 0.80, "noise_band": 0.05, "cost_delta_in": 0, "cost_delta_out": 0, "tool_errors_delta": 0.5, "latency_delta_s": 0.2, "last_recorded_at": "2026-11-02T00:00:00Z"},
        ]
    }
}
ax_res = dp.compute_pareto_analysis([], trends_axes)
assert len(ax_res["version_fronts"][0]["frontier"]) == 2, f"error vs latency trade-off should keep both on frontier: {ax_res}"
pt0 = ax_res["version_fronts"][0]["frontier"][0]
assert pt0["friction_delta"] == 0.0 and pt0["latency_delta_s"] == 4.0

# Missing tool_errors_delta on one commit + latency_delta_s on another must NOT mix axes.
trends_disjoint = {
    "per_skill": {
        "disjoint-skill": [
            {"harness": "claude", "skill_sha": "1111aaaa", "sha_short": "1111aaaa", "win_rate": 0.80, "noise_band": 0.05, "cost_delta_in": 0, "tool_errors_delta": 0.1, "last_recorded_at": "2026-11-01T00:00:00Z"},
            {"harness": "claude", "skill_sha": "2222bbbb", "sha_short": "2222bbbb", "win_rate": 0.80, "noise_band": 0.05, "cost_delta_in": 0, "latency_delta_s": 5.0, "last_recorded_at": "2026-11-02T00:00:00Z"},
        ]
    }
}
dj_res = dp.compute_pareto_analysis([], trends_disjoint)
assert len(dj_res["version_fronts"][0]["frontier"]) == 2, f"disjoint error vs latency metrics must not cross-compare: {dj_res}"

# Negative cost_delta (genuine token savings) strictly increases hypervolume (never clamped to 0.0).
def hv_for_cost(cost_in):
    tr = {
        "per_skill": {
            "save-skill": [
                {"harness": "claude", "skill_sha": "1111aaaa", "sha_short": "1111aaaa", "win_rate": 0.70, "noise_band": 0.05, "cost_delta_in": 2000, "cost_delta_out": 0, "last_recorded_at": "2026-11-01T00:00:00Z"},
                {"harness": "claude", "skill_sha": "2222bbbb", "sha_short": "2222bbbb", "win_rate": 0.80, "noise_band": 0.05, "cost_delta_in": cost_in, "cost_delta_out": 0, "last_recorded_at": "2026-11-02T00:00:00Z"},
            ]
        }
    }
    return dp.compute_pareto_analysis([], tr)["version_fronts"][0]["hypervolume"]

hv_zero = hv_for_cost(0)
hv_save_5k = hv_for_cost(-5000)
hv_save_15k = hv_for_cost(-15000)
assert hv_save_15k > hv_save_5k > hv_zero, f"negative cost_delta savings must increase HV: 0->{hv_zero}, -5k->{hv_save_5k}, -15k->{hv_save_15k}"

# debrief_diff compares mean_version_hv and mean_portfolio_hv independently without silent substitution.
snap_eval_only_1 = dd.build_snapshot({"meta": {}, "by_harness": {}, "charts": {}, "skill_table": [], "pareto": clear_res})
snap_eval_only_2 = dd.build_snapshot({"meta": {}, "by_harness": {}, "charts": {}, "skill_table": [], "pareto": clear_res})
assert snap_eval_only_1["pareto_hv"] is None
assert snap_eval_only_1["pareto_portfolio_hv"] is not None
diff_eval_only = dd.diff_snapshots(snap_eval_only_1, snap_eval_only_2)
assert diff_eval_only["pareto_hv"]["delta"] is None
assert diff_eval_only["pareto_portfolio_hv"]["delta"] == 0.0

snap_obs = dd.build_snapshot({"meta": {}, "by_harness": {}, "charts": {}, "skill_table": [], "pareto": obs_res})
assert snap_obs["pareto_hv"] is None and snap_obs["pareto_portfolio_hv"] is None
diff_mixed = dd.diff_snapshots(snap_obs, snap_eval_only_1)
assert diff_mixed["pareto_hv"]["delta"] is None
assert diff_mixed["pareto_portfolio_hv"]["delta"] is None
PY
echo "ok - unit checks for Top-25 REMOVE, window/harness gating, observational scatter, noise bands, and version HV math"

# 2. End-to-end CLI proof: 30 active skills + 1 unused skill across 14 active days vs 10 days vs --harness claude.
CACHE_14="${TMP}/cache14"
CACHE_10="${TMP}/cache10"
SKILLS="${TMP}/skills"
EMPTY_LOG="${TMP}/empty.jsonl"
SYN="${TMP}/syn.json"
mkdir -p "${CACHE_14}/meta" "${CACHE_14}/facets" "${CACHE_10}/meta" "${CACHE_10}/facets"
: >"${EMPTY_LOG}"
printf '{"at_a_glance":{"working":"ok"},"narrative_paragraphs":["ok"]}\n' >"${SYN}"

NOW="$(python3 -B -c 'import time; print(int(time.time()))')"
python3 -B - "${CACHE_14}/meta" "${CACHE_10}/meta" "${SKILLS}" "${NOW}" <<'PY'
import datetime, json, os, sys
md14, md10, skills_dir, now = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])

for i in range(1, 31):
    sk = f"active-sk-{i:02d}"
    d = os.path.join(skills_dir, sk)
    os.makedirs(d, exist_ok=True)
    with open(os.path.join(d, "SKILL.md"), "w") as fh:
        fh.write(f"---\nname: {sk}\ndescription: skill {i}\n---\n# {sk}\n")

unused_dir = os.path.join(skills_dir, "never-used-skill")
os.makedirs(unused_dir, exist_ok=True)
with open(os.path.join(unused_dir, "SKILL.md"), "w") as fh:
    fh.write("---\nname: never-used-skill\ndescription: unused\n---\n# unused\n")

def write_meta(target_dir, sid, day_offset, sk, errs):
    ep = now - day_offset * 86400
    ts = datetime.datetime.fromtimestamp(ep, tz=datetime.timezone.utc).strftime("%Y-%m-%dT10:00:00Z")
    with open(os.path.join(target_dir, f"claude__{sid}.json"), "w") as fh:
        json.dump({
            "meta_version": 5, "id": sid, "harness": "claude",
            "project": "/tmp/demo", "workspaces": ["/tmp/demo"],
            "first_ts": ts, "last_ts": ts,
            "first_epoch": ep, "last_epoch": ep + 60, "source_mtime": ep + 60,
            "prompts": 2, "tool_calls": 4, "errors": {"Bash": errs} if errs else {},
            "tokens_in": 1000, "tokens_out": 200, "skill_loads": [sk],
        }, fh)

# Seed 30 active skills (skills #1..#25 get 3..27 loads; #26..#30 get 1..2 loads) across 14 distinct days.
sid_n = 0
for i in range(1, 31):
    sk = f"active-sk-{i:02d}"
    loads = 32 - i  # 31 down to 2 loads
    errs = 0 if i < 20 else 3
    for j in range(loads):
        sid_n += 1
        write_meta(md14, f"s14-{sid_n:04d}", (sid_n % 14), sk, errs)
        write_meta(md10, f"s10-{sid_n:04d}", (sid_n % 10), sk, errs)
PY

AGG_14="${TMP}/agg14.json"
AGG_10="${TMP}/agg10.json"
AGG_FILT="${TMP}/agg-filt.json"
AGG_MULTI="${TMP}/agg-multi.json"
HTML_14="${TMP}/r14.html"

bash "${DEBRIEF}" aggregate --cache-dir "${CACHE_14}" --log "${EMPTY_LOG}" --skills-dir "${SKILLS}" --out "${AGG_14}" >/dev/null
bash "${DEBRIEF}" aggregate --cache-dir "${CACHE_10}" --log "${EMPTY_LOG}" --skills-dir "${SKILLS}" --out "${AGG_10}" >/dev/null
bash "${DEBRIEF}" aggregate --cache-dir "${CACHE_14}" --log "${EMPTY_LOG}" --skills-dir "${SKILLS}" --harness claude --out "${AGG_FILT}" >/dev/null
bash "${DEBRIEF}" aggregate --cache-dir "${CACHE_14}" --log "${EMPTY_LOG}" --skills-dir "${SKILLS}" --harness claude,codex --out "${AGG_MULTI}" >/dev/null
bash "${DEBRIEF}" render --aggregate "${AGG_14}" --synthesis "${SYN}" --out "${HTML_14}" --no-snapshot >/dev/null

python3 -B - "${AGG_14}" "${AGG_10}" "${AGG_FILT}" "${AGG_MULTI}" "${HTML_14}" <<'PY'
import json, sys

a14 = json.load(open(sys.argv[1]))
a10 = json.load(open(sys.argv[2]))
afilt = json.load(open(sys.argv[3]))
amulti = json.load(open(sys.argv[4]))
html_doc = open(sys.argv[5], encoding="utf-8").read()

assert a14["meta"]["days_active"] == 14, a14["meta"]
assert len(a14["skill_table"]) == 25
assert len(a14["hooks"]["active_skills"]) == 30

rem_14 = [r["target"] for r in a14["skill_recommendations"] if r["action"] == "remove"]
assert rem_14 == ["never-used-skill"], f"only truly unused skill may be REMOVE: {rem_14}"

rem_10 = [r["target"] for r in a10["skill_recommendations"] if r["action"] == "remove"]
assert a10["meta"]["days_active"] == 10 and rem_10 == [], f"<14 active days must emit 0 REMOVE: {rem_10}"

rem_filt = [r["target"] for r in afilt["skill_recommendations"] if r["action"] == "remove"]
assert rem_filt == [], f"--harness claude must emit 0 REMOVE: {rem_filt}"

rem_multi = [r["target"] for r in amulti["skill_recommendations"] if r["action"] == "remove"]
assert rem_multi == [], f"--harness claude,codex must emit 0 REMOVE: {rem_multi}"

# Observational-only live aggregate has zero portfolio_dominated and renders honest observational scatter.
assert a14["pareto"]["portfolio_fronts"] == []
assert a14["pareto"]["portfolio_dominated"] == []
assert len(a14["pareto"]["observational_scatter"]) == 25
assert a14["pareto"]["summary"]["mean_version_hv"] is None
assert "Observational Cost vs. Friction Scatter" in html_doc
assert "confounded by task complexity" in html_doc
assert "Outperformed By" not in html_doc and "Outperformed by" not in html_doc
PY
echo "ok - end-to-end CLI aggregate + render verifies Top-25 REMOVE protection, window/harness gating, and observational scatter"

echo "PASS debrief-pareto-remove: 2 checks green"
