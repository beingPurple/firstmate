# shellcheck shell=bash
# Shared tasks-axi backend selection and compatibility probe for bootstrap,
# teardown, and secondmate backlog handoff.
# Usage: . bin/fm-tasks-axi-lib.sh
# Compatible means tasks-axi --version reports 0.1.1 or newer,
# `tasks-axi update --help` exposes --archive-body for recoverable note rewrites,
# and `tasks-axi mv --help` exposes [<id>...] for atomic multi-ID moves required
# by secondmate handoffs (introduced in tasks-axi 0.2.2).
# `config/backlog-backend=manual` opts out of tasks-axi for routine firstmate
# backlog mutations, but validated secondmate handoffs always use `tasks-axi mv`.
# Absent or any other value keeps the default tasks-axi backend path, falling
# back to manual mutation when the tool is not compatible.

fm_tasks_axi_version_parts() {
  local output
  command -v tasks-axi >/dev/null 2>&1 || return 1
  output=$(tasks-axi --version 2>/dev/null) || return 1
  printf '%s\n' "$output" |
    sed -n 's/.*\([0-9][0-9]*\)\.\([0-9][0-9]*\)\.\([0-9][0-9]*\).*/\1 \2 \3/p' |
    head -1
}

fm_tasks_axi_compatible() {
  local parts major minor patch rest
  parts=$(fm_tasks_axi_version_parts) || return 1
  [ -n "$parts" ] || return 1
  major=${parts%% *}
  rest=${parts#* }
  minor=${rest%% *}
  patch=${rest##* }

  if [ "$major" -gt 0 ] ||
    { [ "$major" -eq 0 ] && [ "$minor" -gt 1 ]; } ||
    { [ "$major" -eq 0 ] && [ "$minor" -eq 1 ] && [ "$patch" -ge 1 ]; }; then
    fm_tasks_axi_update_has_archive_body && fm_tasks_axi_mv_has_multi_id
    return $?
  fi
  return 1
}

fm_tasks_axi_update_has_archive_body() {
  local output
  command -v tasks-axi >/dev/null 2>&1 || return 1
  output=$(tasks-axi update --help 2>&1) || return 1
  printf '%s\n' "$output" | grep -F -- '--archive-body' >/dev/null
}

fm_tasks_axi_mv_has_multi_id() {
  local output
  command -v tasks-axi >/dev/null 2>&1 || return 1
  output=$(tasks-axi mv --help 2>&1) || return 1
  printf '%s\n' "$output" | grep -F -- '[<id>...]' >/dev/null
}

fm_backlog_backend_value() {
  local config_dir=$1 backend_file value
  backend_file="$config_dir/backlog-backend"
  if [ -f "$backend_file" ]; then
    value=$(tr -d '[:space:]' < "$backend_file" 2>/dev/null || true)
    [ -n "$value" ] || value=tasks-axi
    printf '%s\n' "$value"
    return 0
  fi
  printf '%s\n' tasks-axi
}

fm_backlog_backend_manual() {
  local config_dir=$1
  [ "$(fm_backlog_backend_value "$config_dir")" = manual ]
}

fm_linear_backend_available() {
  local config_dir=$1
  [ "$(fm_backlog_backend_value "$config_dir")" = linear ] || return 1
  local helper="$SCRIPT_DIR/fm-linear.sh"
  [ -x "$helper" ] || return 1
  "$helper" ping >/dev/null 2>&1
}

fm_tasks_axi_backend_available() {
  local config_dir=$1
  fm_backlog_backend_manual "$config_dir" && return 1
  fm_tasks_axi_compatible
}

fm_backlog_done() {
  local task_id=$1 note=${2:-}
  local config_dir="${FM_HOME:-$HOME/.firstmate}/config"
  if fm_linear_backend_available "$config_dir"; then
    "$SCRIPT_DIR/fm-linear.sh" status "$task_id" done
  else
    tasks-axi done "$task_id" ${note:+--note "$note"} --file="$FM_HOME/data/backlog.md"
  fi
}

fm_backlog_list() {
  local config_dir="${FM_HOME:-$HOME/.firstmate}/config"
  if fm_linear_backend_available "$config_dir"; then
    "$SCRIPT_DIR/fm-linear.sh" list
  else
    tasks-axi list --file "$FM_HOME/data/backlog.md" --limit "${BACKLOG_LIMIT:-50}"
  fi
}

fm_backlog_create() {
  local title=$1 body=${2:-}
  local config_dir="${FM_HOME:-$HOME/.firstmate}/config"
  if fm_linear_backend_available "$config_dir"; then
    "$SCRIPT_DIR/fm-linear.sh" create "$title" "$body"
  else
    tasks-axi add "$title" --file="$FM_HOME/data/backlog.md" ${body:+--body "$body"}
  fi
}
