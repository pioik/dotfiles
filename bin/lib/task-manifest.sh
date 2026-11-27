#!/usr/bin/env bash
# task-manifest.sh: sourced library for per-task JSON manifests. bin/task is
# the only writer. Never sets shell options or exits the caller; functions
# return non-zero instead.
#
# Layout: <dir>/<id>.json (active), <dir>/archive/<id>.json, <dir>/.lock.<id>

JQ="${JQ:-/usr/bin/jq}"
LOCK_WAIT_SECONDS=2
LOCK_STALE_SECONDS=10
LOCK_SPIN_SECONDS=0.05
LOCK_SPIN_ATTEMPTS=40 # LOCK_WAIT_SECONDS / LOCK_SPIN_SECONDS
ID_PREFIX="t-"
ID_RANDOM_BYTES=3
DEFAULT_PRIO="medium"
ARCHIVE_SUBDIR="archive"

manifest_dir() {
  printf '%s\n' "${CLAUDE_TASKS_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/claude-tasks}"
}

manifest_path() {
  printf '%s/%s.json\n' "$(manifest_dir)" "$1"
}

manifest_exists() {
  [ -f "$(manifest_path "$1")" ] ||
    [ -f "$(manifest_dir)/$ARCHIVE_SUBDIR/$1.json" ]
}

manifest_new_id() {
  local candidate
  while true; do
    candidate="$ID_PREFIX$(od -An -tx1 -N"$ID_RANDOM_BYTES" /dev/urandom | tr -d ' \n')"
    manifest_exists "$candidate" || break
  done
  printf '%s\n' "$candidate"
}

repo_key() {
  local trimmed="${1%/}"
  printf '%s\n' "${trimmed##*/}"
}

# Prints the mtime of a path in epoch seconds (GNU stat first, BSD fallback).
path_mtime() {
  stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null
}

lock_is_stale() {
  local lock_dir="$1" mtime
  mtime="$(path_mtime "$lock_dir")" || return 1
  [ $(($(date +%s) - mtime)) -gt "$LOCK_STALE_SECONDS" ]
}

# Spins on mkdir for LOCK_WAIT_SECONDS. A stale lock (killed writer) is
# removed once, then acquisition is retried.
manifest_lock() {
  local lock_dir attempt broke_stale=false
  lock_dir="$(manifest_dir)/.lock.$1"
  mkdir -p "$(manifest_dir)" || return 1
  for ((attempt = 0; attempt < LOCK_SPIN_ATTEMPTS; attempt++)); do
    mkdir "$lock_dir" 2>/dev/null && return 0
    if [ "$broke_stale" = false ] && lock_is_stale "$lock_dir"; then
      broke_stale=true
      # Known race: another waiter may re-acquire between the stale check and this rmdir.
      rmdir "$lock_dir" 2>/dev/null
      continue
    fi
    sleep "$LOCK_SPIN_SECONDS"
  done
  printf 'manifest %s is locked (%s)\n' "$1" "$lock_dir" >&2
  return 1
}

manifest_unlock() {
  rmdir "$(manifest_dir)/.lock.$1" 2>/dev/null
  return 0
}

# Writes stdin to <path> via a temp file in the same dir, then mv.
atomic_write() {
  local target="$1" temp
  temp="$(mktemp "$target.tmp.XXXXXX")" || return 1
  if cat >"$temp" && mv "$temp" "$target"; then
    return 0
  fi
  rm -f "$temp"
  return 1
}

manifest_get() {
  local id="$1" filter="$2" file
  file="$(manifest_path "$id")"
  if [ ! -f "$file" ]; then
    printf 'manifest %s not found\n' "$id" >&2
    return 1
  fi
  "$JQ" -r "$filter" "$file"
}

# manifest_update <id> <jq-filter> [jq args...]: applies the filter under the
# lock. The existing file is only replaced when jq succeeds.
manifest_update() {
  local id="$1" filter="$2" file output status=0
  shift 2
  file="$(manifest_path "$id")"
  if [ ! -f "$file" ]; then
    printf 'manifest %s not found\n' "$id" >&2
    return 1
  fi
  manifest_lock "$id" || return 1
  if output="$("$JQ" "$@" "$filter" "$file")"; then
    printf '%s\n' "$output" | atomic_write "$file" || status=1
  else
    status=1
  fi
  manifest_unlock "$id"
  return "$status"
}

manifest_set() {
  local id="$1" path="$2" value="$3"
  if [[ "$path" != .* ]]; then
    printf 'manifest_set: path must start with ".": %s\n' "$path" >&2
    return 1
  fi
  manifest_update "$id" "$path = \$v" --argjson v "$value"
}

manifest_create() {
  local id="$1" first_key main_dir key repos_json='{}'
  shift
  if manifest_exists "$id"; then
    printf 'manifest %s already exists\n' "$id" >&2
    return 1
  fi
  first_key="$(repo_key "$1")"
  for main_dir in "$@"; do
    key="$(repo_key "$main_dir")"
    repos_json="$("$JQ" -c --arg key "$key" --arg main "${main_dir%/}" \
      '.[$key] = {main: $main, worktree: null}' <<<"$repos_json")" || return 1
  done
  mkdir -p "$(manifest_dir)" || return 1
  "$JQ" -n --arg id "$id" --arg prio "$DEFAULT_PRIO" --arg primary "$first_key" \
    --argjson repos "$repos_json" --argjson now "$(date +%s)" \
    '{id: $id, prio: $prio, tags: [], tmux_session: $id, repos: $repos,
      primary: $primary, previous_session_ids: [], owns_tmux_session: true,
      ephemeral: false, created_at: $now, parked: false}' |
    atomic_write "$(manifest_path "$id")"
}

manifest_add_repo() {
  local id="$1" main_dir="$2"
  manifest_update "$id" '.repos[$key] //= {main: $main, worktree: null}' \
    --arg key "$(repo_key "$main_dir")" --arg main "${main_dir%/}"
}

manifest_link_session() {
  local id="$1" session_id="$2" launch_dir="$3"
  manifest_update "$id" '
    (.session_id // null) as $old
    | (if $old != null and $old != $sid and (.previous_session_ids | index($old) | not)
       then .previous_session_ids += [$old] else . end)
    | .session_id = $sid
    | (if (.launch_dir // "") == "" then .launch_dir = $dir else . end)' \
    --arg sid "$session_id" --arg dir "$launch_dir"
}

manifest_archive() {
  local archive_dir
  archive_dir="$(manifest_dir)/$ARCHIVE_SUBDIR"
  mkdir -p "$archive_dir" || return 1
  mv "$(manifest_path "$1")" "$archive_dir/$1.json"
}

manifest_ids() {
  local file
  for file in "$(manifest_dir)"/*.json; do
    [ -e "$file" ] || continue
    file="${file##*/}"
    printf '%s\n' "${file%.json}"
  done
}

manifest_find_by_session() {
  local id
  for id in $(manifest_ids); do
    if [ "$(manifest_get "$id" '.session_id // empty' 2>/dev/null)" = "$1" ]; then
      printf '%s\n' "$id"
      return 0
    fi
  done
  return 0
}

manifest_all_json() {
  local files=() id
  for id in $(manifest_ids); do
    files+=("$(manifest_path "$id")")
  done
  if [ "${#files[@]}" -eq 0 ]; then
    printf '[]\n'
    return 0
  fi
  "$JQ" -s '.' "${files[@]}"
}
