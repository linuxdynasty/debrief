#!/usr/bin/env bash
# scripts/tests/test-debrief-fixture.sh — Guard the synthetic demo fixture.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
LIB="${ROOT}/scripts/lib"
GEN="${LIB}/debrief_demo_fixture.py"
FIXTURES="${ROOT}/scripts/fixtures"
EXAMPLE="${ROOT}/examples/demo-sample-report.html"

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); echo "ok - $1"; }
no() { FAIL=$((FAIL + 1)); echo "not ok - $1"; }

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

# 1. Deterministic: two runs must produce byte-identical JSON.
python3 -B "${GEN}" --out-dir "${work}/a" >/dev/null || no "fixture generator runs"
python3 -B "${GEN}" --out-dir "${work}/b" >/dev/null || no "fixture generator runs twice"
if diff -rq "${work}/a" "${work}/b" >/dev/null 2>&1; then
	ok "fixture is deterministic across runs"
else
	no "fixture is deterministic across runs"
fi

# 2. Committed fixture files match a fresh generation.
if diff -q "${work}/a/demo-aggregate.json" "${FIXTURES}/demo-aggregate.json" >/dev/null 2>&1 &&
	diff -q "${work}/a/demo-synthesis.json" "${FIXTURES}/demo-synthesis.json" >/dev/null 2>&1; then
	ok "committed fixture matches the generator"
else
	no "committed fixture matches the generator (run ${GEN} --out-dir scripts/fixtures)"
fi

# 3. The fixture renders, and the render carries the disclosure structure.
python3 -B "${GEN}" --out-dir "${work}/c" --html "${work}/demo.html" >/dev/null || no "fixture renders to HTML"
if python3 -B - "${work}/demo.html" "${EXAMPLE}" <<'PYEOF'
import re
import sys

html = open(sys.argv[1], encoding="utf-8").read()

# Group disclosure drives the whole navigation model.
groups = re.findall(r'<details class="group" id="(g-[a-z]+)"', html)
assert len(groups) >= 5, f"expected at least five disclosure groups, got {groups}"
assert groups[0] == "g-summary", f"summary must come first, got {groups}"

# Every in-page link must resolve to an element in the document.
ids = set(re.findall(r'\sid="([^"]+)"', html))
hrefs = set(re.findall(r'href="#([^"]+)"', html))
missing = sorted(h for h in hrefs if h not in ids)
assert not missing, f"dangling in-page links: {missing}"

# Nav links must target groups, not sections, so the target is never collapsed.
nav = re.search(r'<nav class="site-nav".*?</nav>', html, re.S).group(0)
nav_targets = set(re.findall(r'href="#(g-[a-z]+)"', nav))
assert nav_targets == set(groups), f"nav targets {nav_targets} != groups {set(groups)}"

# The stale masthead band must stay gone.
assert "--light-field" not in html, "masthead band token is still referenced"

# Row hover needs a token that both themes define and clearance for its edge.
assert html.count("--row-hover:") >= 2, "row hover token must be defined for light and dark"
assert "tbody tr:hover" in html, "table rows need a hover rule"
assert "th:first-child, td:first-child { padding-left: var(--s3); }" in html, "hover edge must not touch first-cell text"

# Disclosure must not shift the page, and nav selection must have one owner.
assert "scrollbar-gutter: stable" in html, "disclosure must reserve the scrollbar gutter"
assert "function setCurrentGroup(id)" in html, "nav needs a single current-group setter"
assert "setCurrentGroup(a.getAttribute('href').slice(1))" in html, "nav clicks must update the selected outline"

# Component spacing must start at zero and not be cancelled by inline margins.
assert re.search(r'\*,\s*\*::before,\s*\*::after\s*\{\s*box-sizing: border-box;\s*margin: 0;\s*padding: 0;\s*\}', html), "missing the universal margin and padding reset, including pseudo-elements"
assert "ul, ol { padding-inline-start: var(--s4); }" in html, "list indentation must be restored after the reset"
assert not re.search(r'class="chart-card"[^>]*style="[^"]*margin:0', html), "inline chart-card margins reset the shared vertical rhythm"
assert re.search(r'details\.note \{\s*position: relative;\s*display: inline-block;\s*margin: var\(--s3\) 0 var\(--s4\);', html), "notes need top and bottom separation"
assert "function watchNoteTooltips()" in html, "method notes need hover, click, and dismissal behavior"
assert 'html[data-tooltips="true"] details.note.tooltip-hover > p' in html, "method notes need a hover tooltip"
assert "summary.setAttribute('aria-describedby', content.id)" in html, "tooltip content must be associated with its trigger"

# Model Routing Scorecard must render inside 02 Health (g-health) below Session Health.
m_health = re.search(r'<details class="group" id="g-health">.*?</details>\s*<details class="group" id="g-work">', html, re.S)
assert m_health, "missing g-health disclosure group"
health_html = m_health.group(0)
session_health_idx = health_html.find("Runaway &amp; High-Friction Threads")
routing_idx = health_html.find('id="section-model-routing"')
assert session_health_idx != -1, "Session Health section missing inside g-health"
assert routing_idx != -1, "Model Routing Scorecard must render inside g-health"
assert routing_idx > session_health_idx, "Model Routing Scorecard must render after Session Health inside g-health"
assert "Model Routing Scorecard" in health_html, "Model Routing Scorecard title missing inside g-health"
for action in ("ADD_CHECK", "ESCALATE", "DOWNGRADE"):
    assert action in health_html, f"expected {action} recommendation inside g-health Model Routing Scorecard"
assert "Main vs Subagent Role Routing" in health_html, "role routing table missing inside g-health"
assert "Mid-Session Model Transitions" in health_html, "transition pairs table missing inside g-health"

# Main/Subagent skill split must render inside 05 Skills (g-skills).
m_skills = re.search(r'<details class="group" id="g-skills">.*?</details>\s*<details class="group" id="g-coach">', html, re.S)
assert m_skills, "missing g-skills disclosure group"
skills_html = m_skills.group(0)
assert "main /" in skills_html and "sub)" in skills_html, "Main/Subagent skill split missing in Skills table"

out = sys.argv[2]
if out:
    import hashlib
    fresh = hashlib.sha256(html.encode("utf-8")).hexdigest()
    try:
        committed = hashlib.sha256(open(out, encoding="utf-8").read().encode("utf-8")).hexdigest()
    except OSError:
        committed = ""
    if fresh != committed:
        print(f"examples/demo-sample-report.html is stale: regenerate with "
              f"python3 scripts/lib/debrief_demo_fixture.py --out-dir scripts/fixtures --html examples/demo-sample-report.html", file=sys.stderr)
        sys.exit(2)
PYEOF
then
	ok "fixture render has groups, routing scorecard in g-health, main/sub skill split, and resolving anchors"
else
	no "fixture render structure OR the committed example is stale"
fi

# 4. Demo aggregate invariants: main/subagent skill split and model_routing scorecard.
if python3 -B - "${FIXTURES}/demo-aggregate.json" <<'PYEOF'
import json, sys

agg = json.load(open(sys.argv[1], encoding="utf-8"))
skill_table = agg.get("skill_table") or []
assert skill_table, "skill_table must be non-empty"
has_both = False
has_sub_heavy = False
for row in skill_table:
    assert "main_loads" in row and "subagent_loads" in row, f"missing main/sub split on {row.get('skill')}"
    ml, sl, mined = row["main_loads"], row["subagent_loads"], row["mined_loads"]
    assert isinstance(ml, int) and isinstance(sl, int) and ml >= 0 and sl >= 0, row
    assert ml + sl == mined, f"main_loads ({ml}) + subagent_loads ({sl}) != mined_loads ({mined}) for {row.get('skill')}"
    if ml > 0 and sl > 0:
        has_both = True
    if sl > ml:
        has_sub_heavy = True
assert has_both, "expected at least one skill used in both main and subagent sessions"
assert has_sub_heavy, "expected at least one subagent-heavy skill"

mr = agg.get("model_routing") or {}
assert mr.get("sessions_analyzed", 0) > 0, "model_routing.sessions_analyzed must be > 0"
assert mr.get("by_shape_model"), "model_routing.by_shape_model must be populated"
assert mr.get("by_role_model"), "model_routing.by_role_model must be populated"
assert (mr.get("escalations") or {}).get("up_count", 0) > 0, "expected upward escalations"
assert mr.get("unchecked_side_effects"), "expected unchecked fast-tier side effects"
assert mr.get("overrouted_frontier_pct", 0) > 0, "expected overrouted_frontier_pct > 0"
rec_actions = {r.get("action") for r in (mr.get("recommendations") or [])}
assert {"ADD_CHECK", "ESCALATE", "DOWNGRADE"}.issubset(rec_actions), f"missing actions: {rec_actions}"
PYEOF
then
	ok "demo aggregate satisfies main_loads + subagent_loads == mined_loads and model_routing invariants"
else
	no "demo aggregate main/sub split or model_routing invariants"
fi

# 5. No absolute paths or external URLs leak into the synthetic fixture JSON or rendered HTML.
if python3 -B - "${FIXTURES}/demo-aggregate.json" "${FIXTURES}/demo-synthesis.json" "${work}/demo.html" "${EXAMPLE}" <<'PYEOF'
import json, re, sys

def strings(value):
    if isinstance(value, str):
        yield value
    elif isinstance(value, dict):
        for child in value.values():
            yield from strings(child)
    elif isinstance(value, list):
        for child in value:
            yield from strings(child)

for path in sys.argv[1:3]:
    with open(path, encoding="utf-8") as handle:
        document = json.load(handle)
    for value in strings(document):
        assert not value.startswith(("/", "file:", "http:", "https:")), value

benign_xmlns = {"http://www.w3.org/2000/svg", "http://www.w3.org/1999/xlink"}
abs_path_re = re.compile(r"(?:/Users/|/home/|/var/|/tmp/)[^\s\"'<>)]*")
url_re = re.compile(r"(?:https?|file)://[^\s\"'<>)]+", re.IGNORECASE)

for html_path in sys.argv[3:]:
    html_doc = open(html_path, encoding="utf-8").read()
    bad_paths = abs_path_re.findall(html_doc)
    assert not bad_paths, f"absolute local path(s) leaked in {html_path}: {bad_paths[:5]}"
    bad_urls = [u for u in url_re.findall(html_doc) if u not in benign_xmlns]
    assert not bad_urls, f"external/file URL(s) leaked in {html_path}: {bad_urls[:5]}"
PYEOF
then
	ok "fixture JSON and rendered HTML contain no absolute local paths or external URLs"
else
	no "fixture JSON or rendered HTML contains absolute local paths or external URLs"
fi

echo "PASS test-debrief-fixture: ${PASS} checks green, ${FAIL} failed"
[ "${FAIL}" -eq 0 ]
