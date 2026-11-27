#!/usr/bin/env bash
# tmux-window.sh: sourced library of tmux window helpers shared by
# claude-session-picker and task: find, create, show and review windows by
# exact name. Never sets shell options or exits the caller; functions return
# non-zero (with a reason on stderr) instead.

TASK_TMUX="${TASK_TMUX:-tmux}"
REVIEW_WINDOWS_SCRIPT="${REVIEW_WINDOWS_SCRIPT:-$HOME/.claude/skills/review-locally/scripts/open-review-windows.sh}"

# Shows <message> in the tmux status line as literal text: display-message
# expands formats, so every '#' is doubled.
display_literal_message() {
  "$TASK_TMUX" display-message "${1//#/##}"
}

# Window-name suffix per kind of window.
window_suffix() {
  case "$1" in
    shell)  echo sh ;;
    nvim)   echo nvim ;;
    review) echo review ;;
    *)      return 1 ;;
  esac
}

# Prints the id of the window named exactly $2 in session $1, else nothing.
# Selecting by id matters: a '.' in a name target is read as a pane separator.
find_window_id() {
  local sess="$1" name="$2" windows window_id window_name
  windows="$("$TASK_TMUX" list-windows -t "$sess" -F '#{window_id} #{window_name}')" || return 1
  while read -r window_id window_name; do
    if [ "$window_name" = "$name" ]; then
      printf '%s' "$window_id"
      return 0
    fi
  done <<<"$windows"
}

# Creates the window in the background and prints its id.
create_window() {
  local kind="$1" sess="$2" name="$3" cwd="$4"
  local -a command=()
  [ "$kind" != nvim ] || command=('nvim .')
  "$TASK_TMUX" new-window -d -P -F '#{window_id}' -t "$sess:" -n "$name" -c "$cwd" \
    ${command[@]+"${command[@]}"}
}

# Finds or creates the window; prints its id.
ensure_window() {
  local kind="$1" sess="$2" name="$3" cwd="$4" window_id
  window_id="$(find_window_id "$sess" "$name")" \
    || { echo "tmux list-windows failed for session $sess" >&2; return 1; }
  if [ -z "$window_id" ]; then
    window_id="$(create_window "$kind" "$sess" "$name" "$cwd")" \
      || { echo "tmux new-window failed for $name" >&2; return 1; }
  fi
  printf '%s' "$window_id"
}

# Switches the client to session $1 and selects window id $2 ($3 is its name,
# for the error message).
show_window() {
  local sess="$1" window_id="$2" name="$3"
  "$TASK_TMUX" switch-client -t "$sess" \
    || { echo "tmux switch-client failed for session $sess" >&2; return 1; }
  "$TASK_TMUX" select-window -t "$window_id" \
    || { echo "tmux select-window failed for $name" >&2; return 1; }
}

# Opens a shell or nvim window at $4 and shows it.
open_plain_window() {
  local kind="$1" sess="$2" name="$3" cwd="$4" window_id
  window_id="$(ensure_window "$kind" "$sess" "$name" "$cwd")" || return 1
  show_window "$sess" "$window_id" "$name"
}

# Delegates to the review-locally script: session $1, window name $2, focus $3.
open_review_window() {
  bash "$REVIEW_WINDOWS_SCRIPT" --session "$1" --name "$2" --focus "$3"
}
