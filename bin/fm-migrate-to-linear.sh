#!/usr/bin/env bash
# fm-migrate-to-linear.sh — migrate data/backlog.md to Linear issues.
#
# Usage:
#   fm-migrate-to-linear.sh [--dry-run]
#
# Parses the tasks-axi markdown backlog, creates Linear issues for all
# active and queued items, records the id mapping, and archives the old file.
# Done items are skipped. Hold reasons become comments on the issue.
#
# Requires LINE:AR_API_KEY in the environment and fm-linear.sh on PATH.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
FM_HOME="${FM_HOME:-$(cd "$SCRIPT_DIR/.." && pwd)}"
BACKLOG="$FM_HOME/data/backlog.md"
MIGMAP="$FM_HOME/data/backlog-migration-map.json"
ARCHIVE="$FM_HOME/data/backlog.md.archived-$(date +%Y-%m-%d)"
LINEAR_HELPER="$SCRIPT_DIR/fm-linear.sh"

DRY_RUN=false
if [ "${1:-}" = "--dry-run" ]; then
  DRY_RUN=true
  shift
fi

if [ ! -f "$BACKLOG" ]; then
  echo "No backlog found at $BACKLOG" >&2
  exit 1
fi

if [ ! -x "$LINEAR_HELPER" ]; then
  echo "fm-linear.sh not found or not executable at $LINEAR_HELPER" >&2
  exit 1
fi

# Parse the backlog into JSON — a list of tasks with metadata.
parse_backlog() {
  python3 - "$BACKLOG" <<'PYEOF'
import sys, json, re

backlog_path = sys.argv[1]
with open(backlog_path) as f:
    lines = f.readlines()

tasks = []
current_section = ""
current_task = None
collecting_body = False
body_lines = []

for line in lines:
    # Section headers
    if line.startswith("## "):
        current_section = line[3:].strip()
        continue

    # Done items — skip, but flush any pending task first
    if line.startswith("- [x]"):
        if current_task:
            current_task["body"] = "\n".join(body_lines).strip()
            tasks.append(current_task)
        collecting_body = False
        current_task = None
        body_lines = []
        continue

    # Active item
    m = re.match(r'^- \[ \] (\S+) - (.+?)(?: \(repo: (\S+)\))?(?: \(kind: (\S+)\))?(?: \(since (\S+)\))?\s*$', line)
    if m:
        # Flush previous
        if current_task:
            current_task["body"] = "\n".join(body_lines).strip()
            tasks.append(current_task)

        task_id = m.group(1)
        title = m.group(2).strip()
        repo = m.group(3) or ""
        kind = m.group(4) or ""
        since = m.group(5) or ""

        # Strip hold tags from title
        hold_match = re.search(r'\((hold(?:-kind)?):\s*([^)]+)\)', title)
        hold_reason = ""
        hold_kind = ""
        if hold_match and hold_match.group(1) == "hold":
            hold_reason = hold_match.group(2)
            title = re.sub(r'\s*\(hold:\s*[^)]+\)', '', title).strip()

        hk_match = re.search(r'\(hold-kind:\s*([^)]+)\)', title)
        if hk_match:
            hold_kind = hk_match.group(1)
            title = re.sub(r'\s*\(hold-kind:\s*[^)]+\)', '', title).strip()

        # Strip any remaining metadata parentheticals (repo, kind, since)
        # that the regex couldn't separate due to trailing holds
        title = re.sub(r'\s*\((?:repo|kind|since)[\s:]+[^)]+\)', '', title).strip()
        current_task = {
            "id": task_id,
            "title": title,
            "section": current_section,
            "repo": repo,
            "kind": kind,
            "since": since,
            "hold_reason": hold_reason,
            "hold_kind": hold_kind,
            "body": "",
        }
        body_lines = []
        collecting_body = True
        continue

    # Continuation lines (body or metadata)
    if collecting_body and current_task and line.strip():
        stripped = line.strip()
        # Capture decision metadata
        if re.match(r'^(Origin|Decision key|State):', stripped):
            body_lines.append(stripped)
        elif not stripped.startswith(("(")):
            body_lines.append(stripped)

# Flush last
if current_task:
    current_task["body"] = "\n".join(body_lines).strip()
    tasks.append(current_task)

print(json.dumps(tasks, indent=2))
PYEOF
}

# Map backlog section to Linear state
map_state() {
  case "${1:-}" in
    "In flight") printf 'in_progress';;
    "Queued")    printf 'todo';;
    *)           printf 'backlog';;
  esac
}

echo "=== Backlog Migration to Linear ==="
echo ""

tasks_json=$(parse_backlog)
task_count=$(printf '%s\n' "$tasks_json" | python3 -c "import sys,json; print(len(json.load(sys.stdin)))")

if [ "$task_count" -eq 0 ]; then
  echo "No active items to migrate."
  exit 0
fi

echo "Found $task_count items to migrate."
echo ""

if $DRY_RUN; then
  echo "--- DRY RUN (no issues created) ---"
  printf '%s\n' "$tasks_json" | python3 -c "
import sys,json
for t in json.load(sys.stdin):
    print(f'  [{t[\"section\"]}] {t[\"id\"]}: {t[\"title\"]}')
    if t.get('hold_reason'):
        print(f'    HOLD: {t[\"hold_reason\"]}')
    if t.get('body'):
        for bl in t['body'].split('\n')[:2]:
            print(f'    | {bl}')
"
  exit 0
fi

# Create issues
mapping='{}'
errors=0
created=0

printf '%s\n' "$tasks_json" | python3 -c "
import sys,json
tasks = json.load(sys.stdin)
for i,t in enumerate(tasks):
    body_escaped = t.get(\"body\",\"\").replace('\\n', '\\\\n').replace('\\t', '\\\\t')
    print(f'{i}\\t{t[\"id\"]}\\t{t[\"title\"]}\\t{body_escaped}\\t{t[\"section\"]}\\t{t.get(\"hold_reason\",\"\")}')
" | while IFS=$'\t' read -r idx task_id title body section hold_reason; do
  linear_state=$(map_state "$section")
  
  echo -n "  [$((idx + 1))/$task_count] $task_id → "
  
  # Build description
  # shellcheck disable=SC1003
  body=$(printf '%s\n' "$body" | sed 's/\\n/\'$'\n''/g; s/\\t/\t/g')
  desc="Migrated from firstmate backlog.\n\n"
  if [ -n "$body" ]; then
    desc="${desc}${body}\n\n"
  fi
  desc="${desc}---\nOriginal backlog ID: $task_id\nSection: $section"
  
  result=$("$LINEAR_HELPER" create "$title" "$desc" 2>&1) || {
    echo "ERROR"
    echo "    $result" >&2
    errors=$((errors + 1))
    continue
  }
  
  linear_id=$(printf '%s\n' "$result" | python3 -c "import sys,json; print(json.load(sys.stdin).get('id',''))" 2>/dev/null)
  linear_ident=$(printf '%s\n' "$result" | python3 -c "import sys,json; print(json.load(sys.stdin).get('identifier',''))" 2>/dev/null)
  
  if [ -z "$linear_id" ]; then
    echo "ERROR (no id)"
    errors=$((errors + 1))
    continue
  fi
  
  echo -n "$linear_ident "
  
  # Transition to correct state
  "$LINEAR_HELPER" status "$linear_id" "$linear_state" >/dev/null 2>&1 || true
  
  # Add hold comment if held
  if [ -n "$hold_reason" ]; then
    "$LINEAR_HELPER" comment "$linear_id" "🚫 **On hold:** $hold_reason" >/dev/null 2>&1 || true
    echo -n "[hold] "
  fi
  
  echo "✓"
  created=$((created + 1))
done

echo ""
echo "Created: $created, Errors: $errors"

if [ "$errors" -gt 0 ]; then
  echo "Some items failed — check output above. The mapping file was NOT updated."
  exit 1
fi

# Build mapping by querying Linear for all non-done issues
echo ""
echo "Building migration map..."
map_json=$("$LINEAR_HELPER" list 2>/dev/null | python3 -c "
import sys,json
issues = json.load(sys.stdin)
# We need to match titles — the mapping is approximate since we don't
# store the original task_id in Linear. For now, output a simple index.
print(json.dumps([{'identifier': i['identifier'], 'title': i['title'], 'url': i['url']} for i in issues], indent=2))
")

printf '%s\n' "$map_json" > "$MIGMAP"
echo "Migration map written to $MIGMAP"

# Archive old backlog
cp "$BACKLOG" "$ARCHIVE"
echo "Original backlog archived to $ARCHIVE"

echo ""
echo "=== Migration complete ==="
echo "Verify at https://linear.app/xandria-wiki/board"
echo "Then set config/backlog-backend to 'linear' to activate."