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

UNBOUNDED_ARGS=100000
ID_PATTERN='^t-[0-9a-f]{6}$'
# A settable path: .key, ["quoted key"] and [index] segments only, so no
# pipes, commas, alternatives or comments can change what the filter means.
SET_PATH_PATTERN='^(\.[A-Za-z_][A-Za-z0-9_]*|\["[^"\\]*"\]|\[[0-9]+\])+$'

# manifest_require_args <usage> <minimum> <actual> [<maximum>]
manifest_require_args() {
  local usage="$1" minimum="$2" actual="$3" maximum="${4:-$2}"
  if [ "$actual" -ge "$minimum" ] && [ "$actual" -le "$maximum" ]; then
    return 0
  fi
  printf 'usage: %s\n' "$usage" >&2
  return 1
}

manifest_valid_id() {
  if [[ "${1-}" =~ $ID_PATTERN ]]; then
    return 0
  fi
  printf 'invalid manifest id: %s\n' "${1-}" >&2
  return 1
}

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
  manifest_require_args 'manifest_new_id' 0 "$#" || return 1
  local candidate
  while true; do
    candidate="$ID_PREFIX$(od -An -tx1 -N"$ID_RANDOM_BYTES" /dev/urandom | tr -d ' \n')"
    manifest_exists "$candidate" || break
  done
  printf '%s\n' "$candidate"
}

repo_key() {
  manifest_require_args 'repo_key <repo-dir>' 1 "$#" || return 1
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
  if [ ! -d "$(manifest_dir)" ]; then
    printf 'manifest %s not found (no tasks directory)\n' "$1" >&2
    return 1
  fi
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
  manifest_require_args 'manifest_get <id> <jq-filter>' 2 "$#" || return 1
  local id="$1" filter="$2" file
  manifest_valid_id "$id" || return 1
  file="$(manifest_path "$id")"
  if [ ! -f "$file" ]; then
    printf 'manifest %s not found\n' "$id" >&2
    return 1
  fi
  "$JQ" -r "$filter" "$file"
}

# Runs <jq-filter> over the manifest and prints the result only when it is
# exactly one object, so a malformed filter can never replace the manifest
# with a scalar, a fragment or several documents.
manifest_transform() {
  local file="$1" filter="$2"
  shift 2
  "$JQ" "$@" "[ $filter ]
    | if length == 1 and (.[0] | type) == \"object\" then .[0]
      else error(\"manifest filter must yield exactly one object\") end" "$file"
}

# manifest_update <id> <jq-filter> [jq args...]: applies the filter under the
# lock. The file is replaced only when the transform succeeds, and never
# recreated if it was archived while this writer waited for the lock.
manifest_update() {
  manifest_require_args 'manifest_update <id> <jq-filter> [jq-args...]' 2 "$#" "$UNBOUNDED_ARGS" || return 1
  local id="$1" filter="$2" file output status=0
  shift 2
  manifest_valid_id "$id" || return 1
  file="$(manifest_path "$id")"
  manifest_lock "$id" || return 1
  if [ ! -f "$file" ]; then
    printf 'manifest %s not found\n' "$id" >&2
    status=1
  elif output="$(manifest_transform "$file" "$filter" "$@")"; then
    printf '%s\n' "$output" | atomic_write "$file" || status=1
  else
    status=1
  fi
  manifest_unlock "$id"
  return "$status"
}

manifest_set() {
  manifest_require_args 'manifest_set <id> <jq-path> <json-value>' 3 "$#" || return 1
  local id="$1" path="$2" value="$3"
  if ! [[ "$path" =~ $SET_PATH_PATTERN ]]; then
    printf 'manifest_set: unsupported path: %s\n' "$path" >&2
    return 1
  fi
  manifest_update "$id" "($path) = \$v" --argjson v "$value"
}

manifest_create() {
  manifest_require_args 'manifest_create <id> <repo-dir>...' 2 "$#" "$UNBOUNDED_ARGS" || return 1
  local id="$1"
  shift
  manifest_create_with_fields "$id" '{}' "$@"
}

# manifest_create_with_fields <id> <fields-json> <repo-dir>...: like
# manifest_create, with <fields-json> merged over the defaults, so the
# manifest is complete from its first (atomic) write.
manifest_create_with_fields() {
  manifest_require_args 'manifest_create_with_fields <id> <fields-json> <repo-dir>...' 3 "$#" "$UNBOUNDED_ARGS" || return 1
  local id="$1" fields="$2" first_key main_dir key document repos_json='{}'
  shift 2
  manifest_valid_id "$id" || return 1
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
  # Built before anything is written, so bad fields never leave a file behind.
  document="$("$JQ" -n --arg id "$id" --arg prio "$DEFAULT_PRIO" --arg primary "$first_key" \
    --argjson repos "$repos_json" --argjson now "$(date +%s)" --argjson fields "$fields" \
    'if ($fields | type) != "object" then error("manifest fields must be an object") else . end
    | {id: $id, prio: $prio, tags: [], tmux_session: $id, repos: $repos,
      primary: $primary, previous_session_ids: [], owns_tmux_session: true,
      ephemeral: false, created_at: $now, parked: false} + $fields')" || return 1
  mkdir -p "$(manifest_dir)" || return 1
  printf '%s\n' "$document" | atomic_write "$(manifest_path "$id")"
}

manifest_add_repo() {
  manifest_require_args 'manifest_add_repo <id> <repo-dir>' 2 "$#" || return 1
  local id="$1" main_dir="$2"
  manifest_update "$id" '.repos[$key] //= {main: $main, worktree: null}' \
    --arg key "$(repo_key "$main_dir")" --arg main "${main_dir%/}"
}

manifest_link_session() {
  manifest_require_args 'manifest_link_session <id> <session-id> <launch-dir>' 3 "$#" || return 1
  local id="$1" session_id="$2" launch_dir="$3"
  manifest_update "$id" '
    (.session_id // null) as $old
    | (if $old != null and $old != $sid and (.previous_session_ids | index($old) | not)
       then .previous_session_ids += [$old] else . end)
    | .session_id = $sid
    | (if (.launch_dir // "") == "" then .launch_dir = $dir else . end)' \
    --arg sid "$session_id" --arg dir "$launch_dir"
}

# Takes the writers' lock so an in-flight update cannot recreate the file.
manifest_archive() {
  manifest_require_args 'manifest_archive <id>' 1 "$#" || return 1
  local id="$1" archive_dir status=0
  manifest_valid_id "$id" || return 1
  archive_dir="$(manifest_dir)/$ARCHIVE_SUBDIR"
  manifest_lock "$id" || return 1
  if [ ! -f "$(manifest_path "$id")" ]; then
    printf 'manifest %s not found\n' "$id" >&2
    status=1
  else
    mkdir -p "$archive_dir" && mv "$(manifest_path "$id")" "$archive_dir/$id.json" || status=1
  fi
  manifest_unlock "$id"
  return "$status"
}

manifest_ids() {
  manifest_require_args 'manifest_ids' 0 "$#" || return 1
  local file
  for file in "$(manifest_dir)"/*.json; do
    [ -e "$file" ] || continue
    file="${file##*/}"
    printf '%s\n' "${file%.json}"
  done
}

# Prints the id of the first active manifest linked to <session-id>, or
# nothing; one jq run over all of them.
manifest_find_by_session() {
  manifest_require_args 'manifest_find_by_session <session-id>' 1 "$#" || return 1
  local files=() id match
  for id in $(manifest_ids); do
    files+=("$(manifest_path "$id")")
  done
  [ "${#files[@]}" -gt 0 ] || return 0
  match="$("$JQ" -rn --arg sid "$1" \
    'first(inputs | select(.session_id == $sid) | input_filename) // empty' "${files[@]}" 2>/dev/null)" ||
    return 0
  [ -n "$match" ] || return 0
  match="${match##*/}"
  printf '%s\n' "${match%.json}"
}

manifest_all_json() {
  manifest_require_args 'manifest_all_json' 0 "$#" || return 1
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
