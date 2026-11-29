# Example Multi-Harness Debrief Report

[`demo-sample-report.html`](demo-sample-report.html) is a complete report rendered
from synthetic data. Open it locally in any browser. It makes zero external
requests: the CSS, the JavaScript, the fonts, and every chart are inline.

The data is fictional. It describes a four-repository project family called
*Atlas Relay*, three harnesses, eighteen skills, and sixteen days of activity.
No session, path, prompt, or skill name comes from a real person's transcripts.
The fixture exists so that design work and screenshots can be published without
leaking anyone's working history.

## Screenshot tour

![Classic Vibrant Slate report summary with Key Insight, 2x2 briefing cards, Agent Optimization Brief, and IDE theme picker](screenshots/01-summary.jpeg)

The report opens with a **Key Insight** banner, a **2×2 color-accented briefing grid** (`What's working`, `What's hindering you`, `Quick wins to try`, `Ambitious workflows`), a collapsible **Agent Optimization Brief** (Markdown + embedded JSON), and a **Terminal/IDE Theme Picker** in the masthead (shown here in **Classic — Vibrant Slate**). Six more groups remain collapsed until needed.

![Tokyo Night dark workflow view with narrative card, chronological response-time buckets, and prompt-distribution bars](screenshots/02-flow.jpeg)

**Tokyo Night** dark theme showing the framed narrative card, key pattern callout, and chronologically ordered response-time and prompt-count charts.

![Catppuccin Mocha dark skill scorecard with highlighted row and tabular metrics](screenshots/03-skills.jpeg)

**Catppuccin Mocha** dark theme showing the skill scorecard with row-hover highlight, plain-English column labels, and inline `How to read` info tooltips.

<img src="screenshots/04-mobile.jpeg" alt="Editorial Paper mobile report summary at 390px with compact sticky navigation" width="390">

**Editorial Paper** on a 390px mobile viewport: the layout stacks into clean single-column cards with a compact sticky navigation bar and horizontally scrollable wide tables.

## Regenerate the example

```bash
cd debrief
python3 scripts/lib/debrief_demo_fixture.py \
  --out-dir scripts/fixtures \
  --html examples/demo-sample-report.html
```

The generator is a pure function of a fixed table, so two runs produce
byte-identical output. `scripts/tests/test-debrief-fixture.sh` fails when the
committed HTML, the committed JSON, or the renderer drifts from that table.

## What the report contains

Seven disclosure groups, in reading order. Only the summary is open on load.

| Group | Contents |
|---|---|
| 01 Summary | Key Insight, 2×2 briefing cards (what's working, hindering, quick wins, ambitious), and copyable Agent Optimization Brief |
| 02 Health | Six-axis radar, diff against the previous report, post-edit impact, session health, cache |
| 03 Work | Project areas, repository activity, goals, tools, languages, session types |
| 04 Flow | Narrative, response gaps, prompt distribution, follow-up reasons, hours, tool errors |
| 05 Skills | Per-harness activity, the skill scorecard, PR review catches, version trends, trigger evals, Pareto front, recommendations |
| 06 Coach | Wins, friction with remediation, hook health & guard causes, coaching playbook, rules and skills to add |
| 07 Next | Usage patterns, horizon workflows, and what the report does not track |

## Changing the data

Edit the tables at the top of `scripts/lib/debrief_demo_fixture.py`:

- `SKILLS` drives the scorecard, cost attribution, and Pareto front.
- `_SPEC` holds the first twelve sessions; `_demo_metas()` generates the rest.
- `build_demo_synthesis()` holds the model-written narrative fields, which a real
  run would get from the synthesis step.

Derived documents are computed by the same functions the pipeline uses
(`session_health_stats`, `build_coaching_playbook`, `compute_radar_profile`,
`compute_pareto_analysis`), so the fixture cannot drift from the aggregator's
shapes.
