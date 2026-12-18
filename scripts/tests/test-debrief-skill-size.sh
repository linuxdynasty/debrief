#!/usr/bin/env bash
# Hermetic guard: skills/debrief/SKILL.md stays <= 15,000 bytes (compaction-safe),
# every references/*.md link exists, and frontmatter stays strong with trigger cues.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SKILL_FILE="${ROOT}/skills/debrief/SKILL.md"
PASS=0
FAIL=0

ok() { printf 'ok - %s\n' "$1"; PASS=$((PASS + 1)); }
no() { printf 'not ok - %s\n' "$1"; FAIL=$((FAIL + 1)); }

# 1. Byte budget <= 15,000 bytes.
bytes="$(wc -c < "${SKILL_FILE}" | tr -d ' ')"
if [ "${bytes}" -le 15000 ] && [ "${bytes}" -ge 1500 ]; then
  ok "skills/debrief/SKILL.md fits compaction-safe budget (${bytes} <= 15000 bytes)"
else
  no "skills/debrief/SKILL.md byte size out of bounds (${bytes} bytes, limit 15000)"
fi

# 2. Every references/*.md link resolves and frontmatter remains strong.
if python3 - "${ROOT}" <<'PY'; then
import os, re, sys
root = sys.argv[1]
sys.path.insert(0, os.path.join(root, "scripts", "lib"))
from debrief_evidence import load_skill_inventory

skill_md = os.path.join(root, "skills", "debrief", "SKILL.md")
with open(skill_md, encoding="utf-8") as fh:
    body = fh.read()

refs = sorted(set(re.findall(r"references/[A-Za-z0-9._-]+\.md", body)))
assert len(refs) >= 2, f"expected >=2 reference links, got {refs}"
for rel in refs:
    full = os.path.join(root, "skills", "debrief", rel)
    assert os.path.isfile(full) and os.path.getsize(full) > 200, f"missing/empty ref: {full}"

inv = load_skill_inventory(skills_dirs=[os.path.join(root, "skills")])
assert "debrief" in inv, inv
entry = inv["debrief"]
assert entry["frontmatter_quality"] == "strong", entry
assert entry["has_trigger_cues"] is True, entry
PY
  ok "references/*.md links resolve and SKILL.md frontmatter remains strong with trigger cues"
else
  no "references/*.md links resolve and SKILL.md frontmatter remains strong with trigger cues"
fi

echo "PASS test-debrief-skill-size: ${PASS} passed, ${FAIL} failed"
[ "${FAIL}" -eq 0 ]
