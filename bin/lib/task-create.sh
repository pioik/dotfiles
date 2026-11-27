# task-create.sh: the interactive `task create` flow. Sourced by bin/task and
# bin/task-test; sets no shell options. Needs task-screen.sh and cmd_new.
#
# create_dispatch <expect-key> <dir>... decides what to start and prints the
# `task new` argv, one argument per line (repo dirs never contain newlines).
# It prints nothing and returns 1 when the user backs out of the meta screen,
# and prints nothing (returning 0) for an empty expect key.
# Tests override create_meta_screen to stub the terminal screen.

CREATE_QUICK_KEY='alt-enter'
CREATE_DIRS_BIN="${CREATE_DIRS_BIN:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/sessionizer-dirs}"
TASK_FZF="${TASK_FZF:-fzf}"
CREATE_DEFAULT_STATE='medium|'
CREATE_QUICK_PRIO='low'
CREATE_QUICK_TAGS='scratch'
FZF_NO_MATCH_STATUS=1
FZF_INTERRUPTED_STATUS=130

create_meta_screen() {
  screen_run meta "$1" "$CREATE_DEFAULT_STATE" start
}

# create_header <dir>...: "new session · <basename>, <basename>".
create_header() {
  local names=() dir joined
  for dir in "$@"; do
    names+=("$(basename "$dir")")
  done
  joined="$(printf '%s, ' "${names[@]}")"
  printf 'new session · %s\n' "${joined%, }"
}

create_dispatch() {
  local key="$1" state
  shift
  case "$key" in
    "$CREATE_QUICK_KEY")
      printf '%s\n' new --prio "$CREATE_QUICK_PRIO" --tags "$CREATE_QUICK_TAGS" "$@"
      ;;
    enter)
      state="$(create_meta_screen "$(create_header "$@")")" || return 1
      if [ -n "${state#*|}" ]; then
        printf '%s\n' new --prio "${state%%|*}" --tags "${state#*|}" "$@"
      else
        printf '%s\n' new --prio "${state%%|*}" "$@"
      fi
      ;;
  esac
}

# create_pick: runs fzf over the candidate dirs; prints the expect key, then
# the chosen dirs. Returns fzf's status.
create_pick() {
  # Process substitution, not a pipe: with pipefail a lister killed by SIGPIPE
  # (the user picked before it finished) must not mask fzf's own status.
  "$TASK_FZF" --multi --expect="$CREATE_QUICK_KEY,enter" \
    --prompt 'new task> ' --header "⏎ details  $CREATE_QUICK_KEY scratch  tab mark" \
    < <("$CREATE_DIRS_BIN")
}

cmd_create() {
  local output status=0 lines=() argv=() dispatched
  output="$(create_pick)" || status=$?
  case "$status" in
    0) ;;
    "$FZF_NO_MATCH_STATUS" | "$FZF_INTERRUPTED_STATUS") return 0 ;;
    *) die "fzf failed with status $status" ;;
  esac
  mapfile -t lines <<<"$output"
  [ "${#lines[@]}" -ge 2 ] || return 0
  dispatched="$(create_dispatch "${lines[@]}")" || return 0
  [ -n "$dispatched" ] || return 0
  mapfile -t argv <<<"$dispatched"
  cmd_new "${argv[@]:1}"
}
