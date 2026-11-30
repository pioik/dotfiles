#!/usr/bin/env bash
# task-ls.sh: sourced library behind `task ls`. Merges the task manifests with
# the Claude state files (written by claude-session-hook) and the live tmux
# panes in a single jq run. Never sets shell options or exits the caller;
# functions return non-zero instead.

# shellcheck source=task-manifest.sh
source "${BASH_SOURCE[0]%/*}/task-manifest.sh"

TASK_TMUX="${TASK_TMUX:-tmux}"
SNIPPET_MAX_LENGTH=60
STATE_SESSION_ID_PATTERN='^[A-Za-z0-9_-]+$'
# A command run with the id of each ephemeral manifest ls_json archives;
# none by default.
LS_ON_ARCHIVE="${LS_ON_ARCHIVE:-}"

# jq helper: the manifest's repo keys, primary first, then insertion order.
JQ_REPO_KEYS='def repo_keys: .primary as $primary
  | ([$primary | select(. != null)] + ((.repos // {}) | keys_unsorted | map(select(. != $primary))));'

# One line per manifest or live session: "archive\t<id>" for an ephemeral
# manifest whose pane is gone, else "row\t<json>". A manifest is live when the
# state file of its session_id names a pane tmux still lists. $prune is true
# only when tmux listed its panes: without it nothing is archived, and with it
# also "prune\t<session-id>" for a state file whose pane is gone and whose
# session no manifest links (linked ones feed dormant rows).
LS_FILTER="$JQ_REPO_KEYS"'
def flat: tostring | gsub("\\s+"; " ") | sub("^ "; "") | sub(" $"; "");
def snippet: ((.prompt // "") | flat) as $prompt
  | (if $prompt != "" then $prompt else ((.message // "") | flat) end) | .[0:$max];
def pane_live($live): (.pane // "") as $pane | $pane != "" and any($live[]; . == $pane);
($panes | split("\n") | map(select(. != ""))) as $live
| ($states | map(select(.session_id != null)) | INDEX(.session_id)) as $by_session
| ($manifests[0]) as $all
| ([$all[] | (.session_id // empty), (.previous_session_ids // [])[]]) as $registered
| ($all[] | (if .session_id then $by_session[.session_id] else null end) as $state
   | (($state // {}) | pane_live($live)) as $is_live
   | if $prune and .ephemeral == true and ($is_live | not) then "archive\t\(.id)"
     else "row\t" + ({
       id, title: (.title // $state.title // .primary // ""),
       ticket: (.ticket // $state.ticket // ""), prio, tags: (.tags // []),
       state: (if $is_live then ($state.state // "idle") else "dormant" end),
       pane: (if $is_live then $state.pane else "" end), repos: repo_keys,
       snippet: (($state // {}) | snippet), updated_at: ($state.updated_at // .created_at // 0),
       dormant: ($is_live | not), ephemeral: (.ephemeral == true)
     } | tojson) end),
  ($states[] | select($prune and .session_id != null and (pane_live($live) | not)
     and (.session_id as $sid | [$all[] | .session_id] | index($sid) | not))
   | "prune\t\(.session_id)"),
  ($states[] | select((.session_id as $sid | $registered | index($sid) | not) and pane_live($live))
   | "row\t" + ({
       id: "", title: (.title // .project // ""), ticket: (.ticket // ""), prio: "low", tags: [],
       state: (.state // "idle"), pane, repos: [], snippet: snippet, updated_at: (.updated_at // 0),
       dormant: false, ephemeral: false
     } | tojson))'

sessions_dir() {
  printf '%s\n' "${CLAUDE_SESSIONS_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/claude-sessions}"
}

# Prints every Claude state file path, one per line.
state_files() {
  local file
  for file in "$(sessions_dir)"/*.json; do
    [ -f "$file" ] && printf '%s\n' "$file"
  done
  return 0
}

# Concatenates all state files (nothing when there are none, never stdin).
cat_state_files() {
  local files=()
  mapfile -t files < <(state_files)
  cat /dev/null ${files[@]+"${files[@]}"}
}

# The live pane ids; non-zero when tmux could not list them.
tmux_pane_list() {
  "$TASK_TMUX" list-panes -a -F '#{pane_id}' 2>/dev/null
}

live_panes() {
  tmux_pane_list || true
}

# Deletes the state file of <session-id>; ids come from file contents, so only
# plain ones are trusted as a file name.
prune_state_file() {
  [[ "$1" =~ $STATE_SESSION_ID_PATTERN ]] && rm -f "$(sessions_dir)/$1.json"
}

archive_orphaned_ephemeral() {
  if ! manifest_archive "$1"; then
    printf 'task: could not archive %s\n' "$1" >&2
    return 0
  fi
  [ -z "$LS_ON_ARCHIVE" ] || "$LS_ON_ARCHIVE" "$1"
}

# Archives orphaned ephemeral manifests and deletes orphaned state files (only
# when tmux listed its panes, so a tmux hiccup archives and deletes nothing), then prints
# one JSON row per line.
ls_json() {
  local merged kind payload panes prune=true rows=()
  panes="$(tmux_pane_list)" || prune=false
  if ! merged="$("$JQ" -rn --slurpfile manifests <(manifest_all_json) --slurpfile states <(cat_state_files) \
    --arg panes "$panes" --argjson prune "$prune" --argjson max "$SNIPPET_MAX_LENGTH" "$LS_FILTER")"; then
    printf 'task: could not merge manifests with live sessions\n' >&2
    return 1
  fi
  while IFS=$'\t' read -r kind payload; do
    case "$kind" in
      archive) archive_orphaned_ephemeral "$payload" ;;
      row) rows+=("$payload") ;;
      prune) prune_state_file "$payload" || printf 'task: could not delete the state file of %s\n' "$payload" >&2 ;;
    esac
  done <<<"$merged"
  [ "${#rows[@]}" -eq 0 ] || printf '%s\n' "${rows[@]}"
}

# A tiny human table: id, prio letter, state, title.
ls_table() {
  ls_json | "$JQ" -r '[(if .id == "" then "-" else .id end), (.prio[0:1] | ascii_upcase), .state, .title] | @tsv' |
    while IFS=$'\t' read -r id prio state title; do
      printf '%-8s  %s  %-10s  %s\n' "$id" "$prio" "$state" "$title"
    done
}
