#!/usr/bin/env bash
# fm-linear.sh — Linear GraphQL API wrapper for firstmate backlog operations.
#
# Requires LINEAR_API_KEY in the environment (read from firstmate's .env).
# All output is JSON; use --raw for plain-text issue identifiers.
#
# Usage:
#   fm-linear.sh ping                        — verify auth (exit 0 = ok)
#   fm-linear.sh list [status]               — list issues, optionally filtered
#   fm-linear.sh create <title> <body>       — create issue in Backlog
#   fm-linear.sh status <issue-id> <state>   — transition: backlog|todo|in_progress|done|canceled
#   fm-linear.sh comment <issue-id> <body>   — add a comment
#   fm-linear.sh get <issue-id>              — fetch a single issue
#
# State mapping (tasks-axi → Linear):
#   todo        → Todo (unstarted)
#   in_progress → In Progress (started)
#   done        → Done (completed)
#   hold        → Adds "blocked" comment, stays in current state
#   canceled    → Canceled
#   backlog     → Backlog

set -euo pipefail

# ---------------------------------------------------------------------------
# Configuration — resolved once at load
# ---------------------------------------------------------------------------

LINEAR_API_URL="${LINEAR_API_URL:-https://api.linear.app/graphql}"
# shellcheck disable=SC2034
LINEAR_TEAM_ID="${LINEAR_TEAM_ID:-6474fcac-a023-415b-80f5-6612e5ef46ea}"
# Workflow state IDs for the Xandria team.
_linear_state_id() {
  case "${1:-}" in
    backlog)    printf '9c0fdc16-180a-4f78-b649-cd30615cca7d';;
    todo)       printf 'ea6fe748-443a-4fcd-8273-0309f262978a';;
    in_progress) printf '70472076-3678-4412-bde2-5180b54c7dae';;
    done)       printf 'e6e91bea-5aef-4910-bb77-10641dd6b2d5';;
    canceled)   printf '688c007f-267b-44bf-bdae-6184c93f1033';;
    *)          return 1;;
  esac
}
# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

_linear_die() { printf '{"error":"%s"}\n' "$1" >&2; exit 1; }

_linear_graphql() {
  local query="$1"
  if [ -z "${LINEAR_API_KEY:-}" ]; then
    _linear_die "LINEAR_API_KEY not set in environment"
  fi
  curl -sS --max-time 30 \
    -X POST "$LINEAR_API_URL" \
    -H "Authorization: $LINEAR_API_KEY" \
    -H "Content-Type: application/json" \
    -d "{\"query\": $(printf '%s' "$query" | python3 -c 'import sys,json; print(json.dumps(sys.stdin.read()))')}"
}

_linear_extract() {
  # Extract a JSON path with python3 for reliability.
  local json="$1" path="$2"
  printf '%s\n' "$json" | python3 -c "
import sys,json
d=json.load(sys.stdin)
errors=d.get('errors',[])
if errors:
  print(json.dumps({'error': errors[0].get('message','GraphQL error')}))
  sys.exit(1)
try:
  print(json.dumps($path))
except (KeyError,TypeError,IndexError) as e:
  print(json.dumps({'error': str(e)}))
  sys.exit(1)
"
}

# ---------------------------------------------------------------------------
# Commands
# ---------------------------------------------------------------------------

_cmd_ping() {
  local result
  result=$(_linear_graphql '{ viewer { id name } }')
  printf '%s\n' "$result" | python3 -c "
import sys,json
d=json.load(sys.stdin)
if d.get('data',{}).get('viewer'):
  print(json.dumps({'ok':True,'user':d['data']['viewer']['name']}))
  sys.exit(0)
else:
  print(json.dumps({'ok':False,'error':d.get('errors',[{'message':'unknown'}])[0].get('message')}))
  sys.exit(1)
"
}

_cmd_list() {
  local status_filter="$1"
  local state_id state_clause
  if [ -n "$status_filter" ] && [ "$status_filter" != "all" ]; then
    state_id=$(_linear_state_id "$status_filter") || _linear_die "unknown status: $status_filter (valid: backlog todo in_progress done canceled)"
    state_clause="state: { id: { eq: \"$state_id\" } }"
  else
    state_clause=""
  fi

  # Build filter — exclude done/canceled when listing active
  local filter
  if [ -z "$status_filter" ] || [ "$status_filter" = "all" ]; then
    # All issues, newest first
    filter="{}"
  else
    filter="{ $state_clause }"
  fi

  local result query
  query="query ListIssues { issues(first: 50, orderBy: createdAt, filter: $filter) { nodes { id identifier title description state { id name type } labels { nodes { name } } url createdAt } } }"
  result=$(_linear_graphql "$query")
  printf '%s\n' "$result" | python3 -c "
import sys,json
d=json.load(sys.stdin)
if d.get('errors'):
  print(json.dumps({'error': d['errors'][0]['message']}))
  sys.exit(1)
issues=[]
for n in d.get('data',{}).get('issues',{}).get('nodes',[]):
  issues.append({
    'id': n['id'],
    'identifier': n['identifier'],
    'title': n['title'],
    'state': n['state']['name'] if n.get('state') else 'unknown',
    'labels': [l['name'] for l in (n.get('labels',{}).get('nodes') or [])],
    'url': n['url'],
  })
print(json.dumps(issues, indent=2))
"
}

_cmd_create() {
  local title="$1" body="$2"
  local team_id="${LINEAR_TEAM_ID}"
  local state_id
  state_id=$(_linear_state_id backlog) || _linear_die "backlog state not found"

  # Escape for JSON string — python handles it
  # shellcheck disable=SC2154
  query=$(python3 -c "
import json
title = json.dumps('''$title''')
body  = json.dumps('''$body''')
q = f'mutation {{ issueCreate(input: {{ teamId: \"$team_id\" title: {title} description: {body} stateId: \"$state_id\" }}) {{ issue {{ id identifier title url }} success }} }}'
print(q)
")

  local result
  result=$(_linear_graphql "$query")
  printf '%s\n' "$result" | python3 -c "
import sys,json
d=json.load(sys.stdin)
if d.get('errors'):
  print(json.dumps({'error': d['errors'][0]['message']}))
  sys.exit(1)
issue=d['data']['issueCreate']
if not issue['success']:
  print(json.dumps({'error': 'create failed'}))
  sys.exit(1)
i=issue['issue']
print(json.dumps({'id': i['id'], 'identifier': i['identifier'], 'title': i['title'], 'url': i['url']}))
"
}

_cmd_status() {
  local issue_id="$1" new_state="$2"
  local state_id
  state_id=$(_linear_state_id "$new_state") || _linear_die "unknown state: $new_state (valid: backlog todo in_progress done canceled)"

  local query="mutation { issueUpdate(id: \"$issue_id\" input: { stateId: \"$state_id\" }) { issue { id identifier title state { name } } success } }"
  local result
  result=$(_linear_graphql "$query")
  printf '%s\n' "$result" | python3 -c "
import sys,json
d=json.load(sys.stdin)
if d.get('errors'):
  print(json.dumps({'error': d['errors'][0]['message']}))
  sys.exit(1)
u=d['data']['issueUpdate']
if not u['success']:
  print(json.dumps({'error': 'update failed'}))
  sys.exit(1)
i=u['issue']
print(json.dumps({'id': i['id'], 'identifier': i['identifier'], 'state': i['state']['name']}))
"
}

_cmd_comment() {
  local issue_id="$1" body="$2"
  local query
  query=$(python3 -c "
import json
body = json.dumps('''$body''')
q = f'mutation {{ commentCreate(input: {{ issueId: \"$issue_id\" body: {body} }}) {{ comment {{ id body }} success }} }}'
print(q)
")

  local result
  result=$(_linear_graphql "$query")
  printf '%s\n' "$result" | python3 -c "
import sys,json
d=json.load(sys.stdin)
if d.get('errors'):
  print(json.dumps({'error': d['errors'][0]['message']}))
  sys.exit(1)
c=d['data']['commentCreate']
if not c['success']:
  print(json.dumps({'error': 'comment create failed'}))
  sys.exit(1)
print(json.dumps({'id': c['comment']['id'], 'ok': True}))
"
}

_cmd_get() {
  local issue_id="$1"
  local query="query GetIssue { issue(id: \"$issue_id\") { id identifier title description state { id name type } labels { nodes { name } } url createdAt } }"
  local result
  result=$(_linear_graphql "$query")
  printf '%s\n' "$result" | python3 -c "
import sys,json
d=json.load(sys.stdin)
if d.get('errors'):
  print(json.dumps({'error': d['errors'][0]['message']}))
  sys.exit(1)
i=d['data']['issue']
if i is None:
  print(json.dumps({'error': 'not found'}))
  sys.exit(1)
print(json.dumps({
  'id': i['id'],
  'identifier': i['identifier'],
  'title': i['title'],
  'description': i.get('description',''),
  'state': i['state']['name'] if i.get('state') else 'unknown',
  'labels': [l['name'] for l in (i.get('labels',{}).get('nodes') or [])],
  'url': i['url'],
  'createdAt': i['createdAt'],
}))
"
}

# ---------------------------------------------------------------------------
# Dispatch
# ---------------------------------------------------------------------------

usage() {
  cat <<'EOF'
Usage: fm-linear.sh <command> [args...]

Commands:
  ping                        Verify API key and connectivity
  list [status]               List issues (active by default, or filter by state)
  create <title> <body>       Create issue in Backlog
  status <issue-id> <state>   Transition to backlog|todo|in_progress|done|canceled
  comment <issue-id> <body>   Add a comment
  get <issue-id>              Fetch a single issue

Environment:
  LINEAR_API_KEY   Personal API key from Linear Settings → Account → API
  LINEAR_TEAM_ID   Override team UUID (default: Xandria team)
EOF
  exit 0
}

case "${1:-}" in
  ping)    shift; _cmd_ping "$@";;
  list)    _cmd_list "${2:-}";;
  create)  _cmd_create "$2" "${3:-}";;
  status)  _cmd_status "$2" "${3:-}";;
  comment) _cmd_comment "$2" "${3:-}";;
  get)     _cmd_get "$2";;
  -h|--help|help|"") usage;;
  *)       _linear_die "unknown command: ${1:-} (use --help)";;
esac
