#!/usr/bin/env bash
# scripts/tests/test-debrief-evidence.sh — Wave D1 deterministic failure evidence
# capture, secret/path redaction, Hook Blocked categorization, SKILL.md frontmatter
# + hook-guard inventory, all-7 extractors (META_SCHEMA_VERSION == 13), and aggregate rollup.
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

# 1. Secret & path redaction + command pattern normalization.
if python3 -B - "${LIB}" <<'PYEOF'
import sys

sys.path.insert(0, sys.argv[1])
from debrief_evidence import (
    normalize_command_pattern,
    sanitize_command,
    sanitize_error_reason,
)

# Leading sensitive env assignments stripped while preserving non-sensitive env vars
c1 = sanitize_command("GITHUB_TOKEN=ghp_1234567890abcdef1234 go test ./internal/reducer")
assert c1 == "go test ./internal/reducer", c1
assert "ghp_" not in c1 and "GITHUB_TOKEN" not in c1, c1

c2 = sanitize_command("CGO_ENABLED=0 API_KEY=sk-proj-abcdefgh12345678 go test ./pkg")
assert c2 == "CGO_ENABLED=0 go test ./pkg", c2
assert "sk-proj-" not in c2 and "API_KEY" not in c2, c2

# Inline KEY=value, bare TOKEN/SECRET/SESSION_ID, CLI --token=..., Bearer, URL userinfo, token prefixes, home paths
c3 = sanitize_command(
    'docker run -e DB_PASSWORD=s3cr3t -e SESSION_ID="abc 123" -e TOKEN=rawtok --api-key=xyz999 '
    '-H "Authorization: Bearer eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0In0.sig999" '
    'https://alice:my_pass@git.example.com/org/repo /Users/alice/work /home/bob/app',
    max_len=320,
)
for secret in ("s3cr3t", "abc 123", "rawtok", "xyz999", "eyJhbGci", "my_pass", "/Users/alice", "/home/bob"):
    assert secret not in c3, (secret, c3)
assert "DB_PASSWORD=<redacted>" in c3, c3
assert "SESSION_ID=<redacted>" in c3, c3
assert "TOKEN=<redacted>" in c3, c3
assert "--api-key=<redacted>" in c3, c3
assert "Authorization: Bearer <redacted>" in c3, c3
assert "https://<redacted>@git.example.com/org/repo" in c3, c3
assert "~/work" in c3 and "~/app" in c3, c3

# Standalone token prefixes (ghp_, gho_, github_pat_, sk-, xoxb-, AKIA, JWT, Bearer)
raw_tokens = (
    "curl ghp_1234567890abcdef gho_abcdef1234567890 github_pat_11AA22BB33CC "
    "sk-ant-api03-abcdefgh1234 xoxb-1234567890-abcdef AKIAIOSFODNN7EXAMPLE "
    "Bearer tok_99887766"
)
c4 = sanitize_command(raw_tokens, max_len=240)
for leak in ("ghp_", "gho_", "github_pat_", "sk-ant-", "xoxb-", "AKIAIOSFODNN7EXAMPLE", "tok_99887766"):
    assert leak not in c4, (leak, c4)
assert "<redacted>" in c4, c4

# Truncation enforced
c5 = sanitize_command("echo " + "a" * 200, max_len=40)
assert len(c5) <= 40 and c5.endswith("…"), c5

# sanitize_error_reason skips empty lines and Created At / Completed At timestamps, redacts & normalizes hashes
raw_err = (
    "\n\n"
    "Created At: 2026-12-01T10:00:00Z\n"
    "Completed At: 2026-12-01T10:00:04Z\n"
    "FAIL /Users/alice/repo/pkg/foo_test.go token=ghp_1234567890abcdef "
    "req=550e8400-e29b-41d4-a716-446655440000 sha=0123456789abcdef0123456789abcdef\n"
    "second line ignored\n"
)
r1 = sanitize_error_reason(raw_err, max_len=140)
assert r1.startswith("FAIL ~/repo/pkg/foo_test.go"), r1
assert "Created At" not in r1 and "Completed At" not in r1, r1
assert "ghp_" not in r1 and "/Users/alice" not in r1, r1
assert "<uuid>" in r1 and "<hex>" in r1, r1
assert "second line" not in r1, r1

# normalize_command_pattern: shell tools vs non-shell tools + quote-aware segment splitting
assert normalize_command_pattern("run_command", "cd /Users/alice/repo && go test ./internal/reducer && echo ok") == "go test ./internal/reducer"
assert normalize_command_pattern("Bash", "GITHUB_TOKEN=ghp_1234567890abcdef gh pr merge 42 | tee out.log") == "gh pr merge 42"
assert normalize_command_pattern("Bash", 'TOKEN="abc;def" curl https://x') == "curl https://x"
assert normalize_command_pattern("edit_file", "/Users/alice/secret/file.py SECRET=abc") == "edit_file"
assert normalize_command_pattern("Read", "should never appear") == "read"

# Hardened redaction: unclosed quotes, escaped quotes, curl -u/--user, Authorization/X-API-Key headers,
# space-separated sensitive CLI flags, Windows paths, and query-string email preservation
c6 = sanitize_command('TOKEN="abc;def" curl -u user:pass -H "Authorization: Token tok123" -H "X-API-Key: key123" --token tok456 https://host.com?email=a@b.com', max_len=260)
for secret in ("abc;def", "user:pass", "tok123", "key123", "tok456"):
    assert secret not in c6, (secret, c6)
assert "curl -u <redacted>" in c6, c6
assert 'Authorization: Token <redacted>' in c6, c6
assert 'X-API-Key: <redacted>' in c6, c6
assert "--token <redacted>" in c6, c6
assert "https://host.com?email=a@b.com" in c6, c6

c7 = sanitize_command('AUTH_TOKEN="supersecret', max_len=120)
assert c7 == "AUTH_TOKEN=<redacted>" and "supersecret" not in c7, c7

c8 = sanitize_command(r'echo SECRET="foo\"bar" done', max_len=120)
assert c8 == "echo SECRET=<redacted> done" and "foo" not in c8 and "bar" not in c8, c8

c9 = sanitize_command(r'SECRET="foo\"bar" curl --user "alice:p\"w" -H "Authorization: ApiKey ak999" https://api.example.com', max_len=200)
for secret in ("foo", "bar", "alice", "ak999"):
    assert secret not in c9, (secret, c9)
assert "curl --user <redacted>" in c9 and 'Authorization: ApiKey <redacted>' in c9, c9

# Space-separated flag must NOT consume following flag starting with '-'
c10 = sanitize_command("mycli --token --verbose", max_len=120)
assert c10 == "mycli --token --verbose", c10

# Windows user paths redacted to ~ BEFORE Unix /Users/ (no C:~/work artifact)
c11 = sanitize_command(r"python C:\Users\alice\repo\app.py C:/Users/alice/repo/test.py", max_len=160)
assert r"~\repo\app.py" in c11 and "~/repo/test.py" in c11, c11
assert "Users" not in c11 and "alice" not in c11 and "C:~" not in c11, c11

# Idempotency check on already-redacted Authorization header
assert sanitize_command(c6, max_len=260) == c6, (c6, sanitize_command(c6, max_len=260))

# -u redaction scoped strictly to curl (non-curl -u flags preserved unredacted)
for safe_u in (
    "git push -u origin main",
    "python3 -u app.py",
    "diff -u a.py b.py",
    "go get -u ./...",
    "curl https://host && git push -u origin main",
):
    assert sanitize_command(safe_u, max_len=160) == safe_u, (safe_u, sanitize_command(safe_u, max_len=160))

c12 = sanitize_command('curl -sS -H "X-Foo: a;b" -u user:pass https://host', max_len=160)
assert c12 == 'curl -sS -H "X-Foo: a;b" -u <redacted> https://host' and "user:pass" not in c12, c12

c13 = sanitize_command("git push -u origin main && curl -u user:pass https://host", max_len=160)
assert c13 == "git push -u origin main && curl -u <redacted> https://host" and "user:pass" not in c13, c13

# Trailing lone backslash at EOF inside unclosed double quote is redacted
c14 = sanitize_command('SECRET="abc\\', max_len=120)
assert c14 == "SECRET=<redacted>" and "abc" not in c14, c14

# Word boundary on unquoted sensitive header: Reauthorization must not be redacted
c15 = sanitize_command("echo Reauthorization: ok", max_len=120)
assert c15 == "echo Reauthorization: ok", c15
assert sanitize_error_reason("Reauthorization: ok") == "Reauthorization: ok"

# Escaped quote inside curl header must not falsely close quote before -u
c16 = sanitize_command('curl -H "X-Foo: a\\" -u notcred" https://host', max_len=160)
assert c16 == 'curl -H "X-Foo: a\\" -u notcred" https://host', c16

# Scoped short password flag & sudo -S stdin redaction (positive cases)
pw_cases = [
    ("docker login -u alice -p s3cr3t123", "docker login -u alice -p <redacted>", "s3cr3t123"),
    ("docker login -u alice -p 123456", "docker login -u alice -p <redacted>", "123456"),
    ("podman login -p s3cr3t123 ghcr.io", "podman login -p <redacted> ghcr.io", "s3cr3t123"),
    ("helm registry login -u bot -p s3cr3t123 reg.io", "helm registry login -u bot -p <redacted> reg.io", "s3cr3t123"),
    ("mysql -u root -p s3cr3t123", "mysql -u root -p <redacted>", "s3cr3t123"),
    ("mysql -psecret123", "mysql -p<redacted>", "secret123"),
    ("mysql -p123456", "mysql -p<redacted>", "123456"),
    ("mysql -P 3306 -u root -p s3cr3t123", "mysql -P 3306 -u root -p <redacted>", "s3cr3t123"),
    ("7z x archive.7z -psecret", "7z x archive.7z -p<redacted>", "secret"),
    ("7z x archive.7z -p123456", "7z x archive.7z -p<redacted>", "123456"),
    ('docker login -u alice -p "s3cr3t pass"', "docker login -u alice -p <redacted>", "s3cr3t"),
    ("unzip -P s3cr3t a.zip", "unzip -P <redacted> a.zip", "s3cr3t"),
    ("unzip -P 123456 a.zip", "unzip -P <redacted> a.zip", "123456"),
    ("sqlcmd -S host -P 123456", "sqlcmd -S host -P <redacted>", "123456"),
    ("redis-cli -a s3cr3t", "redis-cli -a <redacted>", "s3cr3t"),
    ("redis-cli -h 127.0.0.1 -p 6379 -a s3cr3t ping", "redis-cli -h 127.0.0.1 -p 6379 -a <redacted> ping", "s3cr3t"),
    ("echo s3cr3t | sudo -S apt update", "echo <redacted> | sudo -S apt update", "s3cr3t"),
    (r"printf 's3cr3t\n' | sudo -S id", "printf <redacted> | sudo -S id", "s3cr3t"),
    ("sudo -S id <<< s3cr3t", "sudo -S id <<< <redacted>", "s3cr3t"),
    ('sudo -S id <<< "s3cr3t pass"', "sudo -S id <<< <redacted>", "s3cr3t"),
]
for raw_cmd, expected, secret in pw_cases:
    got = sanitize_command(raw_cmd, max_len=160)
    assert got == expected and secret not in got, (raw_cmd, got, expected)
    assert sanitize_command(got, max_len=160) == got, ("not idempotent", got)

# Pipe-fed sudo -S secret must not leak through normalize_command_pattern segment splitting
assert normalize_command_pattern("Bash", "echo s3cr3t | sudo -S apt update") == "echo <redacted>"
assert normalize_command_pattern("Bash", r"printf 's3cr3t\n' | sudo -S id") == "printf <redacted>"

# Scoped short password flag & sudo -S preservation (negative cases must stay completely unredacted)
for safe_cmd in (
    "ssh -p 2222 host",
    "ssh -p 2222 user@host",
    "psql -p 5432 -d mydb",
    "mysql -P 3306 -h localhost",
    "mysql -P 3306 -u root",
    "mysql -P3306 -u root",
    "mysql -P $MYSQL_PORT -h localhost",
    "mysql -u root -p < dump.sql",
    "unzip -p archive.zip file.txt",
    "sqlcmd -S host -p foo",
    "mkdir -p src/sub",
    "cp -p a.txt b.txt",
    "git log -p",
    "rg -S pattern",
    "docker run -p 8080:80 nginx",
    "sudo -s /bin/bash",
    "sudo -S apt-get update",
    "sudo -S id",
    "sudo -S -u root id",
    "sudo -S id && cat <<< hello",
    "echo hi | sudo apt update",
    "echo hi && sudo -S apt update",
    "echo hi || sudo -S apt update",
    "mysql -P 3306 -h localhost && mkdir -p src/sub",
    "redis-cli ping && ls -a foo",
    "sudo echo hi && rg -S pattern",
):
    assert sanitize_command(safe_cmd, max_len=160) == safe_cmd, (safe_cmd, sanitize_command(safe_cmd, max_len=160))
PYEOF
then
	ok "secret/path redaction, error reason sanitization, and command pattern normalization"
else
	no "secret/path redaction, error reason sanitization, and command pattern normalization"
fi

# 2. categorize_error Hook Blocked phrases + META_SCHEMA_VERSION == 13.
if python3 -B - "${LIB}" <<'PYEOF'
import sys

sys.path.insert(0, sys.argv[1])
from debrief_common import META_SCHEMA_VERSION, categorize_error

assert META_SCHEMA_VERSION == 13, META_SCHEMA_VERSION

hook_msgs = [
    ("edit_file", "tool call denied by pre-tool hook: BLOCKED (auto-hook): load skill golang-engineering"),
    ("run_command", "Pre-tool hook rejected command"),
    ("write_file", "post-tool hook failed policy check"),
    ("Bash", "denied by pre-tool guard"),
    ("edit_file", "denied by post-tool validator"),
    ("edit_file", "BLOCKED (auto-hook): missing skill"),
    ("run_command", "hook denied execution"),
    ("edit_file", "action denied by hook"),
    ("Bash", "skill-nudge: load skill postgres-rigor"),
    ("Bash", "PreToolUse hook blocked call"),
]
for tool, msg in hook_msgs:
    cat = categorize_error(tool, msg)
    assert cat == "Hook Blocked", (tool, msg, cat)

# Negative legs: unrelated test/crash/substring output mentioning pre-tool/post-tool hook must NOT be Hook Blocked
assert categorize_error("Bash", "FAIL: pre-tool hook test failed") == "Command Failed"
assert categorize_error("run_command", "post-tool hook crashed with exit status 1") == "Command Failed"
assert categorize_error("Bash", "pre-tool hook unblocked the call after approval") != "Hook Blocked"
assert categorize_error("custom_tool", "pre-tool hook unblocked the call after approval") == "Other"
assert categorize_error("run_command", "post-tool hook guardrails updated, command failed exit 1") == "Command Failed"
assert categorize_error("Bash", "pre-tool hook safeguard check passed, exit status 1") == "Command Failed"

assert categorize_error("edit_file", "Target string not found in file") == "Edit Failed"
assert categorize_error("run_command", "Command exited with code 1") == "Command Failed"
assert categorize_error("Bash", "Operation rejected by user") == "User Rejected"
assert categorize_error("read_file", "ENOENT: no such file or directory") == "File Not Found"
PYEOF
then
	ok "categorize_error classifies Antigravity/generic hook blocks as Hook Blocked and META_SCHEMA_VERSION == 13"
else
	no "categorize_error classifies Antigravity/generic hook blocks as Hook Blocked and META_SCHEMA_VERSION == 13"
fi

# 3. FailureEvidenceTracker recovery tracking + rollup_failure_evidence multi-model & skill attribution.
if python3 -B - "${LIB}" <<'PYEOF'
import sys

sys.path.insert(0, sys.argv[1])
from debrief_evidence import FailureEvidenceTracker, rollup_failure_evidence

tr = FailureEvidenceTracker()
# Ignored categories
tr.record_failure("edit_file", "Hook Blocked", error_text="denied by pre-tool hook", model="gemini-2.5-pro", turn=1)
tr.record_failure("run_command", "User Rejected", cmd="rm -rf /tmp/x", error_text="rejected by user", model="gemini-2.5-pro", turn=1)

# Recovered command: fails turn 1, passes turn 3
tr.record_failure("run_command", "Command Failed", cmd="go test ./foo", error_text="exit status 1", model="gemini-2.5-pro", turn=1)
tr.record_success("run_command", cmd="go test ./foo", turn=3)

# Unrecovered command
tr.record_failure("run_command", "Command Failed", cmd="go test ./bar", error_text="exit status 2", model="gemini-2.5-flash", turn=2)

# Partially recovered edit_file: fails turn 2, passes turn 3, fails again turn 5
tr.record_failure("edit_file", "Edit Failed", error_text="Target not found in file", model="gemini-2.5-pro", turn=2)
tr.record_success("edit_file", turn=3)
tr.record_failure("edit_file", "Edit Failed", error_text="Target not found in file", model="gemini-2.5-pro", turn=5)

# File Not Found is preserved with its category
tr.record_failure("read_file", "File Not Found", error_text="No such file or directory", model="gemini-2.5-pro", turn=4)

items = tr.to_meta()
assert all(it["category"] not in ("Hook Blocked", "User Rejected") for it in items), items
by_cmd = {(it["tool"], it["command"]): it for it in items}
assert by_cmd[("run_command", "go test ./foo")]["count"] == 1
assert by_cmd[("run_command", "go test ./foo")]["recovered"] == 1
assert by_cmd[("run_command", "go test ./bar")]["count"] == 1
assert by_cmd[("run_command", "go test ./bar")]["recovered"] == 0
assert by_cmd[("edit_file", "edit_file")]["count"] == 2
assert by_cmd[("edit_file", "edit_file")]["recovered"] == 1
assert by_cmd[("read_file", "read_file")]["category"] == "File Not Found"

# Rollup across sessions including multi-model attribution and defensive Hook Blocked exclusion
metas = [
    {
        "id": "sess-00000001-long",
        "harness": "agy",
        "task_shape": "debugging",
        "primary_model": "gemini-2.5-pro",
        "skill_loads": ["golang-engineering"],
        "failure_evidence": items + [
            {"tool": "edit_file", "category": "Hook Blocked", "command": "edit_file", "reason": "legacy block", "count": 9, "recovered": 0, "models": {}},
        ],
    },
    {
        "id": "sess-00000002-long",
        "harness": "agy",
        "task_shape": "debugging",
        "primary_model": "gemini-2.5-pro",
        "skill_loads": ["golang-engineering"],
        "failure_evidence": [
            {"tool": "run_command", "category": "Command Failed", "command": "go test ./bar", "reason": "exit status 2", "count": 2, "recovered": 0, "models": {}},
        ],
    },
]
rolled = rollup_failure_evidence(metas)
assert all(r["category"] != "Hook Blocked" for r in rolled["top"]), rolled["top"]
top0 = rolled["top"][0]
assert top0["command"] == "go test ./bar" and top0["count"] == 3 and top0["sessions"] == 2, top0
assert len(top0["sample_sessions"]) == 2 and all(len(s) <= 12 for s in top0["sample_sessions"]), top0

# Multi-model attribution: sess-00000001 had go test ./bar under gemini-2.5-flash (NOT primary_model gemini-2.5-pro)
flash_cell = rolled["by_shape_model"].get("agy|debugging|gemini-2.5-flash") or []
assert len(flash_cell) == 1 and flash_cell[0]["command"] == "go test ./bar" and flash_cell[0]["count"] == 1, flash_cell
pro_cell = rolled["by_shape_model"].get("agy|debugging|gemini-2.5-pro") or []
pro_cmds = {r["command"]: r["count"] for r in pro_cell}
assert pro_cmds.get("go test ./bar") == 2 and pro_cmds.get("edit_file") == 2, pro_cmds

# by_skill rollup
sk_rows = rolled["by_skill"].get("golang-engineering") or []
assert sk_rows and sk_rows[0]["command"] == "go test ./bar" and sk_rows[0]["count"] == 3, sk_rows

# Multi-model exact rollup & largest-remainder recovery allocation:
# (1) m_total < cnt (remainder goes to primary_model or "unknown"), plus stripped key collision
r_under = rollup_failure_evidence([{
    "id": "s-under", "harness": "claude", "task_shape": "coding", "primary_model": "claude-sonnet-4",
    "failure_evidence": [{
        "tool": "bash", "category": "Command Failed", "command": "pytest", "reason": "exit 1",
        "count": 5, "recovered": 2, "models": {" m1 ": 1, "m1": 1},
    }],
}])
assert r_under["top"][0]["models"] == {"claude-sonnet-4": 3, "m1": 2}, r_under["top"][0]
under_cells = {k: v[0] for k, v in r_under["by_shape_model"].items()}
assert sum(c["count"] for c in under_cells.values()) == 5, under_cells
assert sum(c["recovered"] for c in under_cells.values()) == 2, under_cells

# (2) m_total > cnt (proportionally scaled down to exact sum cnt)
r_over = rollup_failure_evidence([{
    "id": "s-over", "harness": "claude", "task_shape": "coding", "primary_model": "m1",
    "failure_evidence": [{
        "tool": "bash", "category": "Command Failed", "command": "pytest", "reason": "exit 1",
        "count": 4, "recovered": 3, "models": {"a": 3, "b": 3, "c": 2},
    }],
}])
assert sum(r_over["top"][0]["models"].values()) == 4, r_over["top"][0]
over_cells = {k: v[0] for k, v in r_over["by_shape_model"].items()}
assert sum(c["count"] for c in over_cells.values()) == 4, over_cells
assert sum(c["recovered"] for c in over_cells.values()) == 3, over_cells
assert all(0 <= c["recovered"] <= c["count"] for c in over_cells.values()), over_cells

# (3) 50/50 split exact recovery conservation (cnt=2, rec=1 and cnt=6, rec=3)
for cnt_val, rec_val, per_m in ((2, 1, 1), (6, 3, 3)):
    r_half = rollup_failure_evidence([{
        "id": f"s-half-{cnt_val}", "harness": "agy", "task_shape": "debugging", "primary_model": "m1",
        "failure_evidence": [{
            "tool": "run_command", "category": "Command Failed", "command": "go test", "reason": "fail",
            "count": cnt_val, "recovered": rec_val, "models": {"m1": per_m, "m2": per_m},
        }],
    }])
    half_cells = {k: v[0] for k, v in r_half["by_shape_model"].items()}
    assert sum(c["count"] for c in half_cells.values()) == cnt_val, half_cells
    assert sum(c["recovered"] for c in half_cells.values()) == rec_val, half_cells
    assert all(0 <= c["recovered"] <= c["count"] for c in half_cells.values()), half_cells
PYEOF
then
	ok "FailureEvidenceTracker recovery tracking and rollup_failure_evidence multi-model/skill attribution"
else
	no "FailureEvidenceTracker recovery tracking and rollup_failure_evidence multi-model/skill attribution"
fi

# 4. parse_skill_frontmatter + load_skill_inventory (single-line, YAML block scalars, weak/missing, hook-guard cross-ref).
if python3 -B - "${LIB}" "${WORK}" <<'PYEOF'
import os
import sys

sys.path.insert(0, sys.argv[1])
work = sys.argv[2]

from debrief_evidence import load_skill_inventory, parse_skill_frontmatter

sroot = os.path.join(work, "skills")
# Strong single-line
p_strong = os.path.join(sroot, "strong-single", "SKILL.md")
os.makedirs(os.path.dirname(p_strong), exist_ok=True)
with open(p_strong, "w", encoding="utf-8") as fh:
    fh.write("---\nname: strong-single\ndescription: Use when editing Go reducer or projector packages to prevent regressions.\n---\n# Strong\n")

# Strong YAML folded block scalar >-
p_folded = os.path.join(sroot, "strong-folded", "SKILL.md")
os.makedirs(os.path.dirname(p_folded), exist_ok=True)
with open(p_folded, "w", encoding="utf-8") as fh:
    fh.write(
        "---\n"
        "name: strong-folded\n"
        "description: >-\n"
        "  When investigating flaky SQLite cache tests or\n"
        "  writing new migration checks in Python.\n"
        "---\n# Folded\n"
    )

# Strong YAML literal block scalar |
p_lit = os.path.join(sroot, "group-a", "strong-literal", "SKILL.md")
os.makedirs(os.path.dirname(p_lit), exist_ok=True)
with open(p_lit, "w", encoding="utf-8") as fh:
    fh.write(
        "---\n"
        "name: strong-literal\n"
        "description: |\n"
        "  Activate when running database schema migrations.\n"
        "  Not for read-only reporting queries.\n"
        "---\n# Literal\n"
    )

# Weak: too short (< 8 words) even with trigger cue
p_weak_short = os.path.join(sroot, "weak-short", "SKILL.md")
os.makedirs(os.path.dirname(p_weak_short), exist_ok=True)
with open(p_weak_short, "w", encoding="utf-8") as fh:
    fh.write("---\nname: weak-short\ndescription: Use when testing.\n---\n# Weak Short\n")

# Weak: >= 8 words but no trigger cues
p_weak_nocue = os.path.join(sroot, "weak-nocue", "SKILL.md")
os.makedirs(os.path.dirname(p_weak_nocue), exist_ok=True)
with open(p_weak_nocue, "w", encoding="utf-8") as fh:
    fh.write("---\nname: weak-nocue\ndescription: General engineering reference guide covering architecture style notes and conventions.\n---\n# Weak No Cue\n")

# Missing: no frontmatter at all
p_missing = os.path.join(sroot, "no-frontmatter", "SKILL.md")
os.makedirs(os.path.dirname(p_missing), exist_ok=True)
with open(p_missing, "w", encoding="utf-8") as fh:
    fh.write("# No Frontmatter Skill\nJust markdown body.\n")

# Missing: frontmatter with empty description
p_empty = os.path.join(sroot, "empty-desc", "SKILL.md")
os.makedirs(os.path.dirname(p_empty), exist_ok=True)
with open(p_empty, "w", encoding="utf-8") as fh:
    fh.write("---\nname: empty-desc\ndescription:\n---\n# Empty Desc\n")

# Direct precedence over nested collision
p_nested_dup = os.path.join(sroot, "group-a", "strong-single", "SKILL.md")
os.makedirs(os.path.dirname(p_nested_dup), exist_ok=True)
with open(p_nested_dup, "w", encoding="utf-8") as fh:
    fh.write("# Shadowed duplicate without frontmatter\n")

# Dotted skill name (next.js) + YAML edge cases
p_nextjs = os.path.join(sroot, "next.js", "SKILL.md")
os.makedirs(os.path.dirname(p_nextjs), exist_ok=True)
with open(p_nextjs, "w", encoding="utf-8") as fh:
    fh.write("---\r\n# leading comment\r\nname: next.js # inline comment\r\ndescription: Use when building HTTP 500: Next.js routes or server actions. # trailing\r\n---\r\n# Next\r\n")

# Indented --- inside block scalar + CRLF
p_ind_dash = os.path.join(sroot, "indented-dash", "SKILL.md")
os.makedirs(os.path.dirname(p_ind_dash), exist_ok=True)
with open(p_ind_dash, "w", encoding="utf-8") as fh:
    fh.write("---\r\nname: indented-dash\r\ndescription: |\r\n  Use when debugging YAML frontmatter parsers.\r\n  ---\r\n  Still inside block scalar after indented dashes.\r\n---\r\n")

# Next-line indented plain scalar
p_next_plain = os.path.join(sroot, "nextline-plain", "SKILL.md")
os.makedirs(os.path.dirname(p_next_plain), exist_ok=True)
with open(p_next_plain, "w", encoding="utf-8") as fh:
    fh.write("---\nname: nextline-plain\ndescription:\n  Use when reviewing pull requests\n  across multi-line plain YAML scalars.\n---\n")

# Multi-line quoted scalar + escaped \\n (must stay literal \n, NOT corrupted into '\ ')
p_ml_quoted = os.path.join(sroot, "multiline-quoted", "SKILL.md")
os.makedirs(os.path.dirname(p_ml_quoted), exist_ok=True)
with open(p_ml_quoted, "w", encoding="utf-8") as fh:
    fh.write('---\nname: multiline-quoted\ndescription: "Use when handling \\"quoted\\" text\n  with literal \\\\n sequences in YAML."\n---\n')

# Non-UTF8 bytes safely replaced
p_bad_utf8 = os.path.join(sroot, "bad-utf8", "SKILL.md")
os.makedirs(os.path.dirname(p_bad_utf8), exist_ok=True)
with open(p_bad_utf8, "wb") as fh:
    fh.write(b"---\nname: bad-utf8\ndescription: Use when inspecting binary \xff\xfe payloads in test fixtures.\n---\n")

# Unclosed frontmatter ---
p_unclosed = os.path.join(sroot, "unclosed-fm", "SKILL.md")
os.makedirs(os.path.dirname(p_unclosed), exist_ok=True)
with open(p_unclosed, "w", encoding="utf-8") as fh:
    fh.write("---\nname: unclosed-fm\ndescription: Use when testing unclosed frontmatter blocks.\n")

assert parse_skill_frontmatter(p_strong)["frontmatter_quality"] == "strong"
fm_fold = parse_skill_frontmatter(p_folded)
assert fm_fold["frontmatter_quality"] == "strong" and fm_fold["has_trigger_cues"] is True and fm_fold["description_words"] >= 8, fm_fold
fm_lit = parse_skill_frontmatter(p_lit)
assert fm_lit["frontmatter_quality"] == "strong" and "Not for read-only" in fm_lit["description"], fm_lit
assert parse_skill_frontmatter(p_weak_short)["frontmatter_quality"] == "weak"
assert parse_skill_frontmatter(p_weak_nocue)["frontmatter_quality"] == "weak"
assert parse_skill_frontmatter(p_missing)["frontmatter_quality"] == "missing"
assert parse_skill_frontmatter(p_missing)["has_frontmatter"] is False
assert parse_skill_frontmatter(p_empty)["frontmatter_quality"] == "missing"
assert parse_skill_frontmatter(p_empty)["has_frontmatter"] is True
assert parse_skill_frontmatter(os.path.join(sroot, "nonexistent", "SKILL.md"))["frontmatter_quality"] == "missing"

fm_next = parse_skill_frontmatter(p_nextjs)
assert fm_next["name"] == "next.js" and "HTTP 500: Next.js" in fm_next["description"] and "trailing" not in fm_next["description"] and fm_next["frontmatter_quality"] == "strong", fm_next
fm_dash = parse_skill_frontmatter(p_ind_dash)
assert fm_dash["frontmatter_quality"] == "strong" and "Still inside block scalar" in fm_dash["description"], fm_dash
fm_plain = parse_skill_frontmatter(p_next_plain)
assert fm_plain["frontmatter_quality"] == "strong" and "multi-line plain YAML scalars." in fm_plain["description"], fm_plain
fm_mlq = parse_skill_frontmatter(p_ml_quoted)
assert fm_mlq["frontmatter_quality"] == "strong" and '"quoted"' in fm_mlq["description"] and r"\n" in fm_mlq["description"] and not fm_mlq["description"].startswith('"'), fm_mlq
fm_utf8 = parse_skill_frontmatter(p_bad_utf8)
assert fm_utf8["has_frontmatter"] is True and fm_utf8["frontmatter_quality"] == "strong", fm_utf8
fm_unclosed = parse_skill_frontmatter(p_unclosed)
assert fm_unclosed["has_frontmatter"] is False and fm_unclosed["frontmatter_quality"] == "missing", fm_unclosed

hook_health = {
    "hooks": [
        {"hook": "skill-guard.sh", "blocked": 14, "why": {"demands": {"strong-single": 9, "weak-short": 5}}},
        {"hook": "go-guard.sh", "blocked": 4, "why": {"demands": {"strong-single": 4}}},
        {"hook": "", "blocked": 7, "why": {"demands": {"weak-nocue": 7}}},
    ],
    "explanations": [
        {"hook": "skill-guard.sh", "blocks": 14, "because": "skill-guard.sh blocked 14 actions. Most demanded: strong-single (9), weak-short (5)."},
        {"hook": "overflow-guard.sh", "blocks": 19, "because": "overflow-guard.sh blocked 19 actions. Most demanded: strong-folded (12), next.js (7)."},
        {"hook": "  ", "blocks": 3, "because": "Most demanded: weak-nocue (3)."},
    ],
}
inv = load_skill_inventory(skills_dirs=[sroot], hook_health=hook_health)
assert inv["strong-single"]["frontmatter_quality"] == "strong", inv["strong-single"]
assert inv["strong-single"]["has_guard_hook"] is True
assert inv["strong-single"]["guard_hooks"] == ["go-guard.sh", "skill-guard.sh"]
assert inv["strong-single"]["hook_demand_blocks"] == 13  # deduped across hooks + explanations
assert inv["strong-folded"]["has_guard_hook"] is True
assert inv["strong-folded"]["guard_hooks"] == ["overflow-guard.sh"]
assert inv["strong-folded"]["hook_demand_blocks"] == 12
assert inv["next.js"]["has_guard_hook"] is True and inv["next.js"]["guard_hooks"] == ["overflow-guard.sh"] and inv["next.js"]["hook_demand_blocks"] == 7, inv["next.js"]
assert inv["weak-short"]["frontmatter_quality"] == "weak" and inv["weak-short"]["hook_demand_blocks"] == 5
assert inv["weak-nocue"]["frontmatter_quality"] == "weak" and inv["weak-nocue"]["has_guard_hook"] is False and inv["weak-nocue"]["hook_demand_blocks"] == 0, inv["weak-nocue"]
assert inv["no-frontmatter"]["frontmatter_quality"] == "missing" and inv["no-frontmatter"]["has_frontmatter"] is False
assert inv["empty-desc"]["frontmatter_quality"] == "missing" and inv["empty-desc"]["has_frontmatter"] is True
assert inv["strong-literal"]["frontmatter_quality"] == "strong" and inv["strong-literal"]["bytes"] > 0
PYEOF
then
	ok "parse_skill_frontmatter and load_skill_inventory cover strong/folded/literal/weak/missing and hook-guard cross-ref"
else
	no "parse_skill_frontmatter and load_skill_inventory cover strong/folded/literal/weak/missing and hook-guard cross-ref"
fi

# 5. End-to-end all-7 extractors + aggregate JSON emission.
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
import debrief_extract_cursor as ex_cursor
import debrief_extract_muse as ex_muse
import debrief_extract_opencode as ex_oc
import debrief_extract_pi as ex_pi
from debrief_common import atomic_write_json, safe_key

cache_dir = os.path.join(work, "e2e-cache")
meta_dir = os.path.join(cache_dir, "meta")
os.makedirs(meta_dir, exist_ok=True)
skills_dir = os.path.join(work, "e2e-skills")
sk_go = os.path.join(skills_dir, "golang-engineering", "SKILL.md")
os.makedirs(os.path.dirname(sk_go), exist_ok=True)
with open(sk_go, "w", encoding="utf-8") as fh:
    fh.write("---\nname: golang-engineering\ndescription: Use when writing or changing Go packages under internal/ or cmd/.\n---\n# Go\n")

metas = []

# (a) agy: pre-tool hook block + policy hook denied + unrecovered edit_file + recovered run_command with secret
agy_p = os.path.join(work, "agy", "conv-d1-agy", ".system_generated", "logs", "transcript.jsonl")
os.makedirs(os.path.dirname(agy_p), exist_ok=True)
with open(agy_p, "w", encoding="utf-8") as fh:
    for rec in [
        {"type": "USER_INPUT", "created_at": "2026-12-01T10:00:00Z", "text": "Fix reducer bug and run tests"},
        {
            "type": "PLANNER_RESPONSE", "created_at": "2026-12-01T10:00:02Z",
            "model": "gemini-2.5-pro", "input_tokens": 500, "output_tokens": 100,
            "tool_calls": [
                {"name": "edit_file", "args": {"Path": "/repo/app/reducer.go"}},
                {"name": "edit_file", "args": {"Path": "/repo/app/reducer.go"}},
                {"name": "run_command", "args": {"CommandLine": "GITHUB_TOKEN=ghp_1234567890abcdef go test ./internal/reducer"}},
                {"name": "edit_file", "args": {"Path": "/repo/app/reducer.go"}},
            ],
        },
        {"type": "GENERIC", "created_at": "2026-12-01T10:00:03Z", "status": "ERROR",
         "error": "tool call denied by pre-tool hook: BLOCKED (auto-hook): load skill: golang-engineering"},
        {"type": "GENERIC", "created_at": "2026-12-01T10:00:04Z", "status": "ERROR",
         "error": "hook denied: missing approval"},
        {"type": "GENERIC", "created_at": "2026-12-01T10:00:05Z", "status": "ERROR",
         "error": "Created At: 2026-12-01T10:00:04Z\nCompleted At: 2026-12-01T10:00:05Z\nFAIL /Users/alice/repo/internal/reducer exit status 1"},
        {"type": "GENERIC", "created_at": "2026-12-01T10:00:06Z", "status": "ERROR",
         "error": "Target text not found in file /Users/alice/repo/reducer.go"},
        {
            "type": "PLANNER_RESPONSE", "created_at": "2026-12-01T10:00:10Z",
            "model": "gemini-2.5-pro", "input_tokens": 600, "output_tokens": 120,
            "tool_calls": [
                {"name": "read_file", "args": {"Path": "/Users/alice/.gemini/skills/golang-engineering/SKILL.md"}},
                {"name": "run_command", "args": {"CommandLine": "go test ./internal/reducer"}},
            ],
        },
        {"type": "GENERIC", "created_at": "2026-12-01T10:00:11Z", "status": "DONE", "output": "ok"},
        {"type": "GENERIC", "created_at": "2026-12-01T10:00:12Z", "status": "DONE", "output": "PASS"},
    ]:
        fh.write(json.dumps(rec) + "\n")
m_agy, _ = ex_agy.extract_session(agy_p, 1796119212.0)
assert m_agy["meta_version"] == 13, m_agy["meta_version"]
assert m_agy["non_path_errors"] == 2, m_agy  # ONLY run_command + edit_file; BOTH hook blocks excluded!
assert sum(m_agy["hook_blocks"].values()) == 1, m_agy["hook_blocks"]
agy_ev = {(e["tool"], e["command"]): e for e in m_agy["failure_evidence"]}
assert len(agy_ev) == 2, agy_ev
assert agy_ev[("run_command", "go test ./internal/reducer")]["recovered"] == 1, agy_ev
assert "ghp_" not in agy_ev[("run_command", "go test ./internal/reducer")]["command"]
assert "/Users/alice" not in agy_ev[("run_command", "go test ./internal/reducer")]["reason"]
assert agy_ev[("edit_file", "edit_file")]["category"] == "Edit Failed"
assert agy_ev[("edit_file", "edit_file")]["recovered"] == 0
metas.append(m_agy)

# (b) claude: failed Bash then recovered Bash + Edit failure
cl_p = os.path.join(work, "claude-proj", "cl-d1.jsonl")
os.makedirs(os.path.dirname(cl_p), exist_ok=True)
with open(cl_p, "w", encoding="utf-8") as fh:
    for rec in [
        {"type": "user", "timestamp": "2026-12-01T11:00:00Z", "message": {"role": "user", "content": "Run pytest"}},
        {"type": "assistant", "timestamp": "2026-12-01T11:00:01Z", "message": {
            "id": "m1", "model": "claude-sonnet-4-5", "usage": {"input_tokens": 100, "output_tokens": 40},
            "content": [{"type": "tool_use", "id": "tu1", "name": "Bash", "input": {"command": "pytest tests/test_a.py"}}],
        }},
        {"type": "user", "timestamp": "2026-12-01T11:00:02Z", "message": {"role": "user", "content": [
            {"type": "tool_result", "tool_use_id": "tu1", "is_error": True, "content": "Command exited with code 1: AssertionError"},
        ]}},
        {"type": "assistant", "timestamp": "2026-12-01T11:00:05Z", "message": {
            "id": "m2", "model": "claude-sonnet-4-5", "usage": {"input_tokens": 120, "output_tokens": 40},
            "content": [{"type": "tool_use", "id": "tu2", "name": "Bash", "input": {"command": "pytest tests/test_a.py"}}],
        }},
        {"type": "user", "timestamp": "2026-12-01T11:00:06Z", "message": {"role": "user", "content": [
            {"type": "tool_result", "tool_use_id": "tu2", "is_error": False, "content": "1 passed"},
        ]}},
    ]:
        fh.write(json.dumps(rec) + "\n")
m_cl, _ = ex_claude.extract_session(cl_p, 1796122806.0)
assert m_cl["meta_version"] == 13 and len(m_cl["failure_evidence"]) == 1, m_cl
assert m_cl["failure_evidence"][0]["command"] == "pytest tests/test_a.py"
assert m_cl["failure_evidence"][0]["recovered"] == 1
assert m_cl["failure_evidence"][0]["models"] == {"claude-sonnet-4-5": 1}
metas.append(m_cl)

# (c) codex: failed shell_command
cx_p = os.path.join(work, "rollout-2026-12-01-11111111-2222-3333-4444-555555555555.jsonl")
with open(cx_p, "w", encoding="utf-8") as fh:
    for rec in [
        {"type": "session_meta", "timestamp": "2026-12-01T12:00:00Z", "payload": {"id": "cx-d1", "cwd": "/repo/app"}},
        {"type": "turn_context", "timestamp": "2026-12-01T12:00:00Z", "payload": {"model": "gpt-5.3-codex"}},
        {"type": "response_item", "timestamp": "2026-12-01T12:00:01Z", "payload": {"type": "message", "role": "user", "content": "Build app"}},
        {"type": "response_item", "timestamp": "2026-12-01T12:00:02Z", "payload": {
            "type": "function_call", "call_id": "c1", "name": "shell_command",
            "arguments": json.dumps({"command": "cargo test --lib"}),
        }},
        {"type": "response_item", "timestamp": "2026-12-01T12:00:03Z", "payload": {
            "type": "function_call_output", "call_id": "c1", "output": "exit status 101: compile error",
        }},
    ]:
        fh.write(json.dumps(rec) + "\n")
m_cx, _ = ex_codex.extract_session(cx_p, 1796126403.0)
assert m_cx["meta_version"] == 13 and len(m_cx["failure_evidence"]) == 1, m_cx
assert m_cx["failure_evidence"][0]["command"] == "cargo test --lib" and m_cx["failure_evidence"][0]["recovered"] == 0
metas.append(m_cx)

# (d) opencode: v2 SQLite with failed bash then ok bash + non-terminal pending/cancelled NOT recovering
oc_db = os.path.join(work, "opencode.db")
con = sqlite3.connect(oc_db)
con.execute("CREATE TABLE session_v2 (id TEXT, parent_id TEXT, directory TEXT, model TEXT, time_created INT, time_updated INT, tokens_input INT, tokens_output INT, tokens_cache_read INT, tokens_cache_write INT)")
con.execute("CREATE TABLE session_message (session_id TEXT, seq INT, type TEXT, time_created INT, data TEXT)")
con.execute("INSERT INTO session_v2 VALUES ('oc-d1', NULL, '/repo/app', 'claude-sonnet-4', 1796130000000, 1796130010000, 100, 50, 0, 0)")
con.execute("INSERT INTO session_message VALUES ('oc-d1', 1, 'user', 1796130000000, ?)", (json.dumps({"text": "Run npm test"}),))
con.execute("INSERT INTO session_message VALUES ('oc-d1', 2, 'assistant', 1796130002000, ?)", (json.dumps({
    "model": "claude-sonnet-4", "tokens": {"input": 100, "output": 50},
    "content": [
        {"type": "tool", "name": "bash", "state": {"status": "error", "input": {"command": "npm test"}, "error": "Command exited with code 1"}},
        {"type": "tool", "name": "bash", "state": {"status": "completed", "input": {"command": "npm test"}, "output": "ok"}},
        {"type": "tool", "name": "bash", "state": {"status": "error", "input": {"command": "npm run lint"}, "error": "Command exited with code 2"}},
        {"type": "tool", "name": "bash", "state": {"status": "pending", "input": {"command": "npm run lint"}}},
        {"type": "tool", "name": "bash", "state": {"status": "running", "input": {"command": "npm run lint"}}},
        {"type": "tool", "name": "bash", "state": {"status": "cancelled", "input": {"command": "npm run lint"}}},
        {"type": "tool", "name": "bash", "state": {"status": "aborted", "input": {"command": "npm run lint"}}},
    ],
}),))
con.commit()
con.close()
m_oc, _ = ex_oc.extract_session(f"{oc_db}#v2:oc-d1", 1796130010.0)
assert m_oc["meta_version"] == 13 and len(m_oc["failure_evidence"]) == 2, m_oc
oc_ev = {e["command"]: e for e in m_oc["failure_evidence"]}
assert oc_ev["npm test"]["recovered"] == 1, oc_ev
assert oc_ev["npm run lint"]["recovered"] == 0, oc_ev
metas.append(m_oc)

# (e) muse: failed bash tool
mu_p = os.path.join(work, "muse", "mu-d1", "session.jsonl")
os.makedirs(os.path.dirname(mu_p), exist_ok=True)
with open(mu_p, "w", encoding="utf-8") as fh:
    for rec in [
        {"stream": {"id": "mu-d1"}, "recorded_at": "2026-12-01T14:00:00Z", "payload_type": "run.model.configured", "payload": {"model_id": "muse-spark"}},
        {"stream": {"id": "mu-d1"}, "recorded_at": "2026-12-01T14:00:01Z", "payload_type": "runtime.session", "payload": {"event": {
            "kind": "assistant_tool_calls_committed",
            "tool_calls": [{"call_id": "mc1", "name": "bash", "args": {"command": "make lint"}}],
        }}},
        {"stream": {"id": "mu-d1"}, "recorded_at": "2026-12-01T14:00:02Z", "payload_type": "tool_batch.effect.started", "payload": {"call_id": "mc1", "tool_name": "bash"}},
        {"stream": {"id": "mu-d1"}, "recorded_at": "2026-12-01T14:00:03Z", "payload_type": "tool_batch.effect.terminal", "payload": {"call_id": "mc1", "outcome": {"kind": "failed", "error": "exit status 2: lint failed"}}},
    ]:
        fh.write(json.dumps(rec) + "\n")
m_mu, _ = ex_muse.extract_session(mu_p, 1796133603.0)
assert m_mu["meta_version"] == 13 and len(m_mu["failure_evidence"]) == 1, m_mu
assert m_mu["failure_evidence"][0]["command"] == "make lint" and m_mu["failure_evidence"][0]["recovered"] == 0
metas.append(m_mu)

# (f) cursor: failed shell tool
cur_p = os.path.join(work, "cursor", "proj", "agent-transcripts", "cur-d1.jsonl")
os.makedirs(os.path.dirname(cur_p), exist_ok=True)
with open(cur_p, "w", encoding="utf-8") as fh:
    for rec in [
        {"role": "user", "timestamp": "2026-12-01T15:00:00Z", "content": "Run vitest"},
        {"role": "assistant", "timestamp": "2026-12-01T15:00:01Z", "model": "claude-sonnet-4", "content": [
            {"type": "tool_use", "id": "cur1", "name": "run_terminal_cmd", "input": {"command": "npx vitest run"}},
        ]},
        {"role": "user", "timestamp": "2026-12-01T15:00:02Z", "content": [
            {"type": "tool_result", "tool_use_id": "cur1", "is_error": True, "content": "Command exited with code 1"},
        ]},
    ]:
        fh.write(json.dumps(rec) + "\n")
m_cur, _ = ex_cursor.extract_session(cur_p, 1796137202.0)
assert m_cur["meta_version"] == 13 and len(m_cur["failure_evidence"]) == 1, m_cur
assert m_cur["failure_evidence"][0]["command"] == "npx vitest run"
metas.append(m_cur)

# (g) pi: failed bash tool
pi_p = os.path.join(work, "pi", "2026-12-01T16-00-00Z_pi-d1.jsonl")
os.makedirs(os.path.dirname(pi_p), exist_ok=True)
with open(pi_p, "w", encoding="utf-8") as fh:
    for rec in [
        {"type": "session", "id": "pi-d1", "cwd": "/repo/app", "timestamp": "2026-12-01T16:00:00Z"},
        {"type": "model_change", "modelId": "claude-sonnet-4", "timestamp": "2026-12-01T16:00:00Z"},
        {"type": "message", "timestamp": "2026-12-01T16:00:01Z", "message": {
            "role": "assistant", "model": "claude-sonnet-4",
            "content": [{"type": "toolCall", "id": "p1", "name": "bash", "arguments": {"command": "ruff check ."}}],
        }},
        {"type": "message", "timestamp": "2026-12-01T16:00:02Z", "message": {
            "role": "toolResult", "toolCallId": "p1", "toolName": "bash", "isError": True,
            "content": [{"type": "text", "text": "exit status 1: F401 unused import"}],
        }},
    ]:
        fh.write(json.dumps(rec) + "\n")
m_pi, _ = ex_pi.extract_session(pi_p, 1796140802.0)
assert m_pi["meta_version"] == 13 and len(m_pi["failure_evidence"]) == 1, m_pi
assert m_pi["failure_evidence"][0]["command"] == "ruff check ."
metas.append(m_pi)

for m in metas:
    atomic_write_json(os.path.join(meta_dir, safe_key(m["harness"], m["id"]) + ".json"), m)
PYEOF
then
	ok "all 7 extractors emit meta_version 13, redacted failure_evidence, recovery tracking, and Hook Blocked exclusions"
else
	no "all 7 extractors emit meta_version 13, redacted failure_evidence, recovery tracking, and Hook Blocked exclusions"
fi

# 6. debrief aggregate emits failure_evidence and skill_inventory with hook-guard cross-reference.
AGG_OUT="${WORK}/agg.json"
if bash "${DEBRIEF}" aggregate \
	--since 2026-11-01 \
	--cache-dir "${WORK}/e2e-cache" \
	--skills-dir "${WORK}/e2e-skills" \
	--no-github-cache \
	--out "${AGG_OUT}" >/dev/null && \
python3 -B - "${AGG_OUT}" <<'PYEOF'
import json
import sys

agg = json.load(open(sys.argv[1], encoding="utf-8"))
fe = agg.get("failure_evidence")
assert isinstance(fe, dict), fe
assert set(fe) >= {"top", "by_shape_model", "by_skill"}, fe
cmds = {r["command"] for r in fe["top"]}
assert {
    "go test ./internal/reducer",
    "edit_file",
    "pytest tests/test_a.py",
    "cargo test --lib",
    "npm test",
    "make lint",
    "npx vitest run",
    "ruff check .",
} <= cmds, cmds
assert all(r["category"] != "Hook Blocked" for r in fe["top"]), fe["top"]
assert any(k.startswith("agy|") and k.endswith("|gemini-2.5-pro") for k in fe["by_shape_model"]), fe["by_shape_model"]
assert "golang-engineering" in fe["by_skill"], fe["by_skill"]

inv = agg.get("skill_inventory")
assert isinstance(inv, dict) and "golang-engineering" in inv, inv
go_sk = inv["golang-engineering"]
assert go_sk["frontmatter_quality"] == "strong", go_sk
assert go_sk["has_frontmatter"] is True and go_sk["has_trigger_cues"] is True, go_sk
assert go_sk["has_guard_hook"] is True and go_sk["hook_demand_blocks"] == 1, go_sk
PYEOF
then
	ok "debrief aggregate emits failure_evidence rollups and skill_inventory with hook-guard cross-reference"
else
	no "debrief aggregate emits failure_evidence rollups and skill_inventory with hook-guard cross-reference"
fi

echo "PASS test-debrief-evidence: ${PASS} checks green, ${FAIL} failed"
[ "${FAIL}" -eq 0 ]
