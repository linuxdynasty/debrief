#!/usr/bin/env bash
# scripts/tests/test-debrief-metrics-honesty.sh — Regression suite for Wave B3:
# Honest Trajectory Radar, Git Changepoints statistical rigor, Diff Accountability
# rate/margin floors, Repo CREATE unattributed-only attribution, and Skill Costs
# pre-load separation + cache/compaction/prorated duration accounting.
set -euo pipefail

KIT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
LIB="${KIT_DIR}/scripts/lib"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

passed=0
failed=0
ok() {
	printf 'ok - %s\n' "$1"
	passed=$((passed + 1))
}
no() {
	printf 'not ok - %s\n' "$1" >&2
	failed=$((failed + 1))
}

# 1. Radar: live operational axes never swapped by evals; load-weighted means;
#    axis-permutation invariance; None axis never plotted at r = 0.0.
if python3 -B - "${LIB}" <<'PY'; then
import copy, re, sys
sys.path.insert(0, sys.argv[1])
import debrief_radar as dr

# 1a. Live operational metrics stay primary even when replay/trigger evals exist.
agg = {
    "meta": {"top_level_sessions": 100},
    "by_harness": {"claude": {"sessions": 100, "errors": 100}},
    "charts": {
        "outcomes": {"fully_achieved": 80, "mostly_achieved": 0, "partially_achieved": 0, "not_achieved": 20},
        "interjection_reasons": {"redirect_goal": 25},
    },
    "skill_table": [
        # Heavy 500-load skill (low forced_pct=10%, lean overhead=1M/load) + eval_win_rate=0.20
        {"skill": "heavy", "mined_loads": 500, "hook_loads": 500, "forced_pct": 10.0,
         "estimated_context_tax_tokens": 500_000_000.0, "eval_win_rate": 0.20},
        # Tiny 1-load outlier (100% forced, 50M/load overhead)
        {"skill": "outlier", "mined_loads": 1, "hook_loads": 1, "forced_pct": 100.0,
         "estimated_context_tax_tokens": 50_000_000.0, "eval_win_rate": None},
    ],
    "trigger_evals": {"per_skill": {"heavy": {"claude": {"f1": 0.15}}}},
    "session_health": {"cache_by_harness": {"claude": {"tokens_in": 10000, "cache_hit_pct": 75.0}}},
}
prof = dr.compute_radar_profile(agg)
# Quality MUST stay live facets (0.80), NOT overwritten by eval_win_rate (0.20)!
assert prof["axes"]["quality"]["source"] == "facets", prof["axes"]["quality"]
assert abs(prof["axes"]["quality"]["score"] - 0.80) < 1e-4, prof["axes"]["quality"]
# Trigger MUST stay live hook_forced (load-weighted ~0.8982), NOT trigger_f1 (0.15) or unweighted (0.45)!
assert prof["axes"]["trigger"]["source"] == "hook_forced", prof["axes"]["trigger"]
expected_unforced = 1.0 - ((500 * 10.0 + 1 * 100.0) / 501.0) / 100.0
assert abs(prof["axes"]["trigger"]["score"] - round(expected_unforced, 4)) < 1e-4, prof["axes"]["trigger"]
assert prof["axes"]["trigger"]["score"] > 0.85, "1-load outlier distorted trigger average"
# Efficiency MUST be load-weighted (~1.098M/load -> ~0.820), NOT unweighted (~25.5M/load -> ~0.164)!
expected_eff = 1.0 / (1.0 + (550_000_000.0 / 501.0) / 5_000_000.0)
assert abs(prof["axes"]["efficiency"]["score"] - round(expected_eff, 4)) < 1e-4, prof["axes"]["efficiency"]
assert prof["axes"]["efficiency"]["score"] > 0.80, "1-load outlier distorted overhead average"
# Eval benchmarks exposed separately under eval_axes and eval_radar!
assert prof["eval_axes"]["eval_win_rate"]["score"] == 0.2, prof["eval_axes"]
assert prof["eval_axes"]["trigger_f1"]["score"] == 0.15, prof["eval_axes"]
assert prof["eval_radar"]["axes"] == prof["eval_axes"], prof["eval_radar"]

# 1b. Order-invariance of composite score across axis permutations + shared-axis comparison.
prev_p = {
    "axes": {
        "quality": {"score": 0.9, "raw": "a"},
        "trigger": {"score": 0.2, "raw": "b"},
        "reliability": {"score": 0.8, "raw": "c"},
        "alignment": {"score": 0.3, "raw": "d"},
        "efficiency": {"score": 0.7, "raw": "e"},
        "cache": {"score": None, "raw": "n/a"},
    }
}
curr_p = {
    "axes": {
        "quality": {"score": 0.95, "raw": "a"},
        "trigger": {"score": 0.4, "raw": "b"},
        "reliability": {"score": 0.85, "raw": "c"},
        "alignment": {"score": 0.5, "raw": "d"},
        "efficiency": {"score": 0.8, "raw": "e"},
        "cache": {"score": 0.99, "raw": "f"},  # Not in prev -> excluded from shared mean!
    }
}
d_orig = dr.compare_radar_profiles(prev_p, curr_p)
assert d_orig["shared_axes_count"] == 5, d_orig
assert abs(d_orig["mean_score_prev"] - 0.58) < 1e-4, d_orig
assert abs(d_orig["mean_score_curr"] - 0.70) < 1e-4, d_orig
assert d_orig["area_prev"] == d_orig["mean_score_prev"]
assert d_orig["area_curr"] == d_orig["mean_score_curr"]
assert d_orig["area_delta_pct"] == d_orig["score_delta_pct"]

orig_axes = dr.RADAR_AXES
try:
    dr.RADAR_AXES = (orig_axes[0], orig_axes[2], orig_axes[4], orig_axes[1], orig_axes[3], orig_axes[5])
    d_perm = dr.compare_radar_profiles(prev_p, curr_p)
finally:
    dr.RADAR_AXES = orig_axes

assert d_perm["mean_score_prev"] == d_orig["mean_score_prev"], (d_orig, d_perm)
assert d_perm["mean_score_curr"] == d_orig["mean_score_curr"], (d_orig, d_perm)
assert d_perm["score_delta_pct"] == d_orig["score_delta_pct"], (d_orig, d_perm)
assert d_perm["area_delta_pct"] == d_orig["area_delta_pct"], (d_orig, d_perm)

# 1c. SVG never plots None axis at r=0.0 (190.0,165.0), while real 0.0 score DOES plot at center.
agg_missing = copy.deepcopy(agg)
agg_missing["radar_profile"] = {
    "axes": {
        "quality": {"score": 0.8, "raw": "80%"},
        "trigger": {"score": 0.7, "raw": "70%"},
        "reliability": {"score": 0.6, "raw": "60%"},
        "alignment": {"score": 0.0, "raw": "0% real zero"},
        "efficiency": {"score": 0.5, "raw": "50%"},
        "cache": {"score": None, "raw": "n/a"},
    },
    "eval_axes": prof["eval_axes"],
}
svg_html = dr.render_radar_card(agg_missing)
m_poly = re.search(r'<polygon points="([^"]+)" class="series-current-area"', svg_html)
assert m_poly, svg_html
pts = m_poly.group(1).split()
assert len(pts) == 5, f"expected 5 vertices (omitting None cache axis), got {len(pts)}: {pts}"
assert "plot-grid-missing" in svg_html and 'class="plot-muted plot-na"' in svg_html and ">n/a</text>" in svg_html, "missing axis indicator absent or missing dark-mode plot-muted class"
assert "Eval Benchmarks (separate from live radar)" in svg_html
# Real 0.0 alignment axis has a dot at center; cache (None) has no dot at all.
dots = re.findall(r'<circle[^>]+><title>([^<]+)</title></circle>', svg_html)
assert len(dots) == 5 and any("Goal Alignment: 0.00" in d for d in dots), dots
assert not any("Cache Efficiency" in d for d in dots), dots

# When only 2 axes have data, render polyline (no fabricated 3rd vertex at r=0.0).
agg_two = {
    "radar_profile": {
        "axes": {
            "quality": {"score": 0.8, "raw": "80%"},
            "trigger": {"score": None, "raw": "n/a"},
            "reliability": {"score": 0.6, "raw": "60%"},
            "alignment": {"score": None, "raw": "n/a"},
            "efficiency": {"score": None, "raw": "n/a"},
            "cache": {"score": None, "raw": "n/a"},
        }
    }
}
two_html = dr.render_radar_card(agg_two)
assert '<polyline ' in two_html and 'class="series-current-area"' in two_html, two_html
assert '190.0,165.0' not in re.search(r'<polyline points="([^"]+)"', two_html).group(1)
PY
	ok "radar separates live vs eval metrics, load-weights means, is permutation-invariant, and omits None vertices"
else
	no "radar honesty checks"
fi

# 2. Changepoints: watches references/, ignores whitespace-only commits, reads historical
#    pre-edit SKILL.md bytes, enforces pre>=5 & post>=5 + significance, and never lets
#    awaiting_data silence failing blind A/B evals or open papercuts.
if python3 -B - "${LIB}" "${TMP}" <<'PY'; then
import os, subprocess, sys
sys.path.insert(0, sys.argv[1])
from debrief_changepoints import (
    _fisher_exact_two_sided,
    _prop_z_significant,
    _welch_significant,
    compute_changepoint_impact,
    discover_changepoints,
)
from debrief_insights import build_skill_recommendations
from debrief_summary import format_terminal_summary

# Direct statistical unit checks: Fisher's exact for sparse tables + Welch zero-diff guard.
assert abs(_fisher_exact_two_sided(3, 5, 0, 5) - (1.0 / 6.0)) < 1e-9
assert _prop_z_significant(3, 5, 0, 5) == 0, "3/5 vs 0/5 (Fisher p=0.167) must NOT be significant"
assert abs(_fisher_exact_two_sided(5, 5, 0, 5) - (2.0 / 252.0)) < 1e-9
assert _prop_z_significant(5, 5, 0, 5) == 1, "5/5 vs 0/5 (Fisher p=0.0079) must be significant improvement (+1)"
assert _prop_z_significant(0, 5, 5, 5) == -1, "0/5 vs 5/5 (Fisher p=0.0079) must be significant regression (-1)"
assert _prop_z_significant(30, 40, 10, 40) == 1, "large-sample z-test improvement"
assert _prop_z_significant(21, 40, 20, 40) == 0, "large-sample z-test non-significant"
# Imbalanced large table with expected cell < 5 uses exact int division without float overflow.
assert _prop_z_significant(3, 30, 997, 10000, min_delta_pct=0.0) == 0
assert _welch_significant([1.0] * 5, [1.0] * 5, 0.0) == 0, "zero-diff constant arrays must return 0"

repo = os.path.join(sys.argv[2], "cp-repo")
os.makedirs(os.path.join(repo, "skills", "ref-skill", "references"))
os.makedirs(os.path.join(repo, "skills", "trimmed-skill"))
subprocess.check_call(["git", "-C", repo, "init", "-q"])
subprocess.check_call(["git", "-C", repo, "config", "user.email", "t@e.com"])
subprocess.check_call(["git", "-C", repo, "config", "user.name", "Test"])

def git_commit(msg, epoch):
    env = dict(os.environ, GIT_AUTHOR_DATE=f"{epoch} +0000", GIT_COMMITTER_DATE=f"{epoch} +0000")
    subprocess.check_call(["git", "-C", repo, "add", "-A"], env=env)
    subprocess.check_call(["git", "-C", repo, "commit", "-q", "-m", msg], env=env)

t0, t1, t2 = 1760000000, 1760500000, 1760600000
with open(os.path.join(repo, "skills", "ref-skill", "SKILL.md"), "w") as fh:
    fh.write("---\nname: ref-skill\n---\n# v1\n")
with open(os.path.join(repo, "skills", "trimmed-skill", "SKILL.md"), "wb") as fh:
    fh.write(b"A" * 8000)
git_commit("initial", t0)

# Commit 2: edit references/guide.md in ref-skill and shrink trimmed-skill from 8000 -> 800 bytes.
with open(os.path.join(repo, "skills", "ref-skill", "references", "guide.md"), "w") as fh:
    fh.write("# Detailed guide\nStep 1: run tests.\n")
with open(os.path.join(repo, "skills", "trimmed-skill", "SKILL.md"), "wb") as fh:
    fh.write(b"B" * 800)
git_commit("update references and trim skill", t1)
sha_real = subprocess.check_output(["git", "-C", repo, "rev-parse", "--short", "HEAD"], text=True).strip()

# Commit 3: whitespace-only edit on ref-skill -> MUST be ignored!
with open(os.path.join(repo, "skills", "ref-skill", "SKILL.md"), "w") as fh:
    fh.write("---\nname: ref-skill   \n---\n\n# v1   \n\n")
with open(os.path.join(repo, "skills", "ref-skill", "references", "guide.md"), "w") as fh:
    fh.write("# Detailed   guide  \n\nStep 1:  run tests.  \n")
git_commit("whitespace reformat only", t2)

cp_raw = discover_changepoints(repo_paths=[repo])
assert cp_raw["skills"]["ref-skill"]["edited_epoch"] == float(t1), cp_raw["skills"]["ref-skill"]
assert cp_raw["skills"]["ref-skill"]["edited_sha"] == sha_real, cp_raw["skills"]["ref-skill"]
assert cp_raw["skills"]["trimmed-skill"]["pre_edit_bytes"] == 8000, cp_raw["skills"]["trimmed-skill"]

# Pre-edit overhead uses historical 8000 bytes * turns_after_skill_load (2), NOT current 800 bytes or prompts=20.
def make_meta(sid, sk, ep, errs, tasl_n=2, prompts=20):
    return {
        "id": sid, "harness": "claude", "first_epoch": ep,
        "prompts": prompts, "assistant_messages": 10,
        "turns_after_skill_load": {sk: tasl_n},
        "errors": {"Bash": errs} if errs else {},
        "skill_loads": [sk],
    }

metas_trim = [make_meta(f"pre-{i}", "trimmed-skill", t1 - 3600 * (i + 1), 4) for i in range(6)]
metas_trim += [make_meta(f"post-{i}", "trimmed-skill", t1 + 3600 * (i + 1), 0) for i in range(6)]
imp_trim = compute_changepoint_impact(metas_trim, [], {"trimmed-skill": 800}, cp_raw)
ts = imp_trim["skills"]["trimmed-skill"]
assert ts["verdict"] == "improved", ts
assert ts["pre"]["overhead_per_load"] == 4000.0, f"expected 8000/4*2=4000.0, got {ts['pre']}"
assert ts["post"]["overhead_per_load"] == 400.0, f"expected 800/4*2=400.0, got {ts['post']}"

# Floor checks: post=4 -> awaiting_data; pre=4, post=6 -> insufficient_baseline.
cp_fake = {"skills": {
    "short-post": {"edited_epoch": float(t1), "edited_at": "2025-10-15T00:00:00+00:00", "edited_sha": "aaa1111", "source": "git"},
    "short-pre": {"edited_epoch": float(t1), "edited_at": "2025-10-15T00:00:00+00:00", "edited_sha": "bbb2222", "source": "git"},
    "noisy-err": {"edited_epoch": float(t1), "edited_at": "2025-10-15T00:00:00+00:00", "edited_sha": "ccc3333", "source": "git"},
    "noisy-forced": {"edited_epoch": float(t1), "edited_at": "2025-10-15T00:00:00+00:00", "edited_sha": "ddd4444", "source": "git"},
    "sparse-ns-forced": {"edited_epoch": float(t1), "edited_at": "2025-10-15T00:00:00+00:00", "edited_sha": "ddd4445", "source": "git"},
    "sparse-sig-forced": {"edited_epoch": float(t1), "edited_at": "2025-10-15T00:00:00+00:00", "edited_sha": "eee5554", "source": "git"},
    "sig-forced": {"edited_epoch": float(t1), "edited_at": "2025-10-15T00:00:00+00:00", "edited_sha": "eee5555", "source": "git"},
}, "hooks": None}

metas_stat = []
# short-post: 8 pre (4 errs) vs 4 post (0 errs) -> awaiting_data
metas_stat += [make_meta(f"sp-pre-{i}", "short-post", t1 - 1000 - i, 4) for i in range(8)]
metas_stat += [make_meta(f"sp-post-{i}", "short-post", t1 + 1000 + i, 0) for i in range(4)]
# short-pre: 4 pre (4 errs) vs 6 post (0 errs) -> insufficient_baseline
metas_stat += [make_meta(f"sre-pre-{i}", "short-pre", t1 - 1000 - i, 4) for i in range(4)]
metas_stat += [make_meta(f"sre-post-{i}", "short-pre", t1 + 1000 + i, 0) for i in range(6)]
# noisy-err: 5 pre [0,0,1,2,5] (mean 1.6) vs 5 post [0,1,1,1,2] (mean 1.0) -> diff 0.6 >= 0.3, NOT significant!
for i, e in enumerate((0, 0, 1, 2, 5)):
    metas_stat.append(make_meta(f"ne-pre-{i}", "noisy-err", t1 - 1000 - i, e))
for i, e in enumerate((0, 1, 1, 1, 2)):
    metas_stat.append(make_meta(f"ne-post-{i}", "noisy-err", t1 + 1000 + i, e))
# noisy-forced: 5 pre (3/5=60%) vs 5 post (2/5=40%) -> diff 20pp >= 10pp, z=0.63 -> unchanged!
# sig-forced: 10 pre (9/10=90%) vs 10 post (1/10=10%) -> z=3.58 -> improved!
hook_ev = []
import datetime
def iso(ep):
    return datetime.datetime.fromtimestamp(ep, tz=datetime.timezone.utc).isoformat(timespec="seconds")

for sk, pre_n, pre_f, post_n, post_f in (
    ("noisy-forced", 5, 3, 5, 2),
    ("sparse-ns-forced", 5, 3, 5, 0),
    ("sparse-sig-forced", 5, 5, 5, 0),
    ("sig-forced", 10, 9, 10, 1),
):
    for i in range(pre_n):
        ep = t1 - 5000 + i * 10
        sid = f"{sk}-pre-{i}"
        metas_stat.append(make_meta(sid, sk, ep, 0))
        if i < pre_f:
            hook_ev.append({"ts": iso(ep - 1), "type": "nudge-block", "session": sid, "detail": {"skills": [sk]}})
        hook_ev.append({"ts": iso(ep), "type": "skill-load", "session": sid, "detail": {"skill": sk}})
    for i in range(post_n):
        ep = t1 + 5000 + i * 10
        sid = f"{sk}-post-{i}"
        metas_stat.append(make_meta(sid, sk, ep, 0))
        if i < post_f:
            hook_ev.append({"ts": iso(ep - 1), "type": "nudge-block", "session": sid, "detail": {"skills": [sk]}})
        hook_ev.append({"ts": iso(ep), "type": "skill-load", "session": sid, "detail": {"skill": sk}})

imp_stat = compute_changepoint_impact(metas_stat, hook_ev, {}, cp_fake)
assert imp_stat["skills"]["short-post"]["verdict"] == "awaiting_data", imp_stat["skills"]["short-post"]
assert imp_stat["skills"]["short-pre"]["verdict"] == "insufficient_baseline", imp_stat["skills"]["short-pre"]
assert imp_stat["skills"]["noisy-err"]["verdict"] == "unchanged", imp_stat["skills"]["noisy-err"]
assert imp_stat["skills"]["noisy-forced"]["verdict"] == "unchanged", imp_stat["skills"]["noisy-forced"]
assert imp_stat["skills"]["sparse-ns-forced"]["verdict"] == "unchanged", imp_stat["skills"]["sparse-ns-forced"]
assert imp_stat["skills"]["sparse-sig-forced"]["verdict"] == "improved", imp_stat["skills"]["sparse-sig-forced"]
assert imp_stat["skills"]["sig-forced"]["verdict"] == "improved", imp_stat["skills"]["sig-forced"]
assert imp_stat["summary"]["insufficient_baseline"] == 1, imp_stat["summary"]
term_sum = format_terminal_summary({"meta": {"total_sessions": 10}, "changepoints": imp_stat})
assert "1 insufficient baseline" in term_sum, term_sum

# awaiting_data suppresses stale operational nags, but MUST still emit MODIFY for failing blind A/B evals & open papercuts!
skill_rows = [
    {"skill": "eval-fail", "mined_loads": 10, "hook_loads": 5, "forced_pct": 80.0, "estimated_context_tax_tokens": 80_000_000,
     "error_rate_per_session": 5.0, "papercut_open": 0, "redirect_interjections": 6, "eval_win_rate": 0.25, "eval_noise_band": 0.05},
    {"skill": "pc-open", "mined_loads": 10, "hook_loads": 5, "forced_pct": 80.0, "estimated_context_tax_tokens": 0,
     "error_rate_per_session": 5.0, "papercut_open": 2, "redirect_interjections": 6, "eval_win_rate": None, "eval_noise_band": None},
    {"skill": "clean-await", "mined_loads": 10, "hook_loads": 5, "forced_pct": 80.0, "estimated_context_tax_tokens": 80_000_000,
     "error_rate_per_session": 5.0, "papercut_open": 0, "redirect_interjections": 6, "eval_win_rate": None, "eval_noise_band": None},
]
cp_await = {"skills": {
    "eval-fail": {"verdict": "awaiting_data", "pre": {"loads": 8}, "post": {"loads": 2}},
    "pc-open": {"verdict": "awaiting_data", "pre": {"loads": 8}, "post": {"loads": 2}},
    "clean-await": {"verdict": "awaiting_data", "pre": {"loads": 8}, "post": {"loads": 2}},
}}
recs = build_skill_recommendations(skill_rows, [], {}, {}, days_active=30, changepoints=cp_await)
by_t = {r["target"]: r for r in recs}
assert "eval-fail" in by_t and by_t["eval-fail"]["action"] == "modify", by_t
assert "Blind A/B eval win rate" in by_t["eval-fail"]["reason"], by_t["eval-fail"]
assert "errors/session" not in by_t["eval-fail"]["reason"] and "nudged loads" not in by_t["eval-fail"]["reason"], by_t["eval-fail"]
assert "pc-open" in by_t and by_t["pc-open"]["action"] == "modify", by_t
assert "open papercut" in by_t["pc-open"]["reason"] and "errors/session" not in by_t["pc-open"]["reason"], by_t["pc-open"]
assert "clean-await" not in by_t, by_t
PY
	ok "changepoints watch full skill dir, ignore whitespace commits, use historical pre-edit bytes, enforce statistical rigor, and keep eval/papercut MODIFYs alive"
else
	no "changepoints honesty checks"
fi

# 3. Diff & Insights: fewer sessions at same redirect rate never verifies; sub-margin noise
#    never verifies; repo CREATE uses strictly unattributed-only errors/redirects/debugging.
if python3 -B - "${LIB}" "${TMP}" <<'PY'; then
import os, sys
sys.path.insert(0, sys.argv[1])
from debrief_diff import build_snapshot, diff_snapshots
from debrief_insights import build_skill_recommendations, repo_stats

skills_dir = os.path.join(sys.argv[2], "diff-skills")
for sk in ("redir-skill", "noise-err", "noise-forced", "low-sample", "real-fix"):
    os.makedirs(os.path.join(skills_dir, sk), exist_ok=True)
    with open(os.path.join(skills_dir, sk, "SKILL.md"), "w") as fh:
        fh.write(f"---\nname: {sk}\n---\n# v1\n")

def make_agg(rows):
    return {
        "meta": {"top_level_sessions": 20, "scope": {"mode": "rolling_days", "harnesses": ["claude"]}},
        "by_harness": {"claude": {"sessions": 20, "errors": 20}},
        "charts": {"interjection_reasons": {"redirect_goal": 10}, "outcomes": {"fully_achieved": 10}},
        "skill_table": rows,
        "skill_recommendations": [
            {"action": "modify", "target": r["skill"], "reason": "needs work", "suggestion": "fix"}
            for r in rows
        ],
    }

agg1 = make_agg([
    {"skill": "redir-skill", "mined_loads": 10, "hook_loads": 0, "forced_pct": None, "estimated_context_tax_tokens": 1000, "error_rate_per_session": 0.5, "redirect_interjections": 6},
    {"skill": "noise-err", "mined_loads": 10, "hook_loads": 0, "forced_pct": None, "estimated_context_tax_tokens": 1000, "error_rate_per_session": 2.50, "redirect_interjections": 0},
    {"skill": "noise-forced", "mined_loads": 10, "hook_loads": 10, "forced_pct": 40.0, "estimated_context_tax_tokens": 1000, "error_rate_per_session": 0.5, "redirect_interjections": 0},
    {"skill": "low-sample", "mined_loads": 10, "hook_loads": 0, "forced_pct": None, "estimated_context_tax_tokens": 1000, "error_rate_per_session": 3.0, "redirect_interjections": 0},
    {"skill": "real-fix", "mined_loads": 10, "hook_loads": 0, "forced_pct": None, "estimated_context_tax_tokens": 1000, "error_rate_per_session": 2.50, "redirect_interjections": 0},
])
snap1 = build_snapshot(agg1, skills_dirs=[skills_dir], snapshot_id="s1")
# Confirm redirect target metric uses rate, not raw count!
rec1_by_t = {r["target"]: r for r in snap1["recommendations"]}
assert rec1_by_t["redir-skill"]["target_metric"]["name"] == "redirect_rate_per_session", rec1_by_t["redir-skill"]
assert rec1_by_t["redir-skill"]["target_metric"]["baseline"] == 0.6, rec1_by_t["redir-skill"]

# Edit noise-err, noise-forced, low-sample, real-fix; leave redir-skill unedited.
for sk in ("noise-err", "noise-forced", "low-sample", "real-fix"):
    with open(os.path.join(skills_dir, sk, "SKILL.md"), "w") as fh:
        fh.write(f"---\nname: {sk}\n---\n# v2 edited\n")

agg2 = make_agg([
    # Half as many sessions (5 vs 10) and half raw redirects (3 vs 6) -> SAME 0.60 rate!
    {"skill": "redir-skill", "mined_loads": 5, "hook_loads": 0, "forced_pct": None, "estimated_context_tax_tokens": 500, "error_rate_per_session": 0.5, "redirect_interjections": 3},
    # Tiny -0.01 error-rate noise (< 0.05 margin)
    {"skill": "noise-err", "mined_loads": 10, "hook_loads": 0, "forced_pct": None, "estimated_context_tax_tokens": 1000, "error_rate_per_session": 2.49, "redirect_interjections": 0},
    # Tiny -2pp forced_pct noise (< 5pp margin)
    {"skill": "noise-forced", "mined_loads": 10, "hook_loads": 10, "forced_pct": 38.0, "estimated_context_tax_tokens": 1000, "error_rate_per_session": 0.5, "redirect_interjections": 0},
    # Only 3 samples (< 5 floor) even with 3.0 -> 0.0 drop
    {"skill": "low-sample", "mined_loads": 3, "hook_loads": 0, "forced_pct": None, "estimated_context_tax_tokens": 300, "error_rate_per_session": 0.0, "redirect_interjections": 0},
    # Genuine improvement (2.50 -> 2.40, diff 0.10 >= 0.05, 6 loads >= 5)
    {"skill": "real-fix", "mined_loads": 6, "hook_loads": 0, "forced_pct": None, "estimated_context_tax_tokens": 600, "error_rate_per_session": 2.40, "redirect_interjections": 0},
])
snap2 = build_snapshot(agg2, skills_dirs=[skills_dir], snapshot_id="s2")
snap1["recorded_at"] = "2026-11-20T10:00:00+00:00"
snap2["recorded_at"] = "2026-11-22T10:00:00+00:00"
diff = diff_snapshots(snap1, snap2, skills_dirs=[skills_dir])
acct = {r["target"]: r for r in diff["accountability"]}
assert acct["redir-skill"]["status"] == "not_done", acct["redir-skill"]
assert acct["noise-err"]["status"] == "implemented_ineffective", acct["noise-err"]
assert acct["noise-forced"]["status"] == "implemented_ineffective", acct["noise-forced"]
assert acct["low-sample"]["status"] == "implemented_pending_data", acct["low-sample"]
assert acct["real-fix"]["status"] == "implemented_verified", acct["real-fix"]

# Legacy snapshot carrying raw redirect_interjections still upgrades to rate!
snap_legacy = build_snapshot(agg1, skills_dirs=[skills_dir], snapshot_id="s-legacy")
snap_legacy["recorded_at"] = "2026-11-20T10:00:00+00:00"
for r in snap_legacy["recommendations"]:
    if r["target"] == "redir-skill":
        r["target_metric"] = {"name": "redirect_interjections", "baseline": 6, "direction": "min", "skill": "redir-skill"}
diff_leg = diff_snapshots(snap_legacy, snap2, skills_dirs=[skills_dir])
leg_acct = {r["target"]: r for r in diff_leg["accountability"]}
assert leg_acct["redir-skill"]["status"] == "not_done", leg_acct["redir-skill"]

# Legacy redirect_interjections with baseline=None must stay None (never fabricated as 0.0).
snap_leg_none = build_snapshot(agg1, skills_dirs=[skills_dir], snapshot_id="s-legacy-none")
snap_leg_none["recorded_at"] = "2026-11-20T10:00:00+00:00"
for r in snap_leg_none["recommendations"]:
    if r["target"] == "redir-skill":
        r["target_metric"] = {"name": "redirect_interjections", "baseline": None, "direction": "min", "skill": "redir-skill"}
diff_leg_none = diff_snapshots(snap_leg_none, snap2, skills_dirs=[skills_dir])
leg_none_acct = {r["target"]: r for r in diff_leg_none["accountability"]}
assert leg_none_acct["redir-skill"]["metric"]["prev"] is None, leg_none_acct["redir-skill"]
assert leg_none_acct["redir-skill"]["metric"]["curr"] is None, leg_none_acct["redir-skill"]

# Repo CREATE attribution: skill-bearing friction must NEVER be blamed on skill-free sessions!
metas_repo = {}
# alpha-repo: 12 clean skill-free sessions (0 errs, 0 redirects) + 15 noisy skill-bearing sessions (60 errs, 15 redirects)
for i in range(12):
    metas_repo[f"a-free-{i}"] = {"id": f"a-free-{i}", "harness": "claude", "project": "/Users/dev/repos/alpha-repo", "prompts": 2, "errors": {}, "skill_loads": [], "interjection_reasons": {}}
for i in range(15):
    metas_repo[f"a-sk-{i}"] = {"id": f"a-sk-{i}", "harness": "claude", "project": "/Users/dev/repos/alpha-repo", "prompts": 4, "errors": {"Bash": 4}, "skill_loads": ["code-review"], "interjection_reasons": {"redirect_goal": 1}}
# beta-repo: 12 noisy skill-free sessions (24 errs, 6 redirects, 3 debugging) + 5 noisy skill-bearing sessions (50 errs, 10 redirects)
for i in range(12):
    metas_repo[f"b-free-{i}"] = {
        "id": f"b-free-{i}", "harness": "claude", "project": "/Users/dev/repos/beta-repo", "prompts": 3,
        "errors": {"Bash": 2}, "skill_loads": [],
        "interjection_reasons": {"redirect_goal": 1 if i < 6 else 0, "debugging": 1 if i < 3 else 0},
    }
for i in range(5):
    metas_repo[f"b-sk-{i}"] = {
        "id": f"b-sk-{i}", "harness": "claude", "project": "/Users/dev/repos/beta-repo", "prompts": 5,
        "errors": {"Bash": 10}, "skill_loads": ["code-review"],
        "interjection_reasons": {"redirect_goal": 2, "debugging": 2},
    }

repos = repo_stats(metas_repo, set())
by_repo = {r["repo"]: r for r in repos}
assert by_repo["alpha-repo"]["errors"] == 60 and by_repo["alpha-repo"]["unattributed_errors"] == 0, by_repo["alpha-repo"]
assert by_repo["alpha-repo"]["unattributed_redirects"] == 0 and by_repo["alpha-repo"]["unattributed_debugging"] == 0, by_repo["alpha-repo"]
assert by_repo["beta-repo"]["errors"] == 74 and by_repo["beta-repo"]["unattributed_errors"] == 24, by_repo["beta-repo"]
assert by_repo["beta-repo"]["unattributed_redirects"] == 6 and by_repo["beta-repo"]["unattributed_debugging"] == 3, by_repo["beta-repo"]

recs_repo = build_skill_recommendations([], repos, {}, {}, days_active=14)
targets_repo = {r["target"]: r for r in recs_repo}
assert "alpha-repo workflow skill" not in targets_repo, f"clean skill-free sessions falsely blamed for skill-bearing errors: {targets_repo}"
assert "beta-repo workflow skill" in targets_repo, targets_repo
assert "24 tool errors, 6 goal-redirects, 3 debugging" in targets_repo["beta-repo workflow skill"]["reason"], targets_repo["beta-repo workflow skill"]
PY
	ok "diff accountability enforces rates/margins/sample floor and repo CREATE uses unattributed-only friction"
else
	no "diff & repo CREATE honesty checks"
fi

# 4. Skill Costs: pre_load separated from unattributed; cache-weighted & compaction-capped
#    context tax; prorated duration/gaps for late-loaded skills; deterministic load_skill_sizes.
if python3 -B - "${LIB}" "${TMP}" <<'PY'; then
import os, sys
sys.path.insert(0, sys.argv[1])
from debrief_skill_costs import attribute_skill_costs, load_skill_sizes

# 4a. Strict separation of pre_load vs unattributed (skill-free only) + exact reconciliation.
metas_sep = [
    {"id": "free-1", "harness": "claude", "tokens_in": 1000, "tokens_out": 200, "errors": {"Bash": 2}, "skill_loads": []},
    {
        "id": "sk-1", "harness": "claude", "tokens_in": 5000, "tokens_out": 500, "errors": {"Bash": 3},
        "skill_loads": ["alpha"],
        "post_load_attribution": {"alpha": {"tokens_in": 1000, "tokens_out": 100, "tokens_cache_read": 0, "tokens_cache_write": 0, "errors": 1}},
    },
]
res_sep = attribute_skill_costs(metas_sep)
assert res_sep["unattributed"]["sessions"] == 1
assert res_sep["unattributed"]["tokens_in"] == 1000.0 and res_sep["unattributed"]["errors"] == 2.0, res_sep["unattributed"]
assert res_sep["pre_load"]["sessions"] == 1
assert res_sep["pre_load"]["tokens_in"] == 4000.0 and res_sep["pre_load"]["tokens_out"] == 400.0 and res_sep["pre_load"]["errors"] == 2.0, res_sep["pre_load"]
assert res_sep["pre_load_tokens_in"] == 4000.0 and res_sep["pre_load_tokens_out"] == 400.0 and res_sep["pre_load_errors"] == 2.0
attr_in = sum(r["attributed_tokens_in"] for r in res_sep["per_skill"])
assert abs(attr_in + res_sep["pre_load"]["tokens_in"] + res_sep["unattributed"]["tokens_in"] - res_sep["totals"]["tokens_in"]) < 1e-6
bh = res_sep["by_harness"]["claude"]
assert bh["attributed_tokens_in"] + bh["pre_load_tokens_in"] + bh["unattributed_tokens_in"] == bh["tokens_in"]

# 4b. Cache-weighted & compaction-capped estimated_context_tax_tokens.
sz = {"ctx-skill": 4000}  # 1000 tokens per fresh turn
m_uncached = {"id": "u", "harness": "claude", "tokens_in": 10000, "tokens_cache_read": 0, "assistant_messages": 10, "turns_after_skill_load": {"ctx-skill": 10}, "skill_loads": ["ctx-skill"]}
m_cached = {"id": "c", "harness": "claude", "tokens_in": 10000, "tokens_cache_read": 10000, "assistant_messages": 10, "turns_after_skill_load": {"ctx-skill": 10}, "skill_loads": ["ctx-skill"]}
m_partial = {"id": "p", "harness": "claude", "tokens_in": 10000, "tokens_cache_read": 8000, "assistant_messages": 10, "turns_after_skill_load": {"ctx-skill": 10}, "skill_loads": ["ctx-skill"]}
m_compacted = {"id": "k", "harness": "claude", "tokens_in": 10000, "tokens_cache_read": 0, "assistant_messages": 20, "turns_after_skill_load": {"ctx-skill": 20}, "hook_health": {"compactions": 3}, "skill_loads": ["ctx-skill"]}

tax_u = attribute_skill_costs([m_uncached], sz)["per_skill"][0]["estimated_context_tax_tokens"]
tax_c = attribute_skill_costs([m_cached], sz)["per_skill"][0]["estimated_context_tax_tokens"]
tax_p = attribute_skill_costs([m_partial], sz)["per_skill"][0]["estimated_context_tax_tokens"]
tax_k = attribute_skill_costs([m_compacted], sz)["per_skill"][0]["estimated_context_tax_tokens"]
assert tax_u == 10000.0, tax_u
assert tax_c == 1900.0, tax_c  # 1000 * (1 + 9 * 0.1)
assert tax_p == 3520.0, tax_p  # 1000 * (1 + 9 * (0.2 + 0.08))
assert tax_k == 5000.0, tax_k  # 20 turns / (3+1) compactions = 5 turns * 1000

# 4c. Late-loaded skill does NOT inherit 100% of a 120-minute session duration or pre-load gaps.
m_late = {
    "id": "late", "harness": "claude", "tokens_in": 1000, "duration_minutes": 120.0,
    "assistant_messages": 120, "turns_after_skill_load": {"late-skill": 1},
    "response_gaps": [300.0, 400.0, 500.0], "skill_loads": ["late-skill"],
}
r_late = attribute_skill_costs([m_late])["per_skill"][0]
assert r_late["median_duration_min"] == 1.0, f"late-loaded skill inherited full duration: {r_late}"
assert r_late["median_gap_s"] is None, f"late-loaded skill inherited pre-load gaps: {r_late}"

m_mid = {
    "id": "mid", "harness": "claude", "tokens_in": 1000, "duration_minutes": 120.0,
    "assistant_messages": 10, "turns_after_skill_load": {"mid-skill": 5},
    "response_gaps": [500.0, 400.0, 10.0, 12.0], "skill_loads": ["mid-skill"],
}
r_mid = attribute_skill_costs([m_mid])["per_skill"][0]
assert r_mid["median_duration_min"] == 60.0, r_mid
assert r_mid["median_gap_s"] == 12.0, r_mid

# 4d. Deterministic duplicate handling in load_skill_sizes (first-seen wins; direct before nested).
d_high = os.path.join(sys.argv[2], "sk-high")
d_low = os.path.join(sys.argv[2], "sk-low")
os.makedirs(os.path.join(d_high, "dup-skill"))
os.makedirs(os.path.join(d_high, "aaa-group", "dup-skill"))
os.makedirs(os.path.join(d_low, "dup-skill"))
with open(os.path.join(d_high, "dup-skill", "SKILL.md"), "wb") as fh:
    fh.write(b"X" * 111)
with open(os.path.join(d_high, "aaa-group", "dup-skill", "SKILL.md"), "wb") as fh:
    fh.write(b"Y" * 222)
with open(os.path.join(d_low, "dup-skill", "SKILL.md"), "wb") as fh:
    fh.write(b"Z" * 333)

collisions = {}
sizes = load_skill_sizes(skills_dirs=[d_high, d_low], collisions_out=collisions)
assert sizes["dup-skill"] == 111, f"expected first-seen direct 111, got {sizes}"
assert len(collisions["dup-skill"]) == 3, collisions
PY
	ok "skill costs separate pre_load vs unattributed, discount cached/compacted tax, prorate late-load duration/gaps, and resolve duplicates deterministically"
else
	no "skill costs honesty checks"
fi

printf '\ndebrief-metrics-honesty: %d passed, %d failed\n' "${passed}" "${failed}"
[ "${failed}" -eq 0 ]
