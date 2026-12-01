#!/usr/bin/env python3
"""Shared session topology owner: symmetric parent<->child and team linkage.

Single source of truth for resolving session hierarchies across all harnesses
(``parent_session``, ``child_sessions``, and ``team_id``). Pure and side-effect
free: never mutates child ``skill_loads`` onto parent metas so token
attribution in ``debrief_skill_costs.py`` stays exact with zero double-counting.
"""
from collections import Counter, deque

from debrief_common import canon_skill


def _start_sort_key(meta, key):
    """Deterministic sort key favoring earliest observed session start, then key."""
    if isinstance(meta, dict):
        for field in ("first_epoch", "source_mtime", "last_epoch"):
            val = meta.get(field)
            if isinstance(val, (int, float)) and not isinstance(val, bool) and val > 0:
                return (0, float(val), key)
    return (1, 0.0, key)


def _canonical_skills(meta):
    """Sorted unique canonical skill names loaded directly by one meta."""
    if not isinstance(meta, dict):
        return []
    return sorted({
        sk for raw in (meta.get("skill_loads") or [])
        for sk in (canon_skill(raw),)
        if sk
    })


def _is_ancestor(parent_of, candidate_ancestor, node):
    """True when ``candidate_ancestor`` is ``node`` or an ancestor of ``node``."""
    cur = node
    seen = set()
    while cur is not None and cur not in seen:
        if cur == candidate_ancestor:
            return True
        seen.add(cur)
        cur = parent_of.get(cur)
    return False


def _link_edge(parent_of, children_of, parent_key, child_key):
    """Add ``parent_key -> child_key`` if child is unparented and cycle-free."""
    if parent_key == child_key or child_key in parent_of:
        return False
    if _is_ancestor(parent_of, child_key, parent_key):
        return False
    parent_of[child_key] = parent_key
    children_of.setdefault(parent_key, []).append(child_key)
    return True


def _is_explicit_team_lead(meta, member_metas):
    """True when metadata explicitly marks this session as the team lead."""
    if not isinstance(meta, dict):
        return False
    if meta.get("is_team_lead") is True:
        return True
    role = str(meta.get("team_role") or "").strip().lower()
    if role in ("lead", "leader", "coordinator"):
        return True
    sid = str(meta.get("id") or "")
    if sid and str(meta.get("team_lead") or "").strip() == sid:
        return True
    if sid and any(
        isinstance(m, dict) and str(m.get("team_lead") or "").strip() == sid
        for m in member_metas
    ):
        return True
    return False


def build_session_tree(metas_by_key):
    """Resolve symmetric parent<->child and ``team_id`` linkage across metas.

    Never mutates any meta dict in ``metas_by_key``.

    Returns a dict with:
        - ``parent_of``: ``{child_key: parent_key}``
        - ``children_of``: ``{parent_key: [direct_child_key, ...]}``
        - ``descendants_of``: ``{key: [all_transitive_descendant_keys, ...]}``
        - ``root_of``: ``{key: topmost_ancestor_key}``
        - ``roots``: sorted list of top-level keys (keys without a parent in map)
        - ``children``: ``set`` of all non-root keys (``set(parent_of.keys())``)
        - ``teams``: ``{"<harness>:<team_id>": {"team_id", "harness", "lead", "members"}}``
    """
    if not isinstance(metas_by_key, dict) or not metas_by_key:
        return {
            "parent_of": {},
            "children_of": {},
            "descendants_of": {},
            "root_of": {},
            "roots": [],
            "children": set(),
            "teams": {},
        }

    by_id = {}
    for k in sorted(metas_by_key):
        m = metas_by_key[k]
        if not isinstance(m, dict):
            continue
        h = str(m.get("harness") or "")
        sid = str(m.get("id") or "")
        if h and sid:
            by_id[(h, sid)] = k

    # Pass 1: symmetric explicit parent_session / child_sessions edges.
    explicit_edges = set()
    has_explicit_parent = set()
    for k, m in metas_by_key.items():
        if not isinstance(m, dict):
            continue
        h = str(m.get("harness") or "")
        pid = m.get("parent_session")
        if isinstance(pid, str) and pid:
            pk = by_id.get((h, pid))
            if pk and pk != k:
                explicit_edges.add((pk, k))
                has_explicit_parent.add(k)
        for cid in m.get("child_sessions") or []:
            if isinstance(cid, str) and cid:
                ck = by_id.get((h, cid))
                if ck and ck != k:
                    explicit_edges.add((k, ck))
                    has_explicit_parent.add(ck)

    parent_of = {}
    children_of = {}
    ordered_edges = sorted(
        explicit_edges,
        key=lambda edge: (
            0 if edge[0] not in has_explicit_parent else 1,
            _start_sort_key(metas_by_key[edge[0]], edge[0]),
            _start_sort_key(metas_by_key[edge[1]], edge[1]),
        ),
    )
    for pk, ck in ordered_edges:
        _link_edge(parent_of, children_of, pk, ck)

    # Pass 2: symmetric team_id linkage (lead -> unparented teammates, cycle-safe).
    team_groups = {}
    for k, m in metas_by_key.items():
        if not isinstance(m, dict):
            continue
        tid = str(m.get("team_id") or "").strip()
        if not tid:
            continue
        h = str(m.get("harness") or "")
        grp = team_groups.setdefault((h, tid), set())
        grp.add(k)
        lead_sid = str(m.get("team_lead") or "").strip()
        if lead_sid and (h, lead_sid) in by_id:
            grp.add(by_id[(h, lead_sid)])

    teams = {}
    for (h, tid), member_set in sorted(team_groups.items()):
        members = sorted(member_set, key=lambda k: _start_sort_key(metas_by_key[k], k))
        member_metas = [metas_by_key[k] for k in members]

        def _lead_rank(k):
            in_team_parent = parent_of.get(k) in member_set
            in_team_kids = sum(1 for ck in children_of.get(k, ()) if ck in member_set)
            return (
                0 if _is_explicit_team_lead(metas_by_key[k], member_metas) else 1,
                1 if in_team_parent else 0,
                0 if in_team_kids > 0 else 1,
                1 if k in parent_of else 0,
                _start_sort_key(metas_by_key[k], k),
            )

        lead_key = min(members, key=_lead_rank)
        for mk in members:
            if mk != lead_key:
                _link_edge(parent_of, children_of, lead_key, mk)
        teams[f"{h}:{tid}"] = {
            "team_id": tid,
            "harness": h,
            "lead": lead_key,
            "members": members,
        }

    # Pass 3: deterministic ordering, transitive descendants, and roots.
    for pk in list(children_of):
        children_of[pk] = sorted(
            dict.fromkeys(children_of[pk]),
            key=lambda ck: _start_sort_key(metas_by_key[ck], ck),
        )

    children = set(parent_of.keys())
    roots = sorted(
        (k for k in metas_by_key if k not in children),
        key=lambda k: _start_sort_key(metas_by_key[k], k),
    )

    root_of = {}
    for k in metas_by_key:
        cur = k
        seen = set()
        while cur in parent_of and cur not in seen:
            seen.add(cur)
            cur = parent_of[cur]
        root_of[k] = cur

    descendants_of = {}
    for k in metas_by_key:
        desc = []
        seen = {k}
        queue = deque(children_of.get(k, ()))
        while queue:
            ck = queue.popleft()
            if ck in seen:
                continue
            seen.add(ck)
            desc.append(ck)
            for gk in children_of.get(ck, ()):
                if gk not in seen:
                    queue.append(gk)
        descendants_of[k] = desc

    return {
        "parent_of": parent_of,
        "children_of": children_of,
        "descendants_of": descendants_of,
        "root_of": root_of,
        "roots": roots,
        "children": children,
        "teams": teams,
    }


def rollup_skills_for_root(root_key, metas_by_key, tree=None):
    """Compute read-only main vs subagent skill rollup for one root session.

    Never mutates ``metas_by_key``. Returns canonicalized, deduplicated skill
    lists for the root, its transitive descendants, and each descendant key.
    """
    if tree is None:
        tree = build_session_tree(metas_by_key)
    root_meta = metas_by_key.get(root_key) if isinstance(metas_by_key, dict) else None
    main_skills = _canonical_skills(root_meta)
    desc_keys = list((tree.get("descendants_of") or {}).get(root_key) or [])
    sub_set = set()
    by_child_key = {}
    for ck in desc_keys:
        c_skills = _canonical_skills(metas_by_key.get(ck))
        by_child_key[ck] = c_skills
        sub_set.update(c_skills)
    subagent_skills = sorted(sub_set)
    all_skills = sorted(set(main_skills) | sub_set)
    return {
        "root_key": root_key,
        "main_skills": main_skills,
        "subagent_skills": subagent_skills,
        "all_skills": all_skills,
        "child_count": len(desc_keys),
        "child_keys": desc_keys,
        "by_child_key": by_child_key,
    }


def skill_load_split(metas_by_key, tree=None):
    """Partition per-skill mined session loads into ``(main_loads, subagent_loads)``.

    Every key in ``metas_by_key`` belongs to either root/main or child/subagent,
    so ``main_loads[s] + subagent_loads[s] == mined_loads[s]`` for every skill.
    """
    if tree is None:
        tree = build_session_tree(metas_by_key)
    children = tree.get("children") or set()
    main_loads = Counter()
    subagent_loads = Counter()
    for k, meta in (metas_by_key or {}).items():
        if not isinstance(meta, dict):
            continue
        target = subagent_loads if k in children else main_loads
        for sk in _canonical_skills(meta):
            target[sk] += 1
    return main_loads, subagent_loads
