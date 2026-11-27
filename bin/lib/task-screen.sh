# task-screen.sh: the letter-key editor screens (priority and tags) and the
# picker filter. Sourced by bin/task and bin/task-test; sets no shell options
# and never exits the caller. State encodings:
#   meta   "<prio>|<tag>,<tag>"      filter "<prio>,<prio>|<tag>,<tag>"
# The key handlers are pure; screen_run is the only code that touches the
# terminal. Needs bash 4.3+ (namerefs, fractional read timeouts).

TASK_TAGS=(feature:f debug:d review:r qrf:q ops:o renovate:n refinement:e setup:s devex:v scratch:x)
SCREEN_PRIO_KEYS=(low:l medium:m high:h)
SCREEN_TTY="${SCREEN_TTY:-/dev/tty}"
SCREEN_CLEAR=$'\e[H\e[2J'
SCREEN_ESC=$'\e'
SCREEN_CLEAR_FILTER_KEY='0'
SCREEN_ESC_DRAIN_TIMEOUT='0.05'
SCREEN_TAG_CELL_WIDTH=16
SCREEN_TAG_COLUMNS=2
SCREEN_TAG_GAP=2
SCREEN_PRIO_MARK_META='●'
SCREEN_MARK_CHECK='✓'
SCREEN_NEEDS_YOU='needs-you'
SCREEN_DEFAULT_ENTER_LABEL='save'

# task_tag_names: the tag names, one per line, in canonical order.
task_tag_names() {
  local entry
  for entry in "${TASK_TAGS[@]}"; do
    printf '%s\n' "${entry%%:*}"
  done
}

# screen_name_for_key <pairs-array-name> <key>: the name mapped to <key>, or nothing.
screen_name_for_key() {
  local -n pairs="$1"
  local entry
  for entry in "${pairs[@]}"; do
    if [ "${entry##*:}" = "$2" ]; then
      printf '%s\n' "${entry%%:*}"
      return 0
    fi
  done
  return 1
}

screen_csv_has() {
  case ",$1," in
    *",$2,"*) return 0 ;;
  esac
  return 1
}

# screen_csv_toggle <pairs-array-name> <csv> <name>: toggles <name> in <csv>,
# printing the result in the canonical order of the pairs array.
screen_csv_toggle() {
  local -n pairs="$1"
  local csv="$2" name="$3" entry item result=''
  for entry in "${pairs[@]}"; do
    item="${entry%%:*}"
    if screen_csv_has "$csv" "$item"; then
      [ "$item" != "$name" ] || continue
    else
      [ "$item" = "$name" ] || continue
    fi
    result+="${result:+,}$item"
  done
  printf '%s\n' "$result"
}

# screen_meta_key <state> <key>: single-select priority, toggled tags.
screen_meta_key() {
  local state="$1" key="$2" prio="${1%%|*}" tags="${1#*|}" name
  if name="$(screen_name_for_key SCREEN_PRIO_KEYS "$key")"; then
    printf '%s|%s\n' "$name" "$tags"
  elif name="$(screen_name_for_key TASK_TAGS "$key")"; then
    printf '%s|%s\n' "$prio" "$(screen_csv_toggle TASK_TAGS "$tags" "$name")"
  else
    printf '%s\n' "$state"
  fi
}

# screen_filter_key <state> <key>: multi-select priorities, toggled tags, 0 clears.
screen_filter_key() {
  local state="$1" key="$2" prios="${1%%|*}" tags="${1#*|}" name
  if [ "$key" = "$SCREEN_CLEAR_FILTER_KEY" ]; then
    printf '|\n'
  elif name="$(screen_name_for_key SCREEN_PRIO_KEYS "$key")"; then
    printf '%s|%s\n' "$(screen_csv_toggle SCREEN_PRIO_KEYS "$prios" "$name")" "$tags"
  elif name="$(screen_name_for_key TASK_TAGS "$key")"; then
    printf '%s|%s\n' "$prios" "$(screen_csv_toggle TASK_TAGS "$tags" "$name")"
  else
    printf '%s\n' "$state"
  fi
}

# screen_known_subset <pairs-array-name> <csv>: the known names of <csv> in
# canonical order; unknown names and duplicates are dropped.
screen_known_subset() {
  local -n pairs="$1"
  local entry result=''
  for entry in "${pairs[@]}"; do
    if screen_csv_has "$2" "${entry%%:*}"; then
      result+="${result:+,}${entry%%:*}"
    fi
  done
  printf '%s\n' "$result"
}

# screen_normalize_filter <raw>: a valid "<prios>|<tags>" filter state. Anything
# but a single line with exactly one "|" becomes the empty filter.
screen_normalize_filter() {
  local raw="$1" separators="${1//[^|]/}"
  if [ "${#separators}" -ne 1 ] || [[ "$raw" == *$'\n'* ]]; then
    printf '|\n'
    return 0
  fi
  printf '%s|%s\n' "$(screen_known_subset SCREEN_PRIO_KEYS "${raw%%|*}")" \
    "$(screen_known_subset TASK_TAGS "${raw#*|}")"
}

# screen_normalize_meta <raw>: a meta state whose prio and tags are all known.
screen_normalize_meta() {
  printf '%s|%s\n' "$(screen_known_subset SCREEN_PRIO_KEYS "${1%%|*}")" \
    "$(screen_known_subset TASK_TAGS "${1#*|}")"
}

# filter_matches <filter-state> <prio> <tags-csv> <state>: exit 0 when the row
# passes. Empty groups match everything; needs-you rows always pass.
filter_matches() {
  local prios="${1%%|*}" tags="${1#*|}" prio="$2" row_tags="$3" tag wanted=()
  [ "$4" = "$SCREEN_NEEDS_YOU" ] && return 0
  if [ -n "$prios" ] && ! screen_csv_has "$prios" "$prio"; then
    return 1
  fi
  [ -n "$tags" ] || return 0
  IFS=',' read -r -a wanted <<<"$tags"
  for tag in "${wanted[@]}"; do
    screen_csv_has "$row_tags" "$tag" && return 0
  done
  return 1
}

# --- rendering --------------------------------------------------------------------

# screen_selected_mark <mode> <kind: prio|tag>: the suffix after a selected name.
screen_selected_mark() {
  if [ "$1" = meta ] && [ "$2" = prio ]; then
    printf ' %s' "$SCREEN_PRIO_MARK_META"
  else
    printf ' %s' "$SCREEN_MARK_CHECK"
  fi
}

screen_render_prios() {
  local mode="$1" prios="${2%%|*}" entry name line=''
  for entry in "${SCREEN_PRIO_KEYS[@]}"; do
    name="${entry%%:*}"
    line+="${line:+   }[${entry##*:}] $name"
    if screen_csv_has "$prios" "$name"; then
      line+="$(screen_selected_mark "$mode" prio)"
    fi
  done
  printf 'prio   %s\n' "$line"
}

# screen_tag_label <mode> <tags-csv> <entry>: "[f] feature ✓" (the tick only when selected).
screen_tag_label() {
  local name="${3%%:*}" label
  label="[${3##*:}] $name"
  if screen_csv_has "$2" "$name"; then
    label+="$(screen_selected_mark "$1" tag)"
  fi
  printf '%s' "$label"
}

# The column is SCREEN_TAG_CELL_WIDTH wide, widening so SCREEN_TAG_GAP spaces
# always follow the longest label (a selected "refinement").
screen_tag_column_width() {
  local width="$SCREEN_TAG_CELL_WIDTH" entry label
  for entry in "${TASK_TAGS[@]}"; do
    label="$(screen_tag_label "$1" "$2" "$entry")"
    [ $((${#label} + SCREEN_TAG_GAP)) -le "$width" ] || width=$((${#label} + SCREEN_TAG_GAP))
  done
  printf '%s' "$width"
}

# Pads by character count: printf's %-Ns pads by bytes and breaks on multibyte marks.
screen_render_tags() {
  local mode="$1" tags="${2#*|}" width first column label line prefix='tags   '
  width="$(screen_tag_column_width "$mode" "$tags")"
  for ((first = 0; first < ${#TASK_TAGS[@]}; first += SCREEN_TAG_COLUMNS)); do
    line=''
    for ((column = first; column < first + SCREEN_TAG_COLUMNS && column < ${#TASK_TAGS[@]}; column++)); do
      label="$(screen_tag_label "$mode" "$tags" "${TASK_TAGS[column]}")"
      line+="$(printf '%s%*s' "$label" $((width - ${#label})) '')"
    done
    printf '%s%s\n' "$prefix" "${line%"${line##*[! ]}"}"
    prefix='       '
  done
}

# screen_render <mode> <header> <state> <enter-label>: one full frame on stdout.
screen_render() {
  local mode="$1" header="$2" state="$3" enter_label="$4" hints
  hints="⏎ $enter_label"
  [ "$mode" != filter ] || hints+="   $SCREEN_CLEAR_FILTER_KEY clear"
  printf '%s\n\n' "${header//[[:cntrl:]]/}"
  screen_render_prios "$mode" "$state"
  printf '\n'
  screen_render_tags "$mode" "$state"
  printf '\n%s   esc back\n' "$hints"
}

# screen_draw <mode> <header> <state> <enter-label>: clears and draws on the
# terminal (stderr when there is none) so stdout carries only the final state.
screen_draw() {
  if { : >>"$SCREEN_TTY"; } 2>/dev/null; then
    { printf '%s' "$SCREEN_CLEAR"; screen_render "$@"; } >>"$SCREEN_TTY"
  else
    { printf '%s' "$SCREEN_CLEAR"; screen_render "$@"; } >&2
  fi
}

# Swallows the rest of an escape sequence (arrow keys etc.) after a lone ESC.
screen_drain_escape_sequence() {
  while IFS= read -rsn1 -t "$SCREEN_ESC_DRAIN_TIMEOUT" _; do :; done
}

# screen_run <meta|filter> <header> <initial-state> [<enter-label>]: the key
# loop. Prints the final state on enter; returns 1 on esc or end of input.
screen_run() {
  local mode="$1" header="$2" state="$3" enter_label="${4:-$SCREEN_DEFAULT_ENTER_LABEL}" key
  while true; do
    screen_draw "$mode" "$header" "$state" "$enter_label"
    IFS= read -rsn1 key || return 1
    case "$key" in
      '') printf '%s\n' "$state"; return 0 ;;
      "$SCREEN_ESC") screen_drain_escape_sequence; return 1 ;;
    esac
    state="$(screen_"${mode}"_key "$state" "$key")"
  done
}
