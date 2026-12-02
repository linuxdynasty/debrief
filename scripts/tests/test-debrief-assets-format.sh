#!/usr/bin/env bash
# Regression tests for externalized HTML CSS/JS assets, centralized formatting/escaping
# helpers (scripts/lib/debrief_format.py), and Hook Health card-hint legend copy.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
LIB="${ROOT}/scripts/lib"
ASSETS="${ROOT}/scripts/assets"

# 1. Standalone report.js parses cleanly under Node.js syntax checking.
node --check "${ASSETS}/report.js"
echo "ok - scripts/assets/report.js passes node --check"

# 2. CSS/JS asset integrity, verbatim loader parity, and missing-asset failure message.
python3 -B - "${LIB}" "${ASSETS}" <<'PYEOF'
import os
import sys

lib_dir, assets_dir = sys.argv[1], sys.argv[2]
sys.path.insert(0, lib_dir)

import debrief_fonts
import debrief_html_assets

css_path = os.path.join(assets_dir, "report.css")
js_path = os.path.join(assets_dir, "report.js")

with open(css_path, encoding="utf-8") as fh:
    css_disk = fh.read()
with open(js_path, encoding="utf-8") as fh:
    js_disk = fh.read()

assert len(css_disk) > 10_000, f"report.css unexpectedly small: {len(css_disk)}"
assert len(js_disk) > 5_000, f"report.js unexpectedly small: {len(js_disk)}"

# Strip CSS block comments before checking brace balance.
stripped = []
i = 0
n = len(css_disk)
while i < n:
    if css_disk[i : i + 2] == "/*":
        end = css_disk.find("*/", i + 2)
        assert end != -1, "unterminated CSS comment in report.css"
        i = end + 2
    else:
        stripped.append(css_disk[i])
        i += 1
clean_css = "".join(stripped)
assert clean_css.count("{") == clean_css.count("}"), (
    f"unbalanced CSS braces: {{={clean_css.count('{')} }}={clean_css.count('}')}"
)

for selector in (
    ":root {",
    ':root[data-theme="classic"]',
    ':root[data-theme="tokyo-night"]',
    ':root[data-theme="dracula"]',
    ".chart-card",
    ".site-nav",
    ".skill-table",
    "details.note",
    "@media print",
):
    assert selector in css_disk, f"missing expected CSS selector {selector!r}"

assert debrief_html_assets.load_report_css(include_fonts=False) == css_disk
assert debrief_html_assets.REPORT_CSS == f"{debrief_fonts.FONT_FACE_CSS}\n{css_disk}"
assert debrief_html_assets.load_report_js() == js_disk
assert debrief_html_assets.REPORT_JS == js_disk

# Negative test: missing asset raises FileNotFoundError with an actionable message.
try:
    debrief_html_assets._read_asset("does-not-exist.css")
except FileNotFoundError as exc:
    msg = str(exc)
    assert "does-not-exist.css" in msg and "scripts/assets/" in msg, msg
else:
    raise AssertionError("expected FileNotFoundError for missing asset")
PYEOF
echo "ok - CSS/JS assets are valid, balanced, match loader verbatim, and fail clearly when missing"

# 3. Centralized debrief_format helpers (positive + negative edge cases) & zero duplicate helpers.
python3 -B - "${LIB}" <<'PYEOF'
import glob
import os
import re
import sys

lib_dir = sys.argv[1]
sys.path.insert(0, lib_dir)

from debrief_format import _e, _fmt_tok, e, extract_cache_pct, fmt_pct, fmt_tok, fmt_tokens, html_escape

# Aliases point to the exact canonical functions.
assert e is html_escape and _e is html_escape
assert fmt_tok is fmt_tokens and _fmt_tok is fmt_tokens

# html_escape edge cases (including None, 0, False, and XSS characters).
assert html_escape(None) == ""
assert html_escape("") == ""
assert html_escape(0) == "0"
assert html_escape(False) == "False"
assert html_escape('<script>alert("x" & \'y\')</script>') == (
    "&lt;script&gt;alert(&quot;x&quot; &amp; &#x27;y&#x27;)&lt;/script&gt;"
)

# fmt_tokens across scales and edge cases.
assert fmt_tokens(0) == "0"
assert fmt_tokens(850) == "850"
assert fmt_tokens(12_500) == "12.5k"
assert fmt_tokens(45_300) == "45.3k"
assert fmt_tokens(1_200_000) == "1.2M"
assert fmt_tokens(950_000_000) == "950.0M"
assert fmt_tokens(1_000_000_000) == "1.0B"
assert fmt_tokens(72_187_900_000) == "72.2B"
assert fmt_tokens(1_234_000_000, billion_decimals=2) == "1.23B"
assert fmt_tokens(1.25, keep_small_decimals=True) == "1.25"
assert fmt_tokens(-0.001) == "0"
assert fmt_tokens(-0.001, keep_small_decimals=True) == "0.00"
for bad in (None, True, False, "not-a-num", float("nan"), float("inf"), float("-inf")):
    assert fmt_tokens(bad) == "0", bad
    assert fmt_tokens(bad, none_str="—") == "—", bad

# fmt_pct edge cases.
assert fmt_pct(73.24) == "73.2%"
assert fmt_pct(0.87, decimals=0, scale_ratio=True, none_str="n/a", width=3) == " 87%"
assert fmt_pct(0.8, decimals=0, scale_ratio="auto", none_str=None) == "80%"
assert fmt_pct(80, decimals=0, scale_ratio="auto", none_str=None) == "80%"
for bad in (None, True, "bad", float("nan"), float("inf")):
    assert fmt_pct(bad) == "—", bad
    assert fmt_pct(bad, none_str=None) is None, bad

# extract_cache_pct: weighted cache_by_harness, v11 tokens_in_total, legacy bounds, empty/invalid.
weighted_agg = {
    "session_health": {
        "cache_by_harness": {
            "claude": {"tokens_in": 1000, "cache_hit_pct": 80.0},
            "muse": {"tokens_in": 3000, "cache_hit_pct": 40.0},
        }
    }
}
assert abs(extract_cache_pct(weighted_agg) - 0.5) < 1e-9
assert extract_cache_pct(weighted_agg, as_percent=True, decimals=1) == 50.0
assert extract_cache_pct(weighted_agg, as_percent=True, decimals=2) == 50.0

# Malformed >100% cache_hit_pct is bounded cleanly to 1.0 / 100.0.
over_agg = {"session_health": {"cache_by_harness": {"claude": {"tokens_in": 100, "cache_hit_pct": 250.0}}}}
assert extract_cache_pct(over_agg) == 1.0
assert extract_cache_pct(over_agg, as_percent=True, decimals=1) == 100.0

# Fallback to v11 skill_costs.totals with tokens_in_total.
v11_agg = {
    "skill_costs": {
        "totals": {
            "tokens_in": 200,
            "tokens_in_total": 1000,
            "tokens_cache_read": 600,
            "tokens_cache_write": 200,
        }
    }
}
assert abs(extract_cache_pct(v11_agg) - 0.6) < 1e-9
assert extract_cache_pct(v11_agg, as_percent=True, decimals=1) == 60.0

# Fallback with legacy disjoint totals (tokens_in < cr + cw): denominator bounded by cr + cw.
legacy_agg = {
    "skill_costs": {
        "totals": {
            "tokens_in": 100,
            "tokens_cache_read": 600,
            "tokens_cache_write": 300,
        }
    }
}
assert abs(extract_cache_pct(legacy_agg) - (600.0 / 900.0)) < 1e-9

# Empty or zero-cache aggregates return None.
assert extract_cache_pct({}) is None
assert extract_cache_pct(None) is None
assert extract_cache_pct({"skill_costs": {"totals": {"tokens_in": 500, "tokens_cache_read": 0}}}) is None

# Static check: no duplicate helper definitions or raw html.escape outside debrief_format.py.
dup_re = re.compile(r"^\s*def\s+(?:_e|_fmt_tok|_extract_cache_pct)\s*\(", re.MULTILINE)
for path in sorted(glob.glob(os.path.join(lib_dir, "*.py"))):
    base = os.path.basename(path)
    if base == "debrief_format.py":
        continue
    src = open(path, encoding="utf-8").read()
    m = dup_re.search(src)
    assert not m, f"duplicate formatting helper in {base}: {m.group(0)!r}"
    assert "html.escape(" not in src, f"direct html.escape call remaining in {base}"
PYEOF
echo "ok - debrief_format helpers pass edge-case tests and zero duplicate helpers remain in scripts/lib/"

# 4. Hook Health card-hint legend accurately documents rate-gated Broken, Flaky, and Resolved.
python3 -B - "${LIB}" <<'PYEOF'
import sys

sys.path.insert(0, sys.argv[1])
from debrief_hook_report import render_hook_health_card

agg = {
    "hook_health": {
        "hooks_total": 1,
        "summary": ["1 hook failed to run 3+ times."],
        "hooks": [
            {
                "hook": "demo-guard.sh",
                "verdict": "broken",
                "failed": 4,
                "timed_out": 0,
                "blocked": 0,
                "retry_loops": 0,
                "sessions": 2,
                "last_seen": "2026-02-16",
            }
        ],
    }
}
card = render_hook_health_card(agg)
assert "<strong>Broken</strong>: failed to run 3+ times at &ge;5% failure rate" in card, card
assert "when total runs are unobservable" in card, card
assert "<strong>Flaky</strong>: 1&ndash;2 failures/timeouts, or 3+ failures below the 5% broken rate threshold" in card, card
assert "<strong>Resolved</strong>: historical pre-fix failures followed by 5+ clean runs" in card, card
assert "<strong>Friction</strong>:" in card and "<strong>Slow</strong>:" in card and "<strong>Guarding</strong>:" in card, card
PYEOF
echo "ok - Hook Health HTML card-hint legend documents Broken rate gate, Flaky, and Resolved"
