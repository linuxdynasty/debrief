#!/usr/bin/env python3
"""Why a guard hook fired: the context around each block.

Hooks usually exist to cover a gap in the harness: a skill that was not
loaded, context lost at compaction, a subagent started without what it needs.
Every block is evidence of one of those gaps. This module records, per block:

* **phase** — in the session's first tool calls (``cold_start``), soon after a
  compaction (``post_compaction``), or later (``mid_session``);
* **reason** — the hook's own message with paths and skill names removed;
* **demands** — skills the message asked for, and whether each had already
  been loaded earlier in the session (``reload``) or never (``never_loaded``);
* **trigger** — the tool, or for shell commands the command family
  (``git merge-base``), that the hook stopped;
* **kind** — the block's cause: the demanded skill had not been loaded in the
  session when the guard fired (``never_loaded``; the session may load it
  afterwards, which is the guard working), was loaded earlier in a compacted
  session (``context_lost``), was loaded earlier in a session with zero
  compactions (``re_demanded``), was demanded on a harness that does not
  report loads (``skill_demanded``), or, for guards that demand no skill, the
  phase.

Aggregation adds whether the session was a subagent, so the report can say
"67% were a subagent's first steps" and point at the upstream fix.
"""
import re
from collections import Counter, defaultdict

from debrief_common import canon_skill, safe_int, safe_key
from debrief_topology import build_session_tree

COLD_START_CALLS = 10
POST_COMPACT_CALLS = 15
MAX_KEYS = 12
REASON_MAX = 200
CAUSE_KINDS = ("phase", "kind", "trigger", "reason", "demands", "demand_state")

GUARD_ERROR_RE = re.compile(r"^\s*([A-Za-z]+(?::[\w.-]+)?) hook (?:blocking )?error:\s*(?:\[([^\]]*)\])?")
_WRAPPER_PREFIX_RE = re.compile(
    r"^\s*(?:tool\s+(?:call\s+)?)?(?:blocked|denied|rejected)\s+by\s+(?:[a-z_-]+\s+)?hook\s*:\s*"
    r"(?:[^\s:\n]*hooks[/\\][^\s:\n]+:\s*)?",
    re.IGNORECASE,
)
_PATH_RE = re.compile(r"(?:(?<=\s)|^)(?:~|\.{1,2})?/[^\s'\"`,;)]+")
_SKILL_WORD_RE = re.compile(r"skill(?:\(s\)|s)?\b", re.IGNORECASE)
_SKILL_TAIL_RE = re.compile(r"[^:]{0,60}:\s*(\S.*)$")
_NAME_RE = re.compile(r"^[a-z0-9](?:[a-z0-9_.:-]*[a-z0-9])?$")
_PROSE_WORDS = frozenset({"the", "and", "then", "or", "to", "for", "with", "please", "first", "retry", "use", "load"})
_ASSIGN_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*=")
_SUBCOMMAND_RE = re.compile(r"^[a-z][a-z0-9:_-]*$")
_WRAPPERS = {"rtk", "proxy", "command", "env", "time", "sudo", "nohup", "exec"}
_MULTI = {"git", "gh", "go", "npm", "pnpm", "yarn", "kubectl", "docker", "make", "cargo", "terraform", "helm", "aws", "uv", "pip"}
_VALUE_FLAGS = {"-C", "-c", "--git-dir", "--work-tree", "-n", "--namespace", "--context", "--profile", "--region"}


def parse_block_message(text):
    """Reduce a hook's block message to a reusable reason and the skills it demands.

    Args:
        text: The hook's block message, optionally with Claude's
            ``<Event> hook error: [command]:`` prefix.

    Returns:
        ``(reason, demands)``. ``reason`` is the first paragraph (at most two
        lines) with paths replaced by ``<path>`` and a skill list replaced by
        ``<skills>``, so the same guard condition always yields the same text.
        ``demands`` is the raw skill names the message listed.
    """
    s = str(text or "")
    m = GUARD_ERROR_RE.match(s)
    if m:
        s = s[m.end():]
    else:
        wm = _WRAPPER_PREFIX_RE.match(s)
        if wm:
            s = s[wm.end():]
    s = re.sub(r"^[^\w\[(<]+", "", s)
    lines = []
    for line in s.split("\n"):
        line = line.strip()
        if not line:
            if lines:
                break
            continue
        lines.append(line)
        if len(lines) == 2:
            break
    demands = []
    for i, line in enumerate(lines):
        # Try each "skill" on the line: an earlier one may sit inside the hook's own path.
        for wm in _SKILL_WORD_RE.finditer(line):
            sm = _SKILL_TAIL_RE.match(line, wm.end())
            if not sm:
                continue
            raw_list = sm.group(1).strip()
            toks = [t.strip("`\"'.,;)") for t in re.split(r"[,\s]+", raw_list)]
            toks = [t for t in toks if t]
            # A skill list is short and name-shaped; prose after a colon is not.
            comma_list = "," in raw_list and not any(t in _PROSE_WORDS for t in toks)
            if toks and len(toks) <= 8 and all(_NAME_RE.match(t) for t in toks) and (len(toks) == 1 or any("-" in t for t in toks) or comma_list):
                demands = toks
                lines[i] = line[:sm.start(1)] + "<skills>"
                break
    reason = _PATH_RE.sub("<path>", " ".join(lines))
    return re.sub(r"\s+", " ", reason).strip()[:REASON_MAX], demands


def command_family(command):
    """Return a content-light name for a shell command: ``git merge-base``, ``go test``, ``python3``."""
    line = next((ln for ln in str(command or "").split("\n") if ln.strip()), "")
    toks = line.split()
    i = 0
    while i < len(toks):
        t = toks[i]
        if t == "cd":
            while i < len(toks) and toks[i] not in ("&&", ";") and not toks[i].endswith(";"):
                i += 1
            i += 1
        elif _ASSIGN_RE.match(t) or t in _WRAPPERS:
            i += 1
        else:
            break
    if i >= len(toks):
        return ""
    base = toks[i].strip("\"'").rsplit("/", 1)[-1]
    if base in _MULTI:
        j = i + 1
        while j < len(toks) and toks[j].startswith("-"):
            j += 2 if toks[j] in _VALUE_FLAGS else 1
        if j < len(toks) and _SUBCOMMAND_RE.match(toks[j]):
            return f"{base} {toks[j]}"
    return base[:30]


def command_families(command, limit=12):
    """Return the family of every command in a shell line, in order, heredoc bodies excluded."""
    out = []
    for seg in re.split(r"&&|\|\||[;|\n]", str(command or "").split("<<", 1)[0]):
        fam = command_family(seg)
        if fam and fam not in out:
            out.append(fam)
    return out[:limit]


def pick_trigger(trigger, reason):
    """Choose the command a block is about.

    A shell line runs several commands and the transcript does not say which one
    the hook objected to. Prefer the one whose subcommand shares a word with the
    hook's own message (``git merge-base`` for "Cannot commit/merge ...");
    return ``""`` when no command matches rather than blaming ``trigger[0]``.
    """
    if not isinstance(trigger, (list, tuple)):
        return str(trigger or "")
    words = set(re.findall(r"[a-z]{4,}", str(reason or "").lower()))
    for fam in trigger:
        if " " in fam and fam.split()[-1].split("-")[0] in words:
            return fam
    for fam in trigger:
        if " " not in fam and fam.lower() in words:
            return fam
    return ""


def record_cause(tracker, hook, text="", trigger=""):
    """Record the context of one guard block on a ``HookTracker``."""
    c = tracker.causes[hook]
    if tracker.compactions and tracker.since_compact <= POST_COMPACT_CALLS:
        phase = "post_compaction"
    elif tracker.tool_calls <= COLD_START_CALLS:
        phase = "cold_start"
    else:
        phase = "mid_session"
    c["phase"][phase] += 1
    reason, demands = parse_block_message(text)
    trig = pick_trigger(trigger, reason)
    if trig:
        c["trigger"][trig[:40]] += 1
    if reason:
        c["reason"][reason] += 1
    never = 0
    for raw in demands:
        sk = canon_skill(raw) or raw
        c["demands"][sk] += 1
        if not tracker.tracks_skill_loads:
            # This harness does not report confirmed loads: do not guess never-loaded vs. lost.
            c["demand_state"]["unknown"] += 1
            continue
        loaded = sk in tracker.loaded_skills
        never += 0 if loaded else 1
        c["demand_state"]["reload" if loaded else "never_loaded"] += 1
    # What the guard demanded says more than how far into the session the block came.
    # Never claim context_lost when zero compactions occurred in the session.
    if not demands:
        kind = phase
    elif not tracker.tracks_skill_loads:
        kind = "skill_demanded"
    elif never:
        kind = "never_loaded"
    elif tracker.compactions > 0:
        kind = "context_lost"
    else:
        kind = "re_demanded"
    c["kind"][kind] += 1


def causes_to_meta(causes):
    """Serialise a tracker's causes, keeping the top keys of each counter."""
    return {h: {k: dict(c[k].most_common(MAX_KEYS)) for k in CAUSE_KINDS if c.get(k)} for h, c in causes.items()}


def _ordered(counter, limit=MAX_KEYS):
    return dict(sorted(counter.items(), key=lambda kv: (-kv[1], kv[0]))[:limit])


def aggregate_causes(metas, aliases):
    """Roll block context up per hook.

    Args:
        metas: Session meta dicts.
        aliases: Hook id -> readable name map from ``aggregate_hook_health``.

    Returns:
        ``(why_by_hook, compaction_hooks, compactions)``: an explanation dict per
        hook name, the names of hooks that run on compaction events, and the
        number of compactions seen.
    """
    metas_list = list(metas)
    metas_by_key = {}
    key_for_idx = {}
    for idx, m in enumerate(metas_list):
        if not isinstance(m, dict):
            continue
        h = str(m.get("harness") or "").strip().lower() or "_default"
        sid = str(m.get("id") or "").strip()
        if sid:
            k = safe_key(h, sid)
            if k in metas_by_key:
                k = f"{k}__{idx}"
        else:
            k = f"{h}__anon_{idx}"
        if not m.get("harness") and sid:
            view = dict(m)
            view["harness"] = h
            metas_by_key[k] = view
        else:
            metas_by_key[k] = m
        key_for_idx[idx] = k
    tree = build_session_tree(metas_by_key)
    child_keys = tree.get("children") or set()

    acc = defaultdict(lambda: defaultdict(Counter))
    explained = Counter()
    compaction_hooks = set()
    compactions = 0
    for idx, m in enumerate(metas_list):
        if not isinstance(m, dict):
            continue
        hh = m.get("hook_health") if isinstance(m.get("hook_health"), dict) else {}
        compactions += safe_int(hh.get("compactions"), 0)
        for hook, evs in (hh.get("events") or {}).items():
            if any("compact" in str(e).lower() for e in (evs or {})):
                compaction_hooks.add(aliases.get(hook, hook))
        k = key_for_idx.get(idx)
        where = "subagent" if ((k in child_keys) or bool(m.get("parent_session"))) else "main"
        for hook, c in (hh.get("causes") or {}).items():
            name = aliases.get(hook, hook)
            a = acc[name]
            for kind in CAUSE_KINDS:
                for key, n in ((c or {}).get(kind) or {}).items():
                    a[kind][key] += safe_int(n, 0)
            kinds = (c or {}).get("kind") or (c or {}).get("phase") or {}
            for kind, n in kinds.items():
                n = safe_int(n, 0)
                explained[name] += n
                a["where"][where] += n
                if kind == "never_loaded":
                    cause = "subagent_without_skill" if where == "subagent" else "skill_not_triggered"
                elif kind in ("context_lost", "re_demanded", "post_compaction", "skill_demanded"):
                    cause = kind
                elif kind == "cold_start":
                    cause = "subagent_cold_start" if where == "subagent" else "main_cold_start"
                else:
                    cause = "subagent_mid_session" if where == "subagent" else "mid_session"
                a["cause"][cause] += n
    why = {}
    for name, a in acc.items():
        total = explained[name]
        if not total:
            continue
        why[name] = {
            "explained": total,
            "where": _ordered(a["where"]),
            "phase": _ordered(a["phase"]),
            "causes": [
                {"cause": k, "count": n, "share": round(n / total, 2)}
                for k, n in sorted(a["cause"].items(), key=lambda kv: (-kv[1], kv[0]))
            ],
            "demands": _ordered(a["demands"], 6),
            "demand_state": _ordered(a["demand_state"]),
            "trigger": _ordered(a["trigger"], 6),
            "reason": _ordered(a["reason"], 3),
        }
    return why, compaction_hooks, compactions
