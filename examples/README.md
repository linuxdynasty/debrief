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

### 1. Executive Summary (`Classic — Vibrant Slate`)
![Classic Vibrant Slate report summary with Key Insight, 2x2 briefing cards, Agent Optimization Brief, and IDE theme picker](screenshots/01-summary.jpeg)

The report opens with a **Key Insight** banner, a **2×2 color-accented briefing grid** (`What's working`, `What's hindering you`, `Quick wins to try`, `Ambitious workflows`), a collapsible **Agent Optimization Brief** (Markdown + embedded JSON), and a **Terminal/IDE Theme Picker** in the masthead. Six more groups remain collapsed until needed.

### 2. Report Diff, Accountability & Post-Edit Git Impact (`Editorial Paper`)
![Editorial Paper health view showing overlaid 6-axis Trajectory Radar, diff vs previous report with recommendation accountability, and post-edit git impact](screenshots/05-diff-health.jpeg)

Overlaid **6-axis Trajectory Radar** (dashed previous vs. filled current), KPI deltas, **Recommendation Accountability** (`DONE + VERIFIED`, `DONE + NO EFFECT`, `NOT DONE (X2)`), and **Post-Edit Impact** splitting sessions before and after your latest skill/hook commits.

### 3. Model Routing Scorecard (`Dracula`)
![Dracula Model Routing Scorecard showing KPI tiles, fast-tier safety check notice, within-harness ADD_CHECK/ESCALATE/DOWNGRADE recommendations, task-shape matrix, role routing, and mid-session transitions](screenshots/10-model-routing.jpeg)

Classifies sessions across 8 deterministic task shapes (`irreversible_side_effect`, `debugging`, `multi_file_impl`, `single_file_impl`, `small_edit_or_format`, `planning_or_review`, `lookup_read_only`, `conversation_only`), flags unchecked fast-tier remote side effects with exact per-action counts and sample session IDs, recommends strictly within-harness `ADD_CHECK`, `ESCALATE`, and `DOWNGRADE` moves, and breaks down main vs. subagent model roles and mid-session tier escalations.

### 4. Hook Health & Root-Cause Guard Analysis (`Tokyo Night`)
![Tokyo Night Hook Health table separating broken, friction, slow, and guarding hooks with root-cause explanation of why guards fired](screenshots/06-hook-health.jpeg)

Separates **broken** and **slow** hooks from **guarding** hooks doing their job, flags **friction** only on 3+ consecutive retry loops, and explains *why* busy guards fired (subagents missing the skill, context lost after compaction, skill not triggered) with concrete upstream fixes.

### 5. Skill Scorecard & Main/Subagent Splits (`Catppuccin Mocha`)
![Catppuccin Mocha dark skill scorecard with main vs. subagent load splits, hook loads, nudged percentage, overhead, errors, and win rate](screenshots/03-skills.jpeg)

Shows exact main vs. subagent load splits (`11 (7 main / 4 sub)`) via symmetric session topology without token double-counting, natural loads vs. hook-forced nudges (`Nudged %`), total tokens, context overhead, error rates, and A/B eval win rates with inline `How to read` tooltips.

### 6. Pareto Front & Create / Modify / Remove Actions (`Nord`)
![Nord Pareto Front scatter plot with HEAD regression alerts and Create/Modify/Remove skill recommendations](screenshots/07-skill-actions-pareto.jpeg)

Surfaces `HEAD` regressions, outperformed skills, and concrete **Create / Modify / Remove** recommendations (including zero-load unused skills to retire).

### 7. Post-Push PR Review Catches & Escape Rate (`GitHub Light`)
![GitHub Light Post-Push PR Review Catches and Escape Rate card mapping missed bug categories back to loaded skills](screenshots/08-pr-escapes.jpeg)

Separates real escaped PR bugs (P0/P1/P2) from CI-timing false alarms and traces missed bugs back to the exact local sessions and loaded skills.

### 8. One-Click Agent Optimization Brief (`One Dark Pro`)
![One Dark Pro expanded Agent Optimization Brief with Copy Markdown Brief button and prioritized action checklist](screenshots/09-agent-brief.jpeg)

Structured, prioritized Markdown checklist (plus embedded JSON) covering skill fixes, hook repairs, routing `ADD_CHECK`/`ESCALATE`/`DOWNGRADE` moves, and `AGENTS.md` rules — ready to copy and paste straight back into a coding agent.

### 9. Workflow Timing (`Tokyo Night`) & Mobile Layout (`Editorial Paper`)
![Tokyo Night dark workflow view with narrative card, chronological response-time buckets, and prompt-distribution bars](screenshots/02-flow.jpeg)

<img src="screenshots/04-mobile.jpeg" alt="Editorial Paper mobile report summary at 390px with compact sticky navigation" width="390">

Chronological response-time and prompt-count distributions on desktop, plus a clean single-column mobile layout at 390px with compact sticky navigation and horizontally scrollable wide tables.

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
| 02 Health | Six-axis radar, diff against the previous report, post-edit impact, session health, cache, and Model Routing Scorecard (`task_shape × model`) |
| 03 Work | Project areas, repository activity, goals, tools, languages, session types |
| 04 Flow | Narrative, response gaps, prompt distribution, follow-up reasons, hours, tool errors |
| 05 Skills | Per-harness activity, the skill scorecard, PR review catches, version trends, trigger evals, Pareto front, recommendations |
| 06 Coach | Wins, friction with remediation, hook health & guard causes, coaching playbook, rules and skills to add |
| 07 Next | Usage patterns, horizon workflows, and what the report does not track |

## Changing the data

Edit the tables at the top of `scripts/lib/debrief_demo_fixture.py`:

- `SKILLS` drives the scorecard, cost attribution, and Pareto front.
- `_SPEC` holds the first twenty-four sessions; `_demo_metas()` generates the rest.
- `build_demo_synthesis()` holds the model-written narrative fields, which a real
  run would get from the synthesis step.

Derived documents are computed by the same functions the pipeline uses
(`session_health_stats`, `compute_routing_scorecard`, `build_coaching_playbook`,
`compute_radar_profile`, `compute_pareto_analysis`), so the fixture cannot drift
from the aggregator's shapes.
