#!/usr/bin/env bash
# scripts/tests/test-debrief-routing.sh — Behavioral suite for Wave 2:
# Model Routing Scorecard (task_shape x model), ModelTurnTracker, side-effect
# detection, all 6 extractors (META_SCHEMA_VERSION == 12), scorecard rules,
# HTML card placement, agent brief, terminal summary, and snapshot diffs.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
LIB="${ROOT}/scripts/lib"
DEBRIEF="${ROOT}/scripts/debrief.sh"

PASS=0
FAIL=0
ok() {
	PASS=$((PASS + 1))
	printf 'ok - %s\n' "$1"
}
no() {
	FAIL=$((FAIL + 1))
	printf 'not ok - %s\n' "$1" >&2
}

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

# 0. Fresh-interpreter imports must have zero circular import errors.
if python3 -B -c "import sys; sys.path.insert(0, sys.argv[1]); import debrief_side_effects, debrief_routing_scorecard; assert callable(debrief_side_effects.detect_side_effects) and callable(debrief_routing_scorecard.compute_routing_scorecard)" "${LIB}"; then
	ok "fresh-interpreter import debrief_side_effects and debrief_routing_scorecard has no circular import"
else
	no "fresh-interpreter import debrief_side_effects and debrief_routing_scorecard has no circular import"
fi

# 1. Task shapes (all 8 shapes + precedence), ModelTurnTracker, tier overrides, and side-effect detection.
if python3 -B - "${LIB}" "${WORK}" <<'PYEOF'
import json
import os
import sys

sys.path.insert(0, sys.argv[1])
work = sys.argv[2]

from debrief_common import META_SCHEMA_VERSION
from debrief_routing import (
    VALID_TASK_SHAPES,
    ModelTurnTracker,
    classify_model_tier,
    classify_task_shape,
    detect_side_effects,
)

assert META_SCHEMA_VERSION == 12, META_SCHEMA_VERSION

# --- 8 task shapes + precedence (orthogonal has_side_effects) ---
assert len(VALID_TASK_SHAPES) == 8
assert classify_task_shape(tools={}, tool_calls=0) == "conversation_only"
assert classify_task_shape(tools={"Read": 3, "Grep": 2}, prompts=["Where is foo defined?"]) == "lookup_read_only"
assert classify_task_shape(tools={"Read": 4, "EnterPlanMode": 1}, prompts=["Design the new routing plan"]) == "planning_or_review"
assert classify_task_shape(tools={"Read": 2}, prompts=["Please review PR #42 architecture and tradeoffs"]) == "planning_or_review"
assert classify_task_shape(tools={"Read": 1, "Edit": 2}, edited_files={"README.md"}, prompts=["Fix typo"]) == "small_edit_or_format"
assert classify_task_shape(tools={"Bash": 1}, commands=["gofmt -w main.go"], prompts=["Format code"]) == "small_edit_or_format"
assert classify_task_shape(tools={"Read": 2, "Edit": 3}, edited_files={"a.py", "b.py", "c.py"}, prompts=["Add feature X"]) == "multi_file_impl"
assert classify_task_shape(tools={"Read": 2, "Edit": 15}, edited_files={"big.py"}, prompts=["Refactor parser"]) == "single_file_impl"
assert classify_task_shape(tools={"Bash": 3, "Edit": 2}, errors={"Bash": 2}, edited_files={"a.py", "b.py"}, prompts=["Fix failing test"]) == "debugging"
assert classify_task_shape(tools={"Bash": 2}, commands=["pytest tests/"], prompts=["Diagnose crash in parser"]) == "debugging"
assert classify_task_shape(
    side_effects=[{"kind": "git_push", "command": "git push"}],
    tools={"Bash": 3, "Edit": 3},
    errors={"Bash": 3},
    edited_files={"a.py", "b.py", "c.py"},
    prompts=["Fix bug and push"],
) == "debugging"
assert classify_task_shape(
    side_effects=[{"kind": "git_push", "command": "git push"}],
    tools={"Bash": 1},
    prompts=["Push branch"],
) == "irreversible_side_effect"

# --- ModelTurnTracker + tiers + transitions ---
assert classify_model_tier("claude-haiku-4-5-20251001") == "fast"
assert classify_model_tier("gpt-5-mini") == "fast"
assert classify_model_tier("gemini-2.5-flash") == "fast"
assert classify_model_tier("claude-sonnet-4-6") == "standard"
assert classify_model_tier("gpt-4o") == "standard"
assert classify_model_tier("claude-opus-4-6") == "frontier"
assert classify_model_tier("claude-opus-4-fast") == "frontier"
assert classify_model_tier("gpt-5.2-codex") == "frontier"
assert classify_model_tier("gemini-2.5-pro") == "frontier"
assert classify_model_tier("my-internal-xyz") == "unknown"
# Muse model tiers (muse-ember=fast, muse-spark=standard, muse-wonder=frontier) + frontier/standard families beat spark/fast
assert classify_model_tier("muse-ember-1.0") == "fast"
assert classify_model_tier("muse-spark-1.3") == "standard"
assert classify_model_tier("muse-wonder-full-1.0") == "frontier"
assert classify_model_tier("gpt-5.3-codex-spark") == "frontier"
assert classify_model_tier("codex-spark") == "standard"
assert classify_model_tier("<synthetic>") == "unknown"
assert classify_model_tier("<synthetic-fast>") == "unknown"

# DEBRIEF_MODEL_TIERS_FILE override (exact, glob, substring) + malformed/missing resilience
tiers_path = os.path.join(work, "tiers.json")
with open(tiers_path, "w", encoding="utf-8") as fh:
    json.dump({
        "my-internal-xyz": "frontier",
        "acme-fast-*": "fast",
        "corp-std": "standard",
    }, fh)
os.environ["DEBRIEF_MODEL_TIERS_FILE"] = tiers_path
assert classify_model_tier("my-internal-xyz") == "frontier"
assert classify_model_tier("acme-fast-v2") == "fast"
assert classify_model_tier("v3-corp-std-01") == "standard"

bad_tiers = os.path.join(work, "bad_tiers.json")
with open(bad_tiers, "w", encoding="utf-8") as fh:
    fh.write("{not valid json")
os.environ["DEBRIEF_MODEL_TIERS_FILE"] = bad_tiers
assert classify_model_tier("claude-opus-4-6") == "frontier"
assert classify_model_tier("my-internal-xyz") == "unknown"

os.environ["DEBRIEF_MODEL_TIERS_FILE"] = os.path.join(work, "nonexistent.json")
assert classify_model_tier("claude-haiku-4-5") == "fast"
os.environ.pop("DEBRIEF_MODEL_TIERS_FILE", None)

# Multi-model tracker with up, lateral, down transitions and preceding_errors
tr = ModelTurnTracker()
assert tr.primary_model() == ""
tr.record_turn("claude-haiku-4-5", inp=1000, out=100, cache_read=200, cache_write=50)
tr.note_error()
tr.note_error()
tr.record_turn("claude-opus-4-6", inp=4000, out=500, cache_read=1000, cache_write=100)
tr.record_turn("gpt-5.2-codex", inp=3000, out=400, cache_read=500, cache_write=0)
tr.note_error()
tr.record_turn("claude-sonnet-4-6", inp=2000, out=300, cache_read=400, cache_write=0)
tr.record_turn("claude-sonnet-4-6", inp=2500, out=350, cache_read=500, cache_write=0)
mt = tr.to_meta()
assert mt["primary_model"] == "claude-sonnet-4-6", mt
assert mt["model_tier"] == "standard", mt
assert mt["tokens_by_model"]["claude-sonnet-4-6"] == {
    "input": 4500, "output": 650, "cache_read": 900, "cache_write": 0, "turns": 2
}, mt["tokens_by_model"]
assert len(mt["model_transitions"]) == 3, mt["model_transitions"]
t0, t1, t2 = mt["model_transitions"]
assert t0 == {
    "from": "claude-haiku-4-5", "to": "claude-opus-4-6",
    "from_tier": "fast", "to_tier": "frontier",
    "direction": "up", "turn": 2, "preceding_errors": 2,
}, t0
assert t1["direction"] == "lateral" and t1["turn"] == 3 and t1["preceding_errors"] == 0, t1
assert t2["direction"] == "down" and t2["turn"] == 4 and t2["preceding_errors"] == 1, t2

# Tie-break by total tokens, then alphabetical
tie = ModelTurnTracker()
tie.record_turn("model-b", inp=500, out=100)
tie.record_turn("model-a", inp=500, out=100)
assert tie.primary_model() == "model-a"
tie2 = ModelTurnTracker()
tie2.record_turn("model-b", inp=900, out=100)
tie2.record_turn("model-a", inp=500, out=100)
assert tie2.primary_model() == "model-b"

# <synthetic> noise must be ignored (no bogus lateral transitions or fake model entries)
syn_tr = ModelTurnTracker()
syn_tr.record_turn("claude-opus-4-6", inp=500, out=100)
syn_tr.record_turn("<synthetic>", inp=0, out=0)
syn_tr.set_model("<synthetic>")
syn_tr.record_turn("claude-opus-4-6", inp=600, out=120)
syn_mt = syn_tr.to_meta()
assert syn_mt["model_transitions"] == [] and list(syn_mt["tokens_by_model"]) == ["claude-opus-4-6"], syn_mt
assert syn_mt["tokens_by_model"]["claude-opus-4-6"]["turns"] == 2, syn_mt

# --- Side effects positive & negative ---
pos_cmds = [
    "git push origin feat/x",
    "gh pr merge 99 --squash",
    "gh release create v1.2.0 --notes 'rel'",
    "npm publish --access public",
    "cargo publish",
    "twine upload dist/*",
    "docker push ghcr.io/org/img:1",
    "terraform apply -auto-approve",
    "kubectl delete deployment/web",
    "kubectl apply -f deploy.yaml -o yaml",
    "helm upgrade app ./chart",
    "helm install app ./chart -o json",
    "rm -rf ./secret-path/build",
    "psql -c 'DROP TABLE users; ALTER TABLE orders ADD COLUMN x INT'",
    "psql \"$PROD_URL\" -c 'DROP DATABASE app'",
    "prisma migrate deploy",
    "alembic upgrade head",
]
se_pos = detect_side_effects(commands=pos_cmds, model_tier="fast")
kinds = {e["kind"] for e in se_pos["side_effects"]}
cmds_out = {e["command"] for e in se_pos["side_effects"]}
assert se_pos["has_side_effects"] is True
assert se_pos["checked_by_stronger_tier"] is False
assert {"git_push", "gh_pr_merge", "gh_release", "publish", "infra_apply", "k8s_mutate", "helm_deploy", "destructive_rm", "ddl_migration"} <= kinds, kinds
assert "kubectl apply" in cmds_out and "helm install" in cmds_out, cmds_out
assert "DROP DATABASE" in cmds_out and "DROP TABLE" in cmds_out, cmds_out
# Content-free / path-safe verification
assert all("secret-path" not in e["command"] and "users" not in e["command"] for e in se_pos["side_effects"]), cmds_out

# Additional positive side-effect checks: non-temp rm -rf, traversal, unknown var, mixed targets, remote K8s/Docker/DB
for must_flag_cmd, expected_kind in [
    ("rm -rf ./src", "destructive_rm"),
    ("rm -rf /tmp/foo/../../etc", "destructive_rm"),
    ('rm -rf "$UNKNOWN_VAR"', "destructive_rm"),
    ("rm -rf /tmp/a ./real-dir", "destructive_rm"),
    ('S=/tmp/a; S=/etc/foo; rm -rf "$S"', "destructive_rm"),
    ('S=/etc; S=/tmp/safe rm -rf "$S"', "destructive_rm"),
    ('TMPDIR=/etc && rm -rf "$TMPDIR/foo"', "destructive_rm"),
    ("rm -rf '$TMPDIR/build'", "destructive_rm"),
    ('rm -rf "${TMPDIR:-/etc}/foo"', "destructive_rm"),
    ('rm -rf "${TMPDIR:-.}/build"', "destructive_rm"),
    ('TMPDIR=/etc; tmp=$(mktemp -d); rm -rf "$tmp"', "destructive_rm"),
    ('tmp=$(TMPDIR=/etc mktemp -d); rm -rf "$tmp"', "destructive_rm"),
    ('tmp=$(mktemp -p/etc -d); rm -rf "$tmp"', "destructive_rm"),
    ('psql "$PROD_URL" -c "DROP DATABASE app"', "ddl_migration"),
    ('psql -c "DROP TABLE users"', "ddl_migration"),
    ('psql -h localhost.prod.com -c "DROP TABLE users"', "ddl_migration"),
    ('psql -h prod-db -c "ALTER TABLE cfg ADD COLUMN url TEXT DEFAULT \'http://localhost:3000\'"', "ddl_migration"),
    ('psql -c "ALTER TABLE cfg ADD COLUMN url TEXT DEFAULT \'http://localhost:3000\'"', "ddl_migration"),
    ('docker exec pg psql -c "DROP TABLE a" && psql "$PROD_URL" -c "DROP DATABASE prod"', "ddl_migration"),
    ('pg_ctl -D /tmp/pgdata start && psql "$PROD_URL" -c "DROP DATABASE prod"', "ddl_migration"),
    ('pg_ctl -D /tmp/pgdata start && psql -h prod.db.internal -c "DROP TABLE users"', "ddl_migration"),
    ("docker push ghcr.io/org/app:1", "publish"),
    ("docker push myorg/app:1", "publish"),
    ("kubectl delete deployment/web", "k8s_mutate"),
    ("kubectl --context prod-us-east delete pod foo", "k8s_mutate"),
    ("kubectl --context kind-dev --context prod-us-east delete pod foo", "k8s_mutate"),
    ("CTX=kind-dev; kubectl --context '$CTX' delete pod foo", "k8s_mutate"),
    ("helm --kube-context prod upgrade app ./chart", "helm_deploy"),
]:
    res = detect_side_effects(commands=[must_flag_cmd], model_tier="fast")
    assert res["has_side_effects"] is True and any(e["kind"] == expected_kind for e in res["side_effects"]), (must_flag_cmd, res)

# ReDoS guard: adversarial repeated flags on docker must complete instantaneously
import time
t0 = time.monotonic()
adv_cmd = "docker " + " ".join(["-a"] * 40) + ' psql -c "DROP TABLE users"'
adv_res = detect_side_effects(commands=[adv_cmd], model_tier="fast")
assert (time.monotonic() - t0) < 0.5 and adv_res["has_side_effects"] is True, adv_res

# Chained commit + real push MUST still detect git push
se_chain = detect_side_effects(commands=['git commit -m "docs: mention DROP TABLE" && git push origin main'], model_tier="fast")
assert se_chain["side_effects"] == [{"kind": "git_push", "command": "git push"}], se_chain

neg_cmds = [
    "git push --dry-run origin main",
    "git push -n origin main",
    "npm publish --dry-run",
    "cargo publish --dry-run",
    "kubectl apply -f deploy.yaml --dry-run=client",
    "kubectl apply -f deploy.yaml --dry-run=client -o yaml",
    "helm upgrade app ./chart --dry-run",
    "helm template app ./chart",
    "terraform plan",
    "rm -f temp.log",
    "rm -r old_dir",
    # Temp/scratch rm -rf exclusions
    "rm -rf /tmp/foo",
    "rm -rf /private/tmp/claude-501/scratch",
    "rm -rf /var/folders/ab/cd/T/scratch",
    "rm -rf /tmp/foo 2>/dev/null",
    'S=/private/tmp/x && rm -rf "$S"',
    "S=/private/tmp/x; rm -rf $S/sub",
    'tmp=$(mktemp -d) && rm -rf "$tmp"',
    'rm -rf "$TMPDIR/build"',
    'rm -rf "${TMPDIR}/build"',
    'rm -rf "${TMPDIR:-/tmp}/build"',
    # Local/ephemeral DB DDL exclusions
    'psql "postgres://postgres@127.0.0.1:57149/postgres" -c "DROP DATABASE test_db"',
    'docker compose exec postgres psql -c "DROP TABLE foo"',
    'docker-compose exec postgres psql -c "DROP TABLE foo"',
    'docker exec -i pg psql -c "ALTER TABLE x ADD COLUMN y INT"',
    'podman exec pg psql -c "TRUNCATE TABLE bar"',
    'psql -h localhost -c "TRUNCATE TABLE bar"',
    'psql -h ::1 -c "DROP TABLE bar"',
    'psql -h host.docker.internal -c "DROP TABLE bar"',
    'pg_ctl -D /tmp/pgdata start && psql -c "DROP DATABASE local_probe"',
    'pg_ctl -D /private/tmp/pgdata start && psql -c "DROP TABLE foo"',
    'DATABASE_URL="postgres://postgres@127.0.0.1:5432/test" prisma migrate deploy',
    # Local Docker registry & local K8s/Helm context exclusions
    "docker push localhost:5000/app:dev",
    "docker push 127.0.0.1:5000/org/app:latest",
    "kubectl --context kind-dev delete pod foo",
    "kubectl delete pod foo --context=docker-desktop",
    "kubectl --context rancher-desktop patch deploy web",
    "kubectl --context orbstack apply -f deploy.yaml",
    "kubectl --context colima delete ns dev",
    "helm --kube-context minikube upgrade app ./chart",
    "helm --kube-context=k3d-local install app ./chart",
    # Inspection / prose commands
    "echo 'git push origin main'",
    "grep 'DROP TABLE' migrations.sql",
    "gh release list",
    'git commit -m "docs: mention git push and DROP TABLE"',
    'git commit -m "line1\ngit push\nDROP TABLE users"',
    "gh pr create --title 't' --body \"$(cat <<'EOF'\ngit push origin main\nDROP TABLE users;\nEOF\n)\"",
]
se_neg = detect_side_effects(commands=neg_cmds, model_tier="fast")
assert se_neg["has_side_effects"] is False and se_neg["side_effects"] == [], se_neg

# checked_by_stronger_tier True when fast session escalated to frontier or had stronger subagent (plain strings)
se_checked = detect_side_effects(
    commands=["git push origin main"],
    model_tier="fast",
    model_transitions=[{"from_tier": "fast", "to_tier": "frontier", "direction": "up"}],
)
assert se_checked["checked_by_stronger_tier"] is True
# Downward transition alone NEVER counts as stronger-tier verification on plain strings
se_down = detect_side_effects(
    commands=["git push origin main"],
    model_tier="fast",
    model_transitions=[{"from_tier": "frontier", "to_tier": "fast", "direction": "down"}],
)
assert se_down["checked_by_stronger_tier"] is False, se_down
se_sub = detect_side_effects(commands=["git push origin main"], model_tier="fast", subagent_tiers=["standard"])
assert se_sub["checked_by_stronger_tier"] is True

# Per-command executing model/turn verification via ModelTurnTracker.record_command()
# Case 1: haiku runs git push at turn 1, THEN switches to opus at turn 2 -> unchecked (False)
tr_post = ModelTurnTracker()
tr_post.record_turn("claude-haiku-4-5", inp=100, out=20)
tr_post.record_command("git push origin main")
tr_post.record_turn("claude-opus-4-6", inp=500, out=80)
mt_post = tr_post.to_meta()
se_post = detect_side_effects(commands=tr_post.command_events(), model_tier=mt_post["model_tier"], model_transitions=mt_post["model_transitions"])
assert se_post["checked_by_stronger_tier"] is False and se_post["side_effects"][0]["tier"] == "fast" and se_post["side_effects"][0]["turn"] == 1, se_post

# Case 2: opus at turn 1, downgrades to haiku at turn 2, haiku runs git push at turn 2 -> unchecked (False)
tr_dg = ModelTurnTracker()
tr_dg.record_turn("claude-opus-4-6", inp=500, out=80)
tr_dg.record_turn("claude-haiku-4-5", inp=100, out=20)
tr_dg.record_command("git push origin main")
mt_dg = tr_dg.to_meta()
se_dg = detect_side_effects(commands=tr_dg.command_events(), model_tier=mt_dg["model_tier"], model_transitions=mt_dg["model_transitions"])
assert se_dg["checked_by_stronger_tier"] is False and se_dg["side_effects"][0]["tier"] == "fast" and se_dg["side_effects"][0]["turn"] == 2, se_dg

# Case 3: haiku at turn 1, escalates to opus at turn 2, opus runs git push at turn 2 -> checked (True)
tr_esc = ModelTurnTracker()
tr_esc.record_turn("claude-haiku-4-5", inp=100, out=20)
tr_esc.record_turn("claude-opus-4-6", inp=500, out=80)
tr_esc.record_command("git push origin main")
mt_esc = tr_esc.to_meta()
se_esc = detect_side_effects(commands=tr_esc.command_events(), model_tier=mt_esc["model_tier"], model_transitions=mt_esc["model_transitions"])
assert se_esc["checked_by_stronger_tier"] is True and se_esc["side_effects"][0]["tier"] == "frontier" and se_esc["side_effects"][0]["turn"] == 2, se_esc
PYEOF
then
	ok "task shapes, ModelTurnTracker, tier overrides, and side-effect detection"
else
	no "task shapes, ModelTurnTracker, tier overrides, and side-effect detection"
fi

# 2. All 6 extractors emit META_SCHEMA_VERSION == 12 and full routing metadata while staying backward-compatible.
if python3 -B - "${LIB}" "${WORK}" <<'PYEOF'
import json
import os
import sqlite3
import sys

sys.path.insert(0, sys.argv[1])
work = sys.argv[2]

import debrief_extract_agy as ex_agy
import debrief_extract_claude as ex_claude
import debrief_extract_codex as ex_codex
import debrief_extract_muse as ex_muse
import debrief_extract_opencode as ex_oc
import debrief_extract_pi as ex_pi

REQUIRED = {
    "tokens_by_model", "primary_model", "model_tier", "model_transitions",
    "task_shape", "has_side_effects", "side_effects", "checked_by_stronger_tier",
    "interjection_reasons_by_skill",
}

# Claude: fast -> frontier escalation after error + git push
cl_p = os.path.join(work, "claude-s1.jsonl")
with open(cl_p, "w", encoding="utf-8") as fh:
    for rec in [
        {"type": "user", "timestamp": "2026-11-28T10:00:00Z", "message": {"content": "Fix bug and push"}},
        {"type": "assistant", "timestamp": "2026-11-28T10:00:05Z", "message": {
            "id": "m1", "model": "claude-haiku-4-5",
            "usage": {"input_tokens": 100, "cache_read_input_tokens": 200, "cache_creation_input_tokens": 50, "output_tokens": 40},
            "content": [{"type": "tool_use", "id": "t1", "name": "Bash", "input": {"command": "pytest"}}],
        }},
        {"type": "user", "timestamp": "2026-11-28T10:00:10Z", "message": {
            "content": [{"type": "tool_result", "tool_use_id": "t1", "is_error": True, "content": "exit status 1"}],
        }},
        {"type": "assistant", "timestamp": "2026-11-28T10:00:20Z", "message": {
            "id": "m2", "model": "claude-opus-4-6",
            "usage": {"input_tokens": 500, "cache_read_input_tokens": 1000, "cache_creation_input_tokens": 0, "output_tokens": 120},
            "content": [{"type": "tool_use", "id": "t2", "name": "Bash", "input": {"command": "git push origin main"}}],
        }},
    ]:
        fh.write(json.dumps(rec) + "\n")
cl_m, _ = ex_claude.extract_session(cl_p, mtime=1000.0)
assert cl_m["meta_version"] == 12 and REQUIRED <= set(cl_m), cl_m
assert cl_m["task_shape"] == "debugging" and cl_m["has_side_effects"] is True, cl_m
assert cl_m["primary_model"] == "claude-opus-4-6" and cl_m["model_tier"] == "frontier", cl_m
assert cl_m["checked_by_stronger_tier"] is True, cl_m
assert len(cl_m["model_transitions"]) == 1 and cl_m["model_transitions"][0]["direction"] == "up"
assert cl_m["model_transitions"][0]["preceding_errors"] == 1
assert cl_m["tokens_in"] == 1850 and cl_m["tokens_out"] == 160

# Claude extractor: haiku pushes at turn 1, then switches to opus at turn 2 -> MUST stay unchecked (False)
cl_post_p = os.path.join(work, "claude-haiku-push-then-opus.jsonl")
with open(cl_post_p, "w", encoding="utf-8") as fh:
    for rec in [
        {"type": "user", "timestamp": "2026-11-28T10:00:00Z", "message": {"content": "Push then summarize"}},
        {"type": "assistant", "timestamp": "2026-11-28T10:00:05Z", "message": {
            "id": "m1", "model": "claude-haiku-4-5",
            "usage": {"input_tokens": 100, "output_tokens": 20},
            "content": [{"type": "tool_use", "id": "t1", "name": "Bash", "input": {"command": "git push origin main"}}],
        }},
        {"type": "assistant", "timestamp": "2026-11-28T10:00:10Z", "message": {
            "id": "m2", "model": "claude-opus-4-6",
            "usage": {"input_tokens": 600, "output_tokens": 100},
            "content": [{"type": "text", "text": "Summarized."}],
        }},
    ]:
        fh.write(json.dumps(rec) + "\n")
cl_post_m, _ = ex_claude.extract_session(cl_post_p, mtime=1000.0)
assert cl_post_m["checked_by_stronger_tier"] is False, cl_post_m
assert cl_post_m["side_effects"][0]["tier"] == "fast" and cl_post_m["side_effects"][0]["turn"] == 1, cl_post_m["side_effects"]

# Claude extractor: opus at turn 1, downgrades to haiku at turn 2, haiku pushes -> MUST stay unchecked (False) & caught by scorecard
cl_dg_p = os.path.join(work, "claude-opus-then-haiku-push.jsonl")
with open(cl_dg_p, "w", encoding="utf-8") as fh:
    for rec in [
        {"type": "user", "timestamp": "2026-11-28T10:00:00Z", "message": {"content": "Plan then push"}},
        {"type": "assistant", "timestamp": "2026-11-28T10:00:05Z", "message": {
            "id": "m1", "model": "claude-opus-4-6",
            "usage": {"input_tokens": 600, "output_tokens": 100},
            "content": [{"type": "text", "text": "Plan ready."}],
        }},
        {"type": "assistant", "timestamp": "2026-11-28T10:00:10Z", "message": {
            "id": "m2", "model": "claude-haiku-4-5",
            "usage": {"input_tokens": 100, "output_tokens": 20},
            "content": [{"type": "tool_use", "id": "t2", "name": "Bash", "input": {"command": "git push origin main"}}],
        }},
    ]:
        fh.write(json.dumps(rec) + "\n")
cl_dg_m, _ = ex_claude.extract_session(cl_dg_p, mtime=1000.0)
assert cl_dg_m["checked_by_stronger_tier"] is False, cl_dg_m
assert cl_dg_m["side_effects"][0]["tier"] == "fast" and cl_dg_m["side_effects"][0]["turn"] == 2, cl_dg_m["side_effects"]
from debrief_routing import compute_routing_scorecard
sc_edge = compute_routing_scorecard({
    "claude__post": cl_post_m,
    "claude__dg": cl_dg_m,
    "claude__checked": cl_m,
})
unck_ids = {u["session_id"] for u in sc_edge["unchecked_side_effects"]}
assert unck_ids == {cl_post_m["id"], cl_dg_m["id"]}, sc_edge["unchecked_side_effects"]
assert all(u["model"] == "claude-haiku-4-5" and u["model_tier"] == "fast" for u in sc_edge["unchecked_side_effects"]), sc_edge["unchecked_side_effects"]

# Codex: fast model runs unchecked rm -rf
cx_p = os.path.join(work, "rollout-2026-11-28-11111111-2222-3333-4444-555555555555.jsonl")
with open(cx_p, "w", encoding="utf-8") as fh:
    for rec in [
        {"type": "session_meta", "timestamp": "2026-11-28T10:00:00Z", "payload": {"id": "cx-1", "cwd": "/repo/app"}},
        {"type": "turn_context", "timestamp": "2026-11-28T10:00:01Z", "payload": {"model": "gpt-5-mini"}},
        {"type": "response_item", "timestamp": "2026-11-28T10:00:02Z", "payload": {"type": "message", "role": "user", "content": "Clean build dir"}},
        {"type": "response_item", "timestamp": "2026-11-28T10:00:03Z", "payload": {"type": "function_call", "call_id": "c1", "name": "exec_command", "arguments": json.dumps({"cmd": "rm -rf ./build"})}},
        {"type": "token_usage_record", "timestamp": "2026-11-28T10:00:04Z", "payload": {"usage": {"input_tokens": 400, "output_tokens": 80, "cached_input_tokens": 100}}},
    ]:
        fh.write(json.dumps(rec) + "\n")
cx_m, _ = ex_codex.extract_session(cx_p, mtime=1000.0)
assert cx_m["meta_version"] == 12 and REQUIRED <= set(cx_m), cx_m
assert cx_m["primary_model"] == "gpt-5-mini" and cx_m["model_tier"] == "fast"
assert cx_m["task_shape"] == "irreversible_side_effect" and cx_m["has_side_effects"] is True and cx_m["checked_by_stronger_tier"] is False
assert cx_m["tokens_by_model"]["gpt-5-mini"]["input"] == 400

# Codex JSON-encoded multi-file apply_patch splits escaped newlines accurately -> multi_file_impl
cx_patch = os.path.join(work, "rollout-2026-11-28-22222222-2222-3333-4444-555555555555.jsonl")
with open(cx_patch, "w", encoding="utf-8") as fh:
    for rec in [
        {"type": "session_meta", "timestamp": "2026-11-28T10:00:00Z", "payload": {"id": "cx-patch", "cwd": "/repo/app"}},
        {"type": "turn_context", "timestamp": "2026-11-28T10:00:01Z", "payload": {"model": "gpt-5.2-codex"}},
        {"type": "response_item", "timestamp": "2026-11-28T10:00:02Z", "payload": {"type": "message", "role": "user", "content": "Update two files"}},
        {"type": "response_item", "timestamp": "2026-11-28T10:00:03Z", "payload": {"type": "custom_tool_call", "call_id": "p1", "name": "apply_patch", "input": json.dumps({"patch": "*** Begin Patch\n*** Update File: a.py\n@@\n-x\n+y\n*** Add File: b.py\n+z\n*** End Patch"})}},
    ]:
        fh.write(json.dumps(rec) + "\n")
cx_pm, _ = ex_codex.extract_session(cx_patch, mtime=1000.0)
assert cx_pm["task_shape"] == "multi_file_impl", cx_pm

# OpenCode v2 + v1 (multi-model error attribution + row-token fallback for empty and already-tracked)
oc_db = os.path.join(work, "opencode.db")
con = sqlite3.connect(oc_db)
con.execute("CREATE TABLE session_v2 (id TEXT, parent_id TEXT, directory TEXT, model TEXT, time_created INTEGER, time_updated INTEGER, tokens_input INTEGER, tokens_output INTEGER, tokens_cache_read INTEGER, tokens_cache_write INTEGER)")
con.execute("CREATE TABLE session_message (session_id TEXT, seq INTEGER, type TEXT, time_created INTEGER, data TEXT)")
con.execute("CREATE TABLE session (id TEXT, parent_id TEXT, directory TEXT, model TEXT, time_created INTEGER, time_updated INTEGER, tokens_input INTEGER, tokens_output INTEGER, tokens_cache_read INTEGER, tokens_cache_write INTEGER)")
con.execute("CREATE TABLE message (id TEXT, session_id TEXT, time_created INTEGER, data TEXT)")
con.execute("CREATE TABLE part (message_id TEXT, session_id TEXT, time_created INTEGER, data TEXT)")
con.execute("INSERT INTO session_v2 VALUES ('oc-1', NULL, '/repo/app', 'claude-sonnet-4-6', 1764320000000, 1764320060000, 0, 0, 0, 0)")
con.execute("INSERT INTO session_message VALUES ('oc-1', 1, 'user', 1764320001000, ?)", (json.dumps({"text": "Add widgets A and B"}),))
con.execute("INSERT INTO session_message VALUES ('oc-1', 2, 'assistant', 1764320005000, ?)", (json.dumps({
    "model": "claude-sonnet-4-6",
    "tokens": {"input": 300, "output": 90, "cache": {"read": 100, "write": 20}},
    "content": [
        {"type": "tool", "name": "edit_file", "state": {"status": "completed", "input": {"filePath": "/repo/app/a.ts"}}},
        {"type": "tool", "name": "edit_file", "state": {"status": "completed", "input": {"filePath": "/repo/app/b.ts"}}},
    ],
}),))
# v1a: multi-model switch with tool error on msg1 (haiku) AND tool error on msg2 (opus) -> preceding_errors must be 1 (not 2!)
con.execute("INSERT INTO session VALUES ('oc-v1a', NULL, '/repo/app', 'claude-haiku-4-5', 1764320000000, 1764320060000, 0, 0, 0, 0)")
con.execute("INSERT INTO message VALUES ('m1', 'oc-v1a', 1764320001000, ?)", (json.dumps({"role": "assistant", "modelID": "claude-haiku-4-5"}),))
con.execute("INSERT INTO message VALUES ('m2', 'oc-v1a', 1764320005000, ?)", (json.dumps({"role": "assistant", "modelID": "claude-opus-4-6"}),))
con.execute("INSERT INTO part VALUES ('m1', 'oc-v1a', 1764320002000, ?)", (json.dumps({"type": "tool", "tool": "bash", "state": {"status": "error", "error": "exit 1", "input": {"command": "pytest"}}}),))
con.execute("INSERT INTO part VALUES ('m1', 'oc-v1a', 1764320003000, ?)", (json.dumps({"type": "step-finish", "tokens": {"input": 100, "output": 20, "cache": {"read": 0, "write": 0}}}),))
con.execute("INSERT INTO part VALUES ('m2', 'oc-v1a', 1764320006000, ?)", (json.dumps({"type": "tool", "tool": "bash", "state": {"status": "error", "error": "exit 2", "input": {"command": "pytest"}}}),))
con.execute("INSERT INTO part VALUES ('m2', 'oc-v1a', 1764320007000, ?)", (json.dumps({"type": "step-finish", "tokens": {"input": 500, "output": 80, "cache": {"read": 0, "write": 0}}}),))
# v1b: row-token fallback with empty tracker (no messages/parts)
con.execute("INSERT INTO session VALUES ('oc-v1b', NULL, '/repo/app', 'claude-haiku-4-5', 1764320000000, 1764320060000, 700, 150, 100, 0)")
# v1c: row-token fallback with already-tracked model (assistant message on opus, no step-finish tokens, fallback row model is haiku)
con.execute("INSERT INTO session VALUES ('oc-v1c', NULL, '/repo/app', 'claude-haiku-4-5', 1764320000000, 1764320060000, 900, 200, 0, 0)")
con.execute("INSERT INTO message VALUES ('mc1', 'oc-v1c', 1764320001000, ?)", (json.dumps({"role": "assistant", "modelID": "claude-opus-4-6"}),))
con.execute("INSERT INTO part VALUES ('mc1', 'oc-v1c', 1764320002000, ?)", (json.dumps({"type": "text", "text": "done"}),))
con.commit()
con.close()
oc_m, _ = ex_oc.extract_session(f"{oc_db}#v2:oc-1", mtime=1000.0)
assert oc_m["meta_version"] == 12 and REQUIRED <= set(oc_m), oc_m
assert oc_m["primary_model"] == "claude-sonnet-4-6" and oc_m["model_tier"] == "standard"
assert oc_m["task_shape"] == "multi_file_impl"
oc_v1a, _ = ex_oc.extract_session(f"{oc_db}#v1:oc-v1a", mtime=1000.0)
assert len(oc_v1a["model_transitions"]) == 1 and oc_v1a["model_transitions"][0]["preceding_errors"] == 1, oc_v1a["model_transitions"]
assert oc_v1a["model_transitions"][0]["from"] == "claude-haiku-4-5" and oc_v1a["model_transitions"][0]["to"] == "claude-opus-4-6"
oc_v1b, _ = ex_oc.extract_session(f"{oc_db}#v1:oc-v1b", mtime=1000.0)
assert oc_v1b["primary_model"] == "claude-haiku-4-5" and oc_v1b["tokens_by_model"]["claude-haiku-4-5"]["turns"] == 1 and oc_v1b["tokens_by_model"]["claude-haiku-4-5"]["input"] == 800, oc_v1b
oc_v1c, _ = ex_oc.extract_session(f"{oc_db}#v1:oc-v1c", mtime=1000.0)
assert oc_v1c["primary_model"] == "claude-opus-4-6" and oc_v1c["model_transitions"] == [] and oc_v1c["tokens_by_model"]["claude-opus-4-6"]["input"] == 900, oc_v1c

# Antigravity (agy): frontier model on read-only lookup
agy_p = os.path.join(work, "agy-c1", ".system_generated", "logs", "transcript.jsonl")
os.makedirs(os.path.dirname(agy_p), exist_ok=True)
with open(agy_p, "w", encoding="utf-8") as fh:
    for rec in [
        {"type": "USER_INPUT", "created_at": "2026-11-28T10:00:00Z", "text": "Where is config loaded?"},
        {"type": "PLANNER_RESPONSE", "created_at": "2026-11-28T10:00:05Z", "model": "gemini-2.5-pro", "input_tokens": 500, "output_tokens": 100, "cache_read_tokens": 200,
         "tool_calls": [{"name": "read_file", "args": {"Path": '"/repo/config.py"'}}]},
    ]:
        fh.write(json.dumps(rec) + "\n")
agy_m, _ = ex_agy.extract_session(agy_p, mtime=1000.0)
assert agy_m["meta_version"] == 12 and REQUIRED <= set(agy_m), agy_m
assert agy_m["primary_model"] == "gemini-2.5-pro" and agy_m["model_tier"] == "frontier"
assert agy_m["task_shape"] == "lookup_read_only"

# Muse: conversation_only on standard model
muse_p = os.path.join(work, "muse-s1", "session.jsonl")
os.makedirs(os.path.dirname(muse_p), exist_ok=True)
with open(muse_p, "w", encoding="utf-8") as fh:
    for rec in [
        {"recorded_at": "2026-11-28T10:00:00Z", "stream": {"id": "m-1"}, "payload_type": "run.model.configured", "payload": {"record": {"model_id": "claude-sonnet-4-6"}}},
        {"recorded_at": "2026-11-28T10:00:01Z", "stream": {"id": "m-1"}, "payload_type": "runtime.user_intent.accepted", "payload": {"record": {"text": "Explain CAP theorem"}}},
        {"recorded_at": "2026-11-28T10:00:05Z", "stream": {"id": "m-1"}, "payload_type": "runtime.session", "payload": {"event": {"kind": "model_completed", "usage": {"input_tokens": 200, "output_tokens": 150, "cache_read_tokens": 0, "cache_write_tokens": 0}}}},
    ]:
        fh.write(json.dumps(rec) + "\n")
muse_m, muse_d = ex_muse.extract_session(muse_p, mtime=1000.0)
assert muse_m["meta_version"] == 12 and REQUIRED <= set(muse_m), muse_m
assert muse_m["primary_model"] == "claude-sonnet-4-6" and muse_m["model_tier"] == "standard"
assert muse_m["task_shape"] == "conversation_only"
assert muse_d["user_prompts"] == ["Explain CAP theorem"], muse_d["user_prompts"]

# Muse planning_or_review classified from runtime.user_intent.accepted prompt (no model_user_messages)
muse_plan = os.path.join(work, "muse-s2", "session.jsonl")
os.makedirs(os.path.dirname(muse_plan), exist_ok=True)
with open(muse_plan, "w", encoding="utf-8") as fh:
    for rec in [
        {"recorded_at": "2026-11-28T10:00:00Z", "stream": {"id": "m-2"}, "payload_type": "run.model.configured", "payload": {"record": {"model_id": "claude-opus-4-6"}}},
        {"recorded_at": "2026-11-28T10:00:01Z", "stream": {"id": "m-2"}, "payload_type": "runtime.user_intent.accepted", "payload": {"record": {"text": "Review the architecture and design tradeoffs"}}},
        {"recorded_at": "2026-11-28T10:00:02Z", "stream": {"id": "m-2"}, "payload_type": "tool_batch.effect.started", "payload": {"record": {"call_id": "c1", "tool_name": "read_file"}}},
        {"recorded_at": "2026-11-28T10:00:03Z", "stream": {"id": "m-2"}, "payload_type": "tool_batch.effect.terminal", "payload": {"record": {"call_id": "c1", "outcome": {"kind": "completed"}}}},
    ]:
        fh.write(json.dumps(rec) + "\n")
muse_pm, _ = ex_muse.extract_session(muse_plan, mtime=1000.0)
assert muse_pm["task_shape"] == "planning_or_review", muse_pm

# Pi: fast -> standard model switch + single edit
pi_p = os.path.join(work, "2026-11-28T10:00:00Z_pi-s1.jsonl")
with open(pi_p, "w", encoding="utf-8") as fh:
    for rec in [
        {"type": "session", "id": "pi-s1", "cwd": "/repo/pi", "timestamp": "2026-11-28T10:00:00Z"},
        {"type": "model_change", "provider": "anthropic", "modelId": "claude-haiku-4-5", "timestamp": "2026-11-28T10:00:01Z"},
        {"type": "message", "timestamp": "2026-11-28T10:00:02Z", "message": {"role": "user", "content": "Update README"}},
        {"type": "message", "timestamp": "2026-11-28T10:00:03Z", "message": {"role": "assistant", "usage": {"input": 100, "output": 30, "cacheRead": 0, "cacheWrite": 0}, "content": [{"type": "toolCall", "id": "tc1", "name": "edit", "arguments": {"path": "/repo/pi/README.md"}}]}},
        {"type": "model_change", "provider": "anthropic", "modelId": "claude-sonnet-4-6", "timestamp": "2026-11-28T10:00:04Z"},
        {"type": "message", "timestamp": "2026-11-28T10:00:05Z", "message": {"role": "assistant", "usage": {"input": 200, "output": 60, "cacheRead": 0, "cacheWrite": 0}, "content": [{"type": "text", "text": "Done."}]}},
    ]:
        fh.write(json.dumps(rec) + "\n")
pi_m, _ = ex_pi.extract_session(pi_p, mtime=1000.0)
assert pi_m["meta_version"] == 12 and REQUIRED <= set(pi_m), pi_m
assert pi_m["model"] == "anthropic/claude-sonnet-4-6"
assert pi_m["task_shape"] == "small_edit_or_format"
assert len(pi_m["model_transitions"]) == 1 and pi_m["model_transitions"][0]["direction"] == "up"

# Claude <synthetic> filtering in session_models + nested workflow subagent & isSidechain parent linkage
cl_proj = os.path.join(work, "claude-nested", "proj-wf")
cl_parent_id = "11111111-2222-3333-4444-555555555555"
cl_parent_p = os.path.join(cl_proj, f"{cl_parent_id}.jsonl")
cl_wf_sub_p = os.path.join(cl_proj, cl_parent_id, "subagents", "workflows", "wf_123", "agent-abc.jsonl")
cl_side_p = os.path.join(cl_proj, "sidechain-only.jsonl")
cl_top_other_p = os.path.join(cl_proj, "renamed-top.jsonl")
os.makedirs(os.path.dirname(cl_wf_sub_p), exist_ok=True)
with open(cl_parent_p, "w", encoding="utf-8") as fh:
    for rec in [
        {"type": "user", "timestamp": "2026-11-28T10:00:00Z", "sessionId": cl_parent_id, "message": {"content": "Coordinate workflow"}},
        {"type": "assistant", "timestamp": "2026-11-28T10:00:02Z", "sessionId": cl_parent_id, "message": {
            "id": "p-syn", "model": "<synthetic>", "usage": {"input_tokens": 0, "output_tokens": 0},
            "content": [{"type": "text", "text": "synthetic placeholder"}],
        }},
        {"type": "assistant", "timestamp": "2026-11-28T10:00:05Z", "sessionId": cl_parent_id, "message": {
            "id": "p-m1", "model": "claude-opus-4-6", "usage": {"input_tokens": 400, "output_tokens": 80},
            "content": [{"type": "tool_use", "id": "a1", "name": "Agent", "input": {"subagent_type": "deployer", "description": "Push branch"}}],
        }},
    ]:
        fh.write(json.dumps(rec) + "\n")
with open(cl_wf_sub_p, "w", encoding="utf-8") as fh:
    for rec in [
        {"type": "assistant", "timestamp": "2026-11-28T10:00:10Z", "message": {
            "id": "w-m1", "model": "claude-haiku-4-5", "usage": {"input_tokens": 120, "output_tokens": 30},
            "content": [{"type": "tool_use", "id": "b1", "name": "Bash", "input": {"command": "git push origin feat/wf"}}],
        }},
    ]:
        fh.write(json.dumps(rec) + "\n")
with open(cl_side_p, "w", encoding="utf-8") as fh:
    for rec in [
        {"type": "assistant", "timestamp": "2026-11-28T10:00:12Z", "isSidechain": True, "sessionId": cl_parent_id, "message": {
            "id": "s-m1", "model": "claude-haiku-4-5", "usage": {"input_tokens": 100, "output_tokens": 20},
            "content": [{"type": "tool_use", "id": "b2", "name": "Bash", "input": {"command": "gh pr merge 7 --squash"}}],
        }},
    ]:
        fh.write(json.dumps(rec) + "\n")
with open(cl_top_other_p, "w", encoding="utf-8") as fh:
    for rec in [
        {"type": "assistant", "timestamp": "2026-11-28T10:00:15Z", "isSidechain": False, "sessionId": cl_parent_id, "message": {
            "id": "t-m1", "model": "<synthetic>", "usage": {"input_tokens": 0, "output_tokens": 0},
            "content": [{"type": "text", "text": "only synthetic"}],
        }},
    ]:
        fh.write(json.dumps(rec) + "\n")

cl_par_m, _ = ex_claude.extract_session(cl_parent_p, mtime=1000.0)
cl_wf_m, _ = ex_claude.extract_session(cl_wf_sub_p, mtime=1000.0)
cl_side_m, _ = ex_claude.extract_session(cl_side_p, mtime=1000.0)
cl_top_m, _ = ex_claude.extract_session(cl_top_other_p, mtime=1000.0)

assert "<synthetic>" not in cl_par_m["session_models"], cl_par_m["session_models"]
assert cl_par_m["session_models"] == {"claude-opus-4-6": 1}, cl_par_m["session_models"]
assert cl_wf_m["parent_session"] == cl_parent_id, cl_wf_m
assert cl_wf_m["project"] == "proj-wf", cl_wf_m["project"]
assert cl_side_m["parent_session"] == cl_parent_id, cl_side_m
assert cl_top_m["parent_session"] is None, cl_top_m
assert cl_top_m["session_models"] == {}, cl_top_m["session_models"]

sc_nested = compute_routing_scorecard({
    f"claude__{cl_parent_id}": cl_par_m,
    "claude__agent-abc": cl_wf_m,
    "claude__sidechain-only": cl_side_m,
    "claude__renamed-top": cl_top_m,
    # Stale meta with <synthetic> in session_models / primary_model must never emit <synthetic> row
    "claude__stale-syn": {
        "id": "stale-syn", "harness": "claude",
        "primary_model": "<synthetic>", "session_models": {"<synthetic>": 4, "<placeholder>": 2},
        "model": "<synthetic>", "task_shape": "conversation_only",
        "tokens_in": 0, "tokens_out": 0, "tool_calls": 0, "errors": {},
    },
})
assert sc_nested["unchecked_side_effects_count"] == 0, sc_nested["unchecked_side_effects"]
assert all(not r["model"].startswith("<") for r in sc_nested["by_shape_model"]), sc_nested["by_shape_model"]
assert all(not r["model"].startswith("<") for r in sc_nested["by_role_model"]), sc_nested["by_role_model"]
PYEOF
then
	ok "all 6 extractors emit meta_version 12, routing metadata, synthetic filtering, and nested Claude subagents"
else
	no "all 6 extractors emit meta_version 12, routing metadata, synthetic filtering, and nested Claude subagents"
fi

# 3. compute_routing_scorecard: ESCALATE, DOWNGRADE, ADD_CHECK, n<3 guards, topology check, within-harness isolation.
if python3 -B - "${LIB}" <<'PYEOF'
import sys

sys.path.insert(0, sys.argv[1])
from debrief_routing import compute_routing_scorecard, render_model_routing_card

metas = {}
facets = {}

# A. Claude frontier on lookup_read_only (n=5 >= MIN_ROUTING_FACETS, clean -> DOWNGRADE within claude)
for i in range(5):
    k = f"claude__cl-ro-{i}"
    metas[k] = {
        "id": f"cl-ro-{i}", "harness": "claude",
        "primary_model": "claude-opus-4-6", "model_tier": "frontier",
        "task_shape": "lookup_read_only", "tokens_in": 2000, "tokens_out": 200,
        "tool_calls": 4, "tools": {"Read": 4}, "errors": {},
        "model_transitions": [], "side_effects": [], "checked_by_stronger_tier": False,
    }
    facets[k] = {"outcome": "fully_achieved"}

# B. Codex fast on debugging (n=3, high errors + low success -> ESCALATE within codex)
for i in range(3):
    k = f"codex__cx-dbg-{i}"
    metas[k] = {
        "id": f"cx-dbg-{i}", "harness": "codex",
        "primary_model": "gpt-5-mini", "model_tier": "fast",
        "task_shape": "debugging", "tokens_in": 1500, "tokens_out": 300,
        "tool_calls": 6, "tools": {"exec_command": 6}, "errors": {"exec_command": 3},
        "model_transitions": [{"from": "gpt-5-mini", "to": "gpt-5.2-codex", "from_tier": "fast", "to_tier": "frontier", "direction": "up", "turn": 3, "preceding_errors": 3}] if i == 0 else [],
        "side_effects": [], "checked_by_stronger_tier": False,
    }
    facets[k] = {"outcome": "not_achieved"}

# C. Low-sample negative guards (n=2 < 3): MUST NOT emit ESCALATE or DOWNGRADE
for i in range(2):
    k = f"agy__agy-low-esc-{i}"
    metas[k] = {
        "id": f"agy-low-esc-{i}", "harness": "agy",
        "primary_model": "gemini-2.5-flash", "model_tier": "fast",
        "task_shape": "multi_file_impl", "tokens_in": 1000, "tokens_out": 100,
        "tool_calls": 4, "tools": {"edit_file": 4}, "errors": {"edit_file": 3},
        "model_transitions": [], "side_effects": [], "checked_by_stronger_tier": False,
    }
    facets[k] = {"outcome": "not_achieved"}

    k2 = f"agy__agy-low-down-{i}"
    metas[k2] = {
        "id": f"agy-low-down-{i}", "harness": "agy",
        "primary_model": "gemini-2.5-pro", "model_tier": "frontier",
        "task_shape": "conversation_only", "tokens_in": 800, "tokens_out": 100,
        "tool_calls": 0, "tools": {}, "errors": {},
        "model_transitions": [], "side_effects": [], "checked_by_stronger_tier": False,
    }
    facets[k2] = {"outcome": "fully_achieved"}

# D. Unchecked fast-tier irreversible side effects (n=2 >= 1 -> ADD_CHECK P1 with quantified counts & sample sessions)
metas["muse__demo-route-001"] = {
    "id": "demo-route-001", "harness": "muse",
    "primary_model": "muse-ember-1.0", "model_tier": "fast",
    "task_shape": "irreversible_side_effect", "tokens_in": 900, "tokens_out": 100,
    "tool_calls": 2, "tools": {"bash": 2}, "errors": {},
    "model_transitions": [],
    "side_effects": [
        {"kind": "git_push", "command": "git push", "tier": "fast"},
        {"kind": "gh_pr_merge", "command": "gh pr merge", "tier": "fast"},
    ],
    "checked_by_stronger_tier": False,
}
metas["muse__demo-route-002"] = {
    "id": "demo-route-002", "harness": "muse",
    "primary_model": "muse-ember-1.0", "model_tier": "fast",
    "task_shape": "irreversible_side_effect", "tokens_in": 850, "tokens_out": 90,
    "tool_calls": 2, "tools": {"bash": 2}, "errors": {},
    "model_transitions": [],
    "side_effects": [{"kind": "git_push", "command": "git push", "tier": "fast"}],
    "checked_by_stronger_tier": False,
}

# E. Fast-tier child checked by frontier parent (topology check -> NOT unchecked!)
metas["muse__m-parent"] = {
    "id": "m-parent", "harness": "muse",
    "primary_model": "claude-opus-4-6", "model_tier": "frontier",
    "task_shape": "planning_or_review", "first_epoch": 1000, "last_epoch": 1300,
    "tokens_in": 3000, "tokens_out": 400,
    "tool_calls": 2, "tools": {"read_file": 2}, "errors": {},
    "child_sessions": ["m-child"], "subagent_roles": {"deployer": 1},
    "model_transitions": [], "side_effects": [], "checked_by_stronger_tier": False,
}
metas["muse__m-child"] = {
    "id": "m-child", "harness": "muse",
    "parent_session": "m-parent",
    "primary_model": "claude-haiku-4-5", "model_tier": "fast",
    "task_shape": "irreversible_side_effect", "first_epoch": 1100, "last_epoch": 1200,
    "tokens_in": 600, "tokens_out": 80,
    "tool_calls": 1, "tools": {"bash": 1}, "errors": {},
    "model_transitions": [], "side_effects": [{"kind": "helm_deploy", "command": "helm upgrade"}],
    "checked_by_stronger_tier": False,
}

rev_esc = {"per_session": {"codex__cx-dbg-1": {"prs": 1, "real_escape_prs": 1, "real_p1": 1, "real_p2": 0}}}
sc = compute_routing_scorecard(metas, facets, rev_esc, {"muse__m-child"})

assert sc["sessions_analyzed"] == len(metas), sc["sessions_analyzed"]
assert sc["unchecked_side_effects_count"] == 2, sc["unchecked_side_effects"]
assert {u["session_id"] for u in sc["unchecked_side_effects"]} == {"demo-route-001", "demo-route-002"}
assert sc["overrouted_frontier_pct"] == 100.0, sc["overrouted_frontier_pct"]
assert sc["escalations"]["up_count"] == 1 and sc["escalations"]["sessions_with_escalation"] == 1

recs = sc["recommendations"]
actions = {(r["action"], r["harness"], r["task_shape"]) for r in recs}
assert ("ADD_CHECK", "muse", "irreversible_side_effect") in actions, recs
assert ("ESCALATE", "codex", "debugging") in actions, recs
assert ("DOWNGRADE", "claude", "lookup_read_only") in actions, recs

# Quantified ADD_CHECK assertions: action_counts, sample_sessions (<=16 chars, distinct, sorted), reason & rendered HTML
add_check = next(r for r in recs if r["action"] == "ADD_CHECK")
assert add_check["action_counts"] == {"git push": 2, "gh pr merge": 1}, add_check
assert add_check["sample_sessions"] == ["demo-route-001", "demo-route-002"], add_check
assert all(len(s) <= 16 for s in add_check["sample_sessions"]), add_check["sample_sessions"]
assert "git push ×2" in add_check["reason"] and "gh pr merge ×1" in add_check["reason"], add_check["reason"]
assert "sessions: demo-route-001, demo-route-002" in add_check["reason"], add_check["reason"]
card_html = render_model_routing_card({"model_routing": sc})
assert "git push ×2" in card_html and "demo-route-001, demo-route-002" in card_html, card_html

# Long session IDs truncate to 16 chars and cap at 3 deterministic sorted samples
sc_long = compute_routing_scorecard({
    f"claude__agent-long-{i:02d}-abcdefghij": {
        "id": f"agent-long-{i:02d}-abcdefghij", "harness": "claude",
        "primary_model": "claude-haiku-4-5", "model_tier": "fast",
        "task_shape": "irreversible_side_effect", "tokens_in": 100, "tokens_out": 20,
        "tool_calls": 1, "errors": {}, "side_effects": [{"kind": "git_push", "command": "git push", "tier": "fast"}],
        "checked_by_stronger_tier": False,
    }
    for i in range(4)
})
long_rec = next(r for r in sc_long["recommendations"] if r["action"] == "ADD_CHECK")
assert long_rec["sample_sessions"] == ["agent-long-00-ab", "agent-long-01-ab", "agent-long-02-ab"], long_rec
assert all(len(s) <= 16 for s in long_rec["sample_sessions"]), long_rec
# Low-sample negative guards (n=2 agy buckets) must NOT emit recommendations
assert not any(r["harness"] == "agy" for r in recs), recs
# Within-harness isolation: no recommendation suggests switching to another harness or foreign-harness models
for r in recs:
    txt = f"{r['reason']} {r['suggestion']}".lower()
    for other_h in ("claude", "codex", "agy", "muse", "opencode", "pi"):
        if other_h != r["harness"]:
            assert f"in {other_h}" not in txt and f"to {other_h}" not in txt and f"within {other_h}" not in txt, f"cross-harness leak in {r}"
    if r["harness"] == "claude":
        assert "gpt-5" not in txt and "gemini" not in txt, r
    if r["harness"] == "codex":
        assert "claude" not in txt and "gemini" not in txt, r
    if r["harness"] == "muse":
        assert "gpt-5" not in txt and "gemini" not in txt and "codex" not in txt, r

# Role breakdown distinguishes main vs deployer subagent
roles = {r["role"] for r in sc["by_role_model"]}
assert "main" in roles and "deployer" in roles, roles

# Empty aggregate returns "" for HTML card (backward compatibility)
assert render_model_routing_card({}) == ""
assert render_model_routing_card({"model_routing": {"sessions_analyzed": 0, "by_shape_model": []}}) == ""

# Direct XSS escaping assertion & resilience to non-dict entries in by_role_model
xss_card = render_model_routing_card({
    "model_routing": {
        "sessions_analyzed": 1,
        "by_shape_model": [{
            "task_shape": "debugging", "harness": "<script>alert(1)</script>",
            "model": "<img src=x onerror=alert(2)>", "model_tier": "fast",
            "sessions": 1, "avg_tokens": 100, "error_rate": 0.5,
            "escalations": 0, "review_escapes": 0, "success_rate": 50.0,
        }],
        "by_role_model": ["bad-entry", {
            "role": "<script>role()</script>", "harness": "claude",
            "model": "claude-haiku-4-5", "model_tier": "fast",
            "sessions": 1, "avg_tokens": 100, "tool_errors": 0, "escalations": 0,
        }],
        "escalations": {"escalation_rate_pct": 0.0, "sessions_with_escalation": 0, "up_count": 0, "down_count": 0, "pairs": []},
        "unchecked_side_effects": [], "unchecked_side_effects_count": 0,
        "overrouted_frontier_pct": 0.0,
        "recommendations": [{
            "action": "ADD_CHECK", "harness": "claude", "task_shape": "irreversible_side_effect",
            "model": "claude-haiku-4-5", "sessions": 1,
            "action_counts": {"<script>act()</script>": 1},
            "sample_sessions": ["<img src=x>"],
            "reason": "1 fast-tier session ran <script>bad()</script>",
            "suggestion": "Add check",
        }],
    }
})
assert "<script>alert(1)</script>" not in xss_card and "<script>role()</script>" not in xss_card, xss_card
assert "<script>bad()</script>" not in xss_card and "<script>act()</script>" not in xss_card, xss_card
assert "<img src=x>" not in xss_card and "&lt;script&gt;bad()&lt;/script&gt;" in xss_card, xss_card
assert "<img src=x onerror=alert(2)>" not in xss_card and "&lt;script&gt;alert(1)&lt;/script&gt;" in xss_card, xss_card
PYEOF
then
	ok "scorecard recommendations, n<3 guards, topology check, and within-harness isolation"
else
	no "scorecard recommendations, n<3 guards, topology check, and within-harness isolation"
fi

# 4. End-to-end pipeline: aggregate -> HTML (inside 02 Health below Session Health), agent brief, summary, and --compare-prev snapshot diff.
CACHE1="${WORK}/cache1"
CACHE2="${WORK}/cache2"
REPORTS="${WORK}/reports"
EMPTY_LOG="${WORK}/empty.jsonl"
SYN="${WORK}/syn.json"
mkdir -p "${CACHE1}/meta" "${CACHE1}/facets" "${CACHE2}/meta" "${CACHE2}/facets"
: >"${EMPTY_LOG}"
printf '{"at_a_glance":{"working":"ok"},"narrative_paragraphs":["ok"]}\n' >"${SYN}"

NOW="$(python3 -B -c 'import time; print(int(time.time()))')"
python3 -B - "${CACHE1}/meta" "${CACHE1}/facets" "${CACHE2}/meta" "${CACHE2}/facets" "${NOW}" <<'PYEOF'
import json
import os
import sys

m1, f1, m2, f2, now = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4], int(sys.argv[5])

def write_pair(md, fd, sid, harness, model, tier, shape, errs, trans, se, outcome):
    with open(os.path.join(md, f"{harness}__{sid}.json"), "w", encoding="utf-8") as fh:
        json.dump({
            "meta_version": 12, "id": sid, "harness": harness,
            "project": "/tmp/demo", "workspaces": ["/tmp/demo"],
            "first_ts": "2026-11-25T10:00:00Z", "last_ts": "2026-11-25T10:05:00Z",
            "first_epoch": now - 600, "last_epoch": now - 300, "source_mtime": now - 300,
            "prompts": 2, "tool_calls": 6,
            "tools": {"Read": 4, "Bash": 2},
            "errors": {"Bash": errs} if errs else {},
            "error_categories": {"Command Failed": errs} if errs else {},
            "tokens_in": 2000, "tokens_out": 300, "tokens_cache_read": 500, "tokens_cache_write": 0,
            "session_models": {model: 2},
            "tokens_by_model": {model: {"input": 2000, "output": 300, "cache_read": 500, "cache_write": 0, "turns": 2}},
            "primary_model": model, "model_tier": tier,
            "model_transitions": trans, "task_shape": shape,
            "side_effects": se, "checked_by_stronger_tier": False,
            "skill_loads": [],
        }, fh)
    with open(os.path.join(fd, f"{harness}__{sid}.json"), "w", encoding="utf-8") as fh:
        json.dump({
            "session_id": sid, "harness": harness, "source_mtime": now - 300,
            "underlying_goal": "Work", "goal_categories": {"bug_fix": 1},
            "outcome": outcome, "satisfaction": "satisfied",
            "friction_counts": {}, "friction_detail": "",
            "primary_success": "none", "session_type": "single_task", "brief_summary": "ok",
        }, fh)

# Window 1: high overrouted frontier (100%, n=5 facets), 1 unchecked fast side effect, 3 escalations -> ADD_CHECK + ESCALATE + DOWNGRADE
for i in range(5):
    write_pair(m1, f1, f"ro-{i}", "claude", "claude-opus-4-6", "frontier", "lookup_read_only", 0, [], [], "fully_achieved")
for i in range(3):
    write_pair(
        m1, f1, f"dbg-{i}", "codex", "gpt-5-mini", "fast", "debugging", 3,
        [{"from": "gpt-5-mini", "to": "gpt-5.2-codex", "from_tier": "fast", "to_tier": "frontier", "direction": "up", "turn": 2, "preceding_errors": 3}],
        [], "not_achieved",
    )
write_pair(m1, f1, "se-1", "claude", "claude-haiku-4-5", "fast", "irreversible_side_effect", 0, [], [{"kind": "git_push", "command": "git push"}], "fully_achieved")

# Window 2: routing improved (0% overrouted frontier, 0 unchecked side effects, 0% escalations)
for i in range(3):
    write_pair(m2, f2, f"ro2-{i}", "claude", "claude-haiku-4-5", "fast", "lookup_read_only", 0, [], [], "fully_achieved")
    write_pair(m2, f2, f"dbg2-{i}", "codex", "gpt-5.2-codex", "frontier", "debugging", 0, [], [], "fully_achieved")
PYEOF

AGG1="${WORK}/agg1.json"
AGG2="${WORK}/agg2.json"
HTML1="${WORK}/report1.html"
SNAP1="${WORK}/snap1.json"

bash "${DEBRIEF}" aggregate --cache-dir "${CACHE1}" --log "${EMPTY_LOG}" --out "${AGG1}" >/dev/null
SUM1="$(bash "${DEBRIEF}" render --aggregate "${AGG1}" --synthesis "${SYN}" --reports-dir "${REPORTS}" --out "${HTML1}" --snapshot-out "${SNAP1}")"
bash "${DEBRIEF}" aggregate --cache-dir "${CACHE2}" --log "${EMPTY_LOG}" --reports-dir "${REPORTS}" --compare-prev --out "${AGG2}" >/dev/null

if python3 -B - "${LIB}" "${AGG1}" "${AGG2}" "${HTML1}" "${SNAP1}" "${SUM1}" <<'PYEOF'
import json
import sys

sys.path.insert(0, sys.argv[1])
agg1 = json.load(open(sys.argv[2], encoding="utf-8"))
agg2 = json.load(open(sys.argv[3], encoding="utf-8"))
html1 = open(sys.argv[4], encoding="utf-8").read()
snap1 = json.load(open(sys.argv[5], encoding="utf-8"))
sum1 = sys.argv[6]

from debrief_agent_brief import build_agent_brief, format_agent_brief_markdown
from debrief_diff import diff_snapshots

# HTML placement: inside 02 Health, below Session Health, before 03 Work
idx_health = html1.index('id="g-health"')
idx_sess_health = html1.index("Model Mix &amp; Prompt Cache Health")
idx_routing = html1.index('id="section-model-routing"')
idx_work = html1.index('id="g-work"')
assert idx_health < idx_sess_health < idx_routing < idx_work, (idx_health, idx_sess_health, idx_routing, idx_work)
assert "Model Routing Scorecard" in html1
assert "ADD_CHECK" in html1 and "ESCALATE" in html1 and "DOWNGRADE" in html1

# Agent brief: P1 for add_check, P2 for escalate & downgrade
brief = build_agent_brief(agg1)
p_acts = {(a["priority"], a["kind"]) for a in brief["priority_actions"]}
assert ("P1", "model_routing_add_check") in p_acts, p_acts
assert ("P2", "model_routing_escalate") in p_acts, p_acts
assert ("P2", "model_routing_downgrade") in p_acts, p_acts
md = format_agent_brief_markdown(agg1)
assert "## Model Routing" in md and "[P1 · model_routing_add_check]" in md, md

# Terminal summary: MODEL ROUTING section present
assert "MODEL ROUTING" in sum1 and "unchecked fast side effects: 1" in sum1, sum1

# Snapshot KPIs & --compare-prev deltas
for k in ("routing_escalation_rate_pct", "routing_overrouted_frontier_pct", "routing_unchecked_side_effects"):
    assert k in snap1["kpis"], snap1["kpis"]
kd = agg2["diff_from_prev"]["kpi_deltas"]
assert kd["routing_escalation_rate_pct"]["improved"] is True, kd["routing_escalation_rate_pct"]
assert kd["routing_overrouted_frontier_pct"]["improved"] is True, kd["routing_overrouted_frontier_pct"]
assert kd["routing_unchecked_side_effects"]["improved"] is True, kd["routing_unchecked_side_effects"]
assert kd["routing_unchecked_side_effects"]["prev"] == 1 and kd["routing_unchecked_side_effects"]["curr"] == 0

# Backward compatibility: diffing against an older snapshot missing routing KPIs does not crash
old_snap = json.loads(json.dumps(snap1))
for k in ("routing_escalation_rate_pct", "routing_overrouted_frontier_pct", "routing_unchecked_side_effects"):
    old_snap["kpis"].pop(k, None)
compat_diff = diff_snapshots(old_snap, snap1)
assert compat_diff["kpi_deltas"]["routing_escalation_rate_pct"]["prev"] is None
assert compat_diff["kpi_deltas"]["routing_escalation_rate_pct"]["delta"] is None
PYEOF
then
	ok "HTML placement, agent brief P1/P2 actions, terminal summary, and snapshot routing KPI diffs"
else
	no "HTML placement, agent brief P1/P2 actions, terminal summary, and snapshot routing KPI diffs"
fi

echo "PASS test-debrief-routing: ${PASS} checks green, ${FAIL} failed"
[ "${FAIL}" -eq 0 ]
