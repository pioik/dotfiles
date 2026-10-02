# tmux timer Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Build `~/bin/timer`, a tmux-popup start/pause/finish time tracker backed by timewarrior, and retire the Jira-coupled `tt` script family.

**Architecture:** One bash script holding three layers — state functions that
wrap `timew`, pure formatting helpers, and a render/key loop. A session spans
several timewarrior intervals (pausing closes one, resuming opens the next);
the session is represented by a single state file holding its start timestamp,
and the tag plus annotation are applied to every interval it covers at finish.
A sibling `timer-test` script exercises the non-terminal functions against a
throwaway `TIMEWARRIORDB`.

**Tech Stack:** bash 5 (homebrew, `#!/usr/bin/env bash`), timewarrior 1.10, jq 1.7, tmux `display-popup`.

## Global Constraints

- Spec: `docs/superpowers/specs/2026-09-29-tmux-timer-design.md`.
- Shebang is `#!/usr/bin/env bash`, never `/bin/bash` — macOS `/bin/bash` is 3.2 and has no `mapfile`. Homebrew bash 5.3 is first on `PATH`.
- `set -euo pipefail` at the top of both scripts.
- No magic numbers: seconds-per-hour/minute, the redraw interval and the key codes are `readonly` named constants.
- Under `set -e`, never end a function with a bare `[ cond ] && cmd` — use an `if` block, or a false test becomes a nonzero return that aborts the caller.
- State directory is overridable for tests: `STATE_DIR="${TIMER_STATE_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/timer}"`.
- Timewarrior interval ids rank by recency and shift whenever an interval opens. Collect them and use them within one operation; never persist them.
- `timew export` emits timestamps as `20260929T063758Z`, which jq's `fromdate` cannot read. Every duration calculation uses `def secs: strptime("%Y%m%dT%H%M%SZ") | mktime;`.
- An open (active) interval is exported with **no** `end` key; treat a missing `end` as "now".
- `timew stop` exits 255 when nothing is active, so guard it with `timer_is_active`.
- All code, comments and commit messages in US English. Conventional Commits.
- Commit messages end with: `Co-Authored-By: Claude Opus 5 (1M context) <noreply@anthropic.com>`

---

## File Structure

| File | Responsibility |
|---|---|
| `bin/timer` (create) | The whole tool: state wrappers, formatters, render loop. Sourceable — `main` runs only when executed directly. |
| `bin/timer-test` (create) | Test harness. Points `TIMEWARRIORDB` and `TIMER_STATE_DIR` at a temp dir, sources `bin/timer`, asserts. |
| `.config/tmux/tmux.conf` (modify, line 78) | Replace the `tt` popup binding with the `timer` one. |
| `docs/superpowers/specs/2026-09-29-tmux-timer-design.md` (modify) | Record that the old scripts were unstowed. |

A single script is the right unit here: it is ~200 lines, and every other tool
in `bin/` (`tmux-sessionizer`, `claude-session-picker`) is likewise one file.
Functions stay under ~40 lines each.

---

### Task 1: Test harness and the session state machine

**Files:**
- Create: `bin/timer`
- Create: `bin/timer-test`

**Interfaces:**
- Consumes: nothing.
- Produces: `timer_is_active()` → exit 0 when timewarrior is tracking. `session_is_open()` → exit 0 when the state file exists. `session_state()` → prints `idle`|`running`|`paused`. `session_started_at()` → prints the session's ISO start timestamp. `stop_or_discard_active_interval()` → closes the active interval, discarding it if it is sub-second. `session_start()`, `session_pause()`, `session_resume()`, `session_toggle()` → no output. Globals `STATE_DIR`, `STATE_FILE`.

- [ ] **Step 1: Write the failing test**

Create `bin/timer-test`:

```bash
#!/usr/bin/env bash
# timer-test: exercises bin/timer's non-terminal functions against a throwaway
# timewarrior database, so the suite never touches real tracked time and needs
# no network.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

TEST_ROOT="$(mktemp -d)"
trap 'rm -rf "$TEST_ROOT"' EXIT

export TIMEWARRIORDB="$TEST_ROOT/timewarrior"
export TIMER_STATE_DIR="$TEST_ROOT/state"
mkdir -p "$TIMEWARRIORDB" "$TIMER_STATE_DIR"

failures=0
checks=0

assert_equal() {
  local expected="$1" actual="$2" label="$3"
  checks=$((checks + 1))
  if [ "$expected" = "$actual" ]; then
    printf '  ok   %s\n' "$label"
  else
    printf '  FAIL %s\n         expected: %s\n         actual:   %s\n' \
      "$label" "$expected" "$actual"
    failures=$((failures + 1))
  fi
}

# Fixtures are anchored to fixed times after midnight rather than to offsets
# from now, so that `timew export today` always covers them. A run in the first
# 70 minutes of the day cannot place them in the past, so those tests skip.
readonly EARLIEST_FIXTURE_MINUTES=70
readonly MINUTES_PER_HOUR=60

today_at() {
  date -v"${1}H" -v"${2}M" -v0S '+%Y-%m-%dT%H:%M:%S'
}

minutes_since_midnight() {
  local hours minutes
  hours="$(date '+%H')"
  minutes="$(date '+%M')"
  echo $((10#$hours * MINUTES_PER_HOUR + 10#$minutes))
}

# Fixtures at fixed clock times need the day to have advanced past them.
skip_unless_clock_past_fixtures() {
  local label="$1"
  if [ "$(minutes_since_midnight)" -lt "$EARLIEST_FIXTURE_MINUTES" ]; then
    printf '  skip %s (needs the clock past 01:10)\n' "$label"
    return 1
  fi
  return 0
}

# Drop every interval so each test starts from a known-empty database.
reset_tracking() {
  if timer_is_active; then
    timew cancel >/dev/null 2>&1 || true
  fi
  rm -rf "$TIMEWARRIORDB"
  mkdir -p "$TIMEWARRIORDB"
  rm -f "$STATE_FILE"
}

# shellcheck source=/dev/null
source "$SCRIPT_DIR/timer"

test_state_machine() {
  reset_tracking
  assert_equal idle "$(session_state)" 'state is idle with no session'

  session_toggle
  assert_equal running "$(session_state)" 'toggle from idle starts tracking'

  session_toggle
  assert_equal paused "$(session_state)" 'toggle while running pauses'

  session_toggle
  assert_equal running "$(session_state)" 'toggle while paused resumes'
}

test_pause_keeps_session_open() {
  reset_tracking
  session_start
  local started_at
  started_at="$(session_started_at)"
  session_pause
  assert_equal open "$(session_is_open && echo open || echo closed)" \
    'pause leaves the session open'
  assert_equal "$started_at" "$(session_started_at)" \
    'pause preserves the session start timestamp'
}

# Starting and pausing within one second is a double-tap of ^s. Timewarrior
# cannot stop a zero-length interval, so it must be discarded -- otherwise the
# script aborts and leaves the clock running.
test_pause_discards_a_sub_second_interval() {
  reset_tracking
  session_start
  session_pause
  assert_equal paused "$(session_state)" 'a sub-second pause still pauses'
  assert_equal open "$(session_is_open && echo open || echo closed)" \
    'a sub-second pause leaves the session open'
  assert_equal '' "$(timew export | jq -r '.[].id')" \
    'the sub-second interval is discarded, not recorded'
}

run_suite() {
  test_state_machine
  test_pause_keeps_session_open
  test_pause_discards_a_sub_second_interval
}

run_suite
printf '\n%d checks, %d failures\n' "$checks" "$failures"
[ "$failures" -eq 0 ]
```

- [ ] **Step 2: Run the test to verify it fails**

```bash
chmod +x bin/timer-test
./bin/timer-test
```

Expected: FAIL — `bin/timer: No such file or directory` from the `source` line.

- [ ] **Step 3: Write the minimal implementation**

Create `bin/timer`:

```bash
#!/usr/bin/env bash
# timer: minimal start/pause/finish time tracking in a tmux popup, backed by
# timewarrior.
#
# A session spans any number of timewarrior intervals -- pausing closes an
# interval but leaves the session open. The session's identity (its tag) and
# its note are captured once, at finish, and applied to every interval the
# session covers. Starting therefore costs a single keypress with no prompt.
#
# State is one file, $TIMER_STATE_DIR/session, holding the ISO timestamp the
# session began. Its existence IS the session.
#
# Keys: ^s start/pause/resume - ^f finish - q quit
set -euo pipefail

STATE_DIR="${TIMER_STATE_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/timer}"
STATE_FILE="$STATE_DIR/session"

timer_is_active() {
  [ "$(timew get dom.active)" = "1" ]
}

session_is_open() {
  [ -f "$STATE_FILE" ]
}

# idle (nothing open) | running (tracking) | paused (open, not tracking)
session_state() {
  if timer_is_active; then
    echo running
  elif session_is_open; then
    echo paused
  else
    echo idle
  fi
}

# The session's start timestamp. Falls back to the active interval's start so
# that a `timew start` issued outside this script is still finishable.
session_started_at() {
  if session_is_open; then
    cat "$STATE_FILE"
  else
    timew get dom.active.start
  fi
}

session_start() {
  timew start >/dev/null
  mkdir -p "$STATE_DIR"
  timew get dom.active.start >"$STATE_FILE"
}

# Timewarrior refuses an end equal to the start, so an interval closed in the
# same second it opened cannot be stopped -- it is discarded instead. It
# carries no information, and without this a double-tap of ^s would abort the
# script while leaving the clock running.
stop_or_discard_active_interval() {
  if [ "$(timew get dom.active.start)" = "$(date '+%Y-%m-%dT%H:%M:%S')" ]; then
    timew cancel >/dev/null
    return 0
  fi
  timew stop >/dev/null
}

session_pause() {
  stop_or_discard_active_interval
}

session_resume() {
  timew start >/dev/null
}

session_toggle() {
  case "$(session_state)" in
    idle) session_start ;;
    running) session_pause ;;
    paused) session_resume ;;
  esac
}
```

- [ ] **Step 4: Run the test to verify it passes**

```bash
./bin/timer-test
```

Expected: PASS — `9 checks, 0 failures`.

- [ ] **Step 5: Commit**

```bash
git add bin/timer bin/timer-test
git commit -m "$(cat <<'MSG'
feat(timer): add session state machine over timewarrior

A session spans several timewarrior intervals so that pausing and resuming
keep one identity. The state file's existence represents the open session.

Co-Authored-By: Claude Opus 5 (1M context) <noreply@anthropic.com>
MSG
)"
```

---

### Task 2: Finishing a session

**Files:**
- Modify: `bin/timer` (append after `session_toggle`)
- Modify: `bin/timer-test` (add tests, register them in `run_suite`)

**Interfaces:**
- Consumes: `timer_is_active`, `session_is_open`, `session_started_at`, `stop_or_discard_active_interval`, `session_start`, `session_pause`, `session_resume` from Task 1.
- Produces: `session_interval_ids()` → prints one `@<id>` per line. `session_finish "<name>" "<note>"` → tags and annotates every interval of the session and removes the state file.

- [ ] **Step 1: Write the failing tests**

Add to `bin/timer-test`, above `run_suite`:

```bash
# Tags of every interval in the test database, one interval per line.
tracked_tags() {
  timew export | jq -r '.[] | ((.tags // []) | join(","))'
}

tracked_annotations() {
  timew export | jq -r '.[] | (.annotation // "")'
}

# A closed session of two intervals, plus the state file that covers them.
# Built with `timew track` rather than live start/pause/resume: intervals
# opened and closed within one second are discarded, so a live session would
# leave nothing to tag.
given_a_two_interval_session() {
  timew track "$(today_at 0 5)" - "$(today_at 0 6)" >/dev/null
  timew track "$(today_at 0 8)" - "$(today_at 0 9)" >/dev/null
  mkdir -p "$STATE_DIR"
  today_at 0 4 >"$STATE_FILE"
}

given_a_one_interval_session() {
  timew track "$(today_at 0 5)" - "$(today_at 0 6)" >/dev/null
  mkdir -p "$STATE_DIR"
  today_at 0 4 >"$STATE_FILE"
}

test_finish_tags_every_interval_of_the_session() {
  reset_tracking
  skip_unless_clock_past_fixtures 'finish tags every interval' || return 0
  given_a_two_interval_session
  session_finish 'CN-604 review' 'reviewed the batch import MR'

  assert_equal idle "$(session_state)" 'finish closes the session'
  assert_equal 'CN-604 review
CN-604 review' "$(tracked_tags)" 'finish tags both intervals of the session'
  assert_equal 'reviewed the batch import MR
reviewed the batch import MR' "$(tracked_annotations)" \
    'finish annotates both intervals of the session'
}

test_finish_with_empty_name_leaves_intervals_untagged() {
  reset_tracking
  skip_unless_clock_past_fixtures 'finish with an empty name' || return 0
  given_a_one_interval_session
  session_finish '' 'just a note'

  assert_equal idle "$(session_state)" 'finish with an empty name still closes'
  assert_equal '' "$(tracked_tags)" 'an empty name leaves the interval untagged'
  assert_equal 'just a note' "$(tracked_annotations)" \
    'an empty name still records the note'
}

test_finish_with_empty_note_skips_the_annotation() {
  reset_tracking
  skip_unless_clock_past_fixtures 'finish with an empty note' || return 0
  given_a_one_interval_session
  session_finish standup ''

  assert_equal standup "$(tracked_tags)" 'the tag is still applied'
  assert_equal '' "$(tracked_annotations)" 'an empty note leaves no annotation'
}

test_finish_without_a_session_is_a_no_op() {
  reset_tracking
  session_finish whatever 'note'
  assert_equal idle "$(session_state)" 'finishing nothing leaves state idle'
  assert_equal '' "$(tracked_tags)" 'finishing nothing records no interval'
}

test_finish_only_touches_the_current_session() {
  reset_tracking
  skip_unless_clock_past_fixtures 'finish only touches the current session' || return 0
  given_a_one_interval_session
  session_finish 'first task' 'first note'

  timew track "$(today_at 0 20)" - "$(today_at 0 21)" >/dev/null
  today_at 0 19 >"$STATE_FILE"
  session_finish 'second task' 'second note'

  assert_equal 'first task
second task' "$(tracked_tags)" 'each session keeps its own tag'
}
```

Replace `run_suite` with:

```bash
run_suite() {
  test_state_machine
  test_pause_keeps_session_open
  test_pause_discards_a_sub_second_interval
  test_finish_tags_every_interval_of_the_session
  test_finish_with_empty_name_leaves_intervals_untagged
  test_finish_with_empty_note_skips_the_annotation
  test_finish_without_a_session_is_a_no_op
  test_finish_only_touches_the_current_session
}
```

- [ ] **Step 2: Run the tests to verify they fail**

```bash
./bin/timer-test
```

Expected: FAIL — `session_finish: command not found`.

- [ ] **Step 3: Write the minimal implementation**

Append to `bin/timer`:

```bash
# Ids of every interval the open session covers. Timewarrior ranks ids by
# recency, so they shift whenever an interval opens -- collect and use them
# within one operation, never store them.
session_interval_ids() {
  timew export "$(session_started_at)" - now | jq -r '.[].id | "@" + tostring'
}

# Close the session: stop the clock, then stamp the name and note onto every
# interval the session covered. An empty name leaves the intervals untagged
# rather than aborting; an empty note simply records no annotation.
session_finish() {
  local name="$1" note="$2"
  if ! session_is_open && ! timer_is_active; then
    return 0
  fi
  if timer_is_active; then
    stop_or_discard_active_interval
  fi

  local ids=()
  mapfile -t ids < <(session_interval_ids)
  if [ "${#ids[@]}" -gt 0 ]; then
    if [ -n "$name" ]; then
      timew tag "${ids[@]}" "$name" >/dev/null
    fi
    if [ -n "$note" ]; then
      timew annotate "${ids[@]}" "$note" >/dev/null
    fi
  fi

  rm -f "$STATE_FILE"
}
```

- [ ] **Step 4: Run the tests to verify they pass**

```bash
./bin/timer-test
```

Expected: PASS — `20 checks, 0 failures`.

- [ ] **Step 5: Commit**

```bash
git add bin/timer bin/timer-test
git commit -m "$(cat <<'MSG'
feat(timer): tag and annotate a session on finish

Finishing stops the clock and stamps the name and note onto every interval
the session covered, so a paused and resumed session ends up with one
identity. Interval ids are resolved per operation because timewarrior ranks
them by recency.

Co-Authored-By: Claude Opus 5 (1M context) <noreply@anthropic.com>
MSG
)"
```

---

### Task 3: Elapsed time, today's rollup and duration formatting

**Files:**
- Modify: `bin/timer` (constants near the top; functions appended)
- Modify: `bin/timer-test` (add tests, register them in `run_suite`)

**Interfaces:**
- Consumes: `session_is_open`, `timer_is_active`, `session_started_at`, `session_start`, `session_finish` from Tasks 1–2.
- Produces: `format_hms <seconds>` → `H:MM:SS`. `format_hm <seconds>` → `H:MM`. `tracked_seconds_since <timestamp>` → integer seconds. `session_elapsed_seconds()` → integer seconds. `today_total_seconds()` → integer seconds. `today_rows()` → TSV lines `<seconds>\t<tag>\t<note>`, newest group first.

- [ ] **Step 1: Write the failing tests**

Add to `bin/timer-test`, above `run_suite`:

```bash
test_duration_formatting() {
  assert_equal '0:00:00' "$(format_hms 0)" 'format_hms zero'
  assert_equal '0:23:14' "$(format_hms 1394)" 'format_hms under an hour'
  assert_equal '3:04:05' "$(format_hms 11045)" 'format_hms pads minutes'
  assert_equal '0:00' "$(format_hm 0)" 'format_hm zero'
  assert_equal '3:41' "$(format_hm 13260)" 'format_hm hours and minutes'
  assert_equal '18:07' "$(format_hm 65220)" 'format_hm past ten hours'
}

test_elapsed_is_zero_when_idle() {
  reset_tracking
  assert_equal 0 "$(session_elapsed_seconds)" 'no session means no elapsed time'
}

test_elapsed_sums_across_pauses() {
  reset_tracking
  skip_unless_clock_past_fixtures 'elapsed sums across pauses' || return 0
  # Two one-minute intervals with a two-minute pause between them: one session.
  timew track "$(today_at 0 5)" - "$(today_at 0 6)" >/dev/null
  timew track "$(today_at 0 8)" - "$(today_at 0 9)" >/dev/null
  mkdir -p "$STATE_DIR"
  today_at 0 4 >"$STATE_FILE"

  assert_equal 120 "$(tracked_seconds_since "$(cat "$STATE_FILE")")" \
    'tracked_seconds_since sums both intervals'
  assert_equal 120 "$(session_elapsed_seconds)" \
    'elapsed time survives a pause'
}

test_today_rows_group_by_tag() {
  reset_tracking
  skip_unless_clock_past_fixtures 'rows group by tag' || return 0
  timew track "$(today_at 0 5)" - "$(today_at 0 35)" 'CN-604 review' >/dev/null
  timew track "$(today_at 0 40)" - "$(today_at 0 50)" 'CN-604 review' >/dev/null
  timew track "$(today_at 1 0)" - "$(today_at 1 5)" standup >/dev/null
  # Ids rank by recency, so @2 is the later of the two CN-604 intervals.
  timew annotate @2 'reviewed the batch import MR' >/dev/null

  assert_equal '300	standup	
2400	CN-604 review	reviewed the batch import MR' "$(today_rows)" \
    'rows group by tag, newest group first'
  assert_equal 2700 "$(today_total_seconds)" 'today total sums every interval'
}
```

Note the two literal tab characters in the expected `today_rows` output — they
are real tabs, not spaces, because `today_rows` emits TSV.

Register them in `run_suite`, after the existing entries:

```bash
  test_duration_formatting
  test_elapsed_is_zero_when_idle
  test_elapsed_sums_across_pauses
  test_today_rows_group_by_tag
```

- [ ] **Step 2: Run the tests to verify they fail**

```bash
./bin/timer-test
```

Expected: FAIL — `format_hms: command not found`.

- [ ] **Step 3: Write the minimal implementation**

Add the constants directly below `STATE_FILE` in `bin/timer`:

```bash
readonly SECONDS_PER_HOUR=3600
readonly SECONDS_PER_MINUTE=60

# timew export writes timestamps as 20260929T063758Z, which jq's fromdate
# cannot read, so every duration goes through strptime with this format.
readonly TIMEW_TIMESTAMP_FORMAT='%Y%m%dT%H%M%SZ'
```

Append the functions to `bin/timer`:

```bash
format_hms() {
  local total="$1"
  printf '%d:%02d:%02d' \
    "$((total / SECONDS_PER_HOUR))" \
    "$((total % SECONDS_PER_HOUR / SECONDS_PER_MINUTE))" \
    "$((total % SECONDS_PER_MINUTE))"
}

format_hm() {
  local total="$1"
  printf '%d:%02d' \
    "$((total / SECONDS_PER_HOUR))" \
    "$((total % SECONDS_PER_HOUR / SECONDS_PER_MINUTE))"
}

# Seconds tracked between <timestamp> and now. An interval that is still open
# is exported without an end, and counts up to now.
tracked_seconds_since() {
  local since="$1"
  timew export "$since" - now | jq -r \
    --arg format "$TIMEW_TIMESTAMP_FORMAT" '
      def secs: strptime($format) | mktime;
      [ .[] | ((.end // (now | strftime($format))) | secs) - (.start | secs) ]
      | add // 0'
}

session_elapsed_seconds() {
  if ! session_is_open && ! timer_is_active; then
    echo 0
    return 0
  fi
  tracked_seconds_since "$(session_started_at)"
}

today_total_seconds() {
  tracked_seconds_since today
}

# Today's closed intervals as <seconds>\t<tag>\t<note>, grouped by tag so a
# paused and resumed session is one row, most recently touched group first.
today_rows() {
  timew export today - now | jq -r \
    --arg format "$TIMEW_TIMESTAMP_FORMAT" '
      def secs: strptime($format) | mktime;
      [ .[] | select(.end) ]
      | group_by((.tags // []) | join(" "))
      | map({
          tag: ((.[0].tags // []) | join(" ")),
          seconds: (map((.end | secs) - (.start | secs)) | add),
          note: ([ .[] | .annotation // empty ] | last // ""),
          last: (map(.end | secs) | max)
        })
      | sort_by(-.last)
      | .[]
      | [ (.seconds | tostring), .tag, .note ]
      | @tsv'
}
```

- [ ] **Step 4: Run the tests to verify they pass**

```bash
./bin/timer-test
```

Expected: PASS — `31 checks, 0 failures`.

- [ ] **Step 5: Commit**

```bash
git add bin/timer bin/timer-test
git commit -m "$(cat <<'MSG'
feat(timer): compute elapsed time and today's rollup

Elapsed time sums every interval since the session began, so it survives
pauses. Today's intervals are grouped by tag for the overview.

Co-Authored-By: Claude Opus 5 (1M context) <noreply@anthropic.com>
MSG
)"
```

---

### Task 4: The popup screen and key loop

**Files:**
- Modify: `bin/timer` (constants near the top; functions appended; `main` guard at the end)
- Modify: `bin/timer-test` (add tests, register them in `run_suite`)

**Interfaces:**
- Consumes: `session_state`, `session_toggle`, `session_finish`, `session_is_open`, `timer_is_active`, `session_elapsed_seconds`, `today_total_seconds`, `today_rows`, `format_hms`, `format_hm` from Tasks 1–3.
- Produces: `toggle_hint <state>` → `start`|`pause`|`resume`. `notify <message>` → sets `MESSAGE`. `render()` → prints the screen. `main()` → the interactive loop. Sourcing the script must not start the loop.

- [ ] **Step 1: Write the failing tests**

Add to `bin/timer-test`, above `run_suite`:

```bash
test_toggle_hint_tracks_state() {
  assert_equal start "$(toggle_hint idle)" 'idle offers start'
  assert_equal pause "$(toggle_hint running)" 'running offers pause'
  assert_equal resume "$(toggle_hint paused)" 'paused offers resume'
}

test_render_shows_idle_state() {
  reset_tracking
  local screen
  screen="$(render)"
  assert_equal yes \
    "$(case "$screen" in *"idle"*) echo yes ;; *) echo no ;; esac)" \
    'the idle screen says idle'
  assert_equal yes \
    "$(case "$screen" in *"^s start"*) echo yes ;; *) echo no ;; esac)" \
    'the idle screen offers start'
}

test_render_shows_a_running_session_and_todays_rows() {
  reset_tracking
  skip_unless_clock_past_fixtures 'render shows a running session' || return 0
  timew track "$(today_at 0 5)" - "$(today_at 0 35)" 'CN-604 review' >/dev/null
  session_start
  local screen
  screen="$(render)"
  assert_equal yes \
    "$(case "$screen" in *"running"*) echo yes ;; *) echo no ;; esac)" \
    'the screen reports the running session'
  assert_equal yes \
    "$(case "$screen" in *"^s pause"*) echo yes ;; *) echo no ;; esac)" \
    'a running session offers pause'
  assert_equal yes \
    "$(case "$screen" in *"CN-604 review"*) echo yes ;; *) echo no ;; esac)" \
    "today's rows appear on the screen"
  assert_equal yes \
    "$(case "$screen" in *"0:30"*) echo yes ;; *) echo no ;; esac)" \
    "today's total appears on the screen"
}

test_notify_message_shows_once() {
  reset_tracking
  notify 'nothing to finish'
  # Capture render by REDIRECT, never by command substitution: `$(render)`
  # runs render in a subshell, where its one-shot clear of MESSAGE cannot
  # reach this shell, and the second assertion would fail for that reason
  # alone. A redirect keeps render in the current shell, which is also how
  # the real loop calls it.
  local screen="$TEST_ROOT/screen.txt"
  render >"$screen"
  assert_equal yes \
    "$(case "$(cat "$screen")" in *"nothing to finish"*) echo yes ;; *) echo no ;; esac)" \
    'a notice appears on the next render'
  render >"$screen"
  assert_equal no \
    "$(case "$(cat "$screen")" in *"nothing to finish"*) echo yes ;; *) echo no ;; esac)" \
    'a notice is cleared after being shown'
}
```

Register them in `run_suite`, after the existing entries:

```bash
  test_toggle_hint_tracks_state
  test_render_shows_idle_state
  test_render_shows_a_running_session_and_todays_rows
  test_notify_message_shows_once
```

`render` calls no terminal-control escapes itself (clearing the screen is the
loop's job), which is what makes it testable by capturing its stdout.

The one-shot notice stays an ordinary shell variable — it is transient UI
state, and persisting it to a file would leave a stale notice on disk after a
crash or a closed popup, to be shown on the next launch. `main` calls `render`
directly, so the in-render clear works in production; only a test that captures
render in a subshell would miss it, which is why the test above redirects.

- [ ] **Step 2: Run the tests to verify they fail**

```bash
./bin/timer-test
```

Expected: FAIL — `toggle_hint: command not found`.

- [ ] **Step 3: Write the minimal implementation**

Add these constants below `TIMEW_TIMESTAMP_FORMAT` in `bin/timer`:

```bash
readonly REDRAW_INTERVAL_SECONDS=1
readonly ROW_LABEL_WIDTH=22
readonly UNTAGGED_LABEL='—'

readonly KEY_TOGGLE=$'\x13' # ctrl-s
readonly KEY_FINISH=$'\x06' # ctrl-f
readonly KEY_ESCAPE=$'\x1b'

# A one-shot notice shown on the next render, then cleared.
MESSAGE=''
# The terminal settings to restore on exit; set by main.
SAVED_STTY=''
```

Append to `bin/timer`:

```bash
toggle_hint() {
  case "$1" in
    idle) echo start ;;
    running) echo pause ;;
    paused) echo resume ;;
  esac
}

notify() {
  MESSAGE="$1"
}

render_status_line() {
  local state="$1" elapsed="$2"
  case "$state" in
    running) printf '  ● %s   running\n' "$(format_hms "$elapsed")" ;;
    paused) printf '  ⏸ %s   paused\n' "$(format_hms "$elapsed")" ;;
    idle) printf '  ○ —   idle\n' ;;
  esac
}

render_today() {
  printf '  today  %s\n\n' "$(format_hm "$(today_total_seconds)")"
  local seconds tag note
  while IFS=$'\t' read -r seconds tag note; do
    printf '  %5s  %-*s %s\n' \
      "$(format_hm "$seconds")" "$ROW_LABEL_WIDTH" "${tag:-$UNTAGGED_LABEL}" "$note"
  done < <(today_rows)
}

render() {
  local state
  state="$(session_state)"
  printf '\n'
  render_status_line "$state" "$(session_elapsed_seconds)"
  printf '\n'
  render_today
  if [ -n "$MESSAGE" ]; then
    printf '\n  %s\n' "$MESSAGE"
    MESSAGE=''
  fi
  printf '\n  ^s %s   ^f finish   q quit\n' "$(toggle_hint "$state")"
}

enter_raw_mode() {
  # Ctrl-S is XOFF terminal flow control, so without -ixon the keypress never
  # reaches this script at all.
  stty -echo -icanon -ixon
  printf '\033[?25l'
}

leave_raw_mode() {
  printf '\033[?25h'
  if [ -n "$SAVED_STTY" ]; then
    stty "$SAVED_STTY"
  fi
}

# Ask one question on the terminal, with echo and line editing restored.
prompt_line() {
  local label="$1" answer=''
  leave_raw_mode
  printf '\n  %s' "$label" >/dev/tty
  IFS= read -r answer </dev/tty || answer=''
  enter_raw_mode
  printf '%s' "$answer"
}

finish_interactively() {
  if ! session_is_open && ! timer_is_active; then
    notify 'nothing to finish'
    return 0
  fi
  local name note
  name="$(prompt_line 'what was it?  ')"
  note="$(prompt_line 'note (optional)  ')"
  session_finish "$name" "$note"
}

main() {
  SAVED_STTY="$(stty -g)"
  trap 'leave_raw_mode; printf "\n"' EXIT
  enter_raw_mode

  local key
  while :; do
    printf '\033[H\033[2J'
    render
    key=''
    read -rsn1 -t "$REDRAW_INTERVAL_SECONDS" key || true
    case "$key" in
      "$KEY_TOGGLE") session_toggle ;;
      "$KEY_FINISH") finish_interactively ;;
      q | "$KEY_ESCAPE") return 0 ;;
    esac
  done
}

# Run the loop only when executed; timer-test sources this file.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
fi
```

- [ ] **Step 4: Run the tests to verify they pass**

```bash
./bin/timer-test
```

Expected: PASS — `42 checks, 0 failures`.

- [ ] **Step 5: Check the script for shell issues**

```bash
shellcheck bin/timer bin/timer-test
```

Expected: no warnings. If `shellcheck` is not installed, skip this step rather
than installing it.

- [ ] **Step 6: Drive the popup by hand**

```bash
chmod +x bin/timer
tmux display-popup -E -w 60 -h 20 "$PWD/bin/timer"
```

Confirm: the elapsed figure ticks once a second; `^s` starts, pauses and
resumes; `^f` asks both questions and the row then appears under today with
its note; `q` leaves a running timer running.

- [ ] **Step 7: Commit**

```bash
git add bin/timer bin/timer-test
git commit -m "$(cat <<'MSG'
feat(timer): add the popup screen and key loop

The screen redraws once a second so elapsed time ticks live. Raw mode
disables XOFF flow control, without which ctrl-s never reaches the script.

Co-Authored-By: Claude Opus 5 (1M context) <noreply@anthropic.com>
MSG
)"
```

---

### Task 5: Bind it in tmux and retire the old scripts

**Files:**
- Modify: `.config/tmux/tmux.conf` (the `bind-key t` block)
- Modify: `docs/superpowers/specs/2026-09-29-tmux-timer-design.md`

**Interfaces:**
- Consumes: `bin/timer` from Task 4.
- Produces: nothing for later tasks.

**Sequencing - read this first.** `~/.config/tmux` is a symlink to
`../dotfiles/.config/tmux` and `~/bin` is a symlink to `dotfiles/bin`, both
pointing at the MAIN checkout. This task runs in a worktree, so its edits do
not reach the live environment until the branch is merged. Reloading tmux from
here would re-read the main checkout's config, which still points at `tt`, and
a binding to `~/bin/timer` would dangle because that file does not exist in
main yet.

So this task makes **repository changes only**. The live-environment steps are
deferred to after the merge and listed at the end of this task under
"Post-merge steps". Do not run them from the worktree.

- [ ] **Step 1: Replace the binding**

In `.config/tmux/tmux.conf`, these two lines:

```tmux
# tt (time tracking): prefix t -> fuzzy-pick a ticket / start/switch/stop/pause
bind-key t display-popup -E -w 80% -h 70% "~/.local/bin/tt"
```

become:

```tmux
# timer (time tracking): prefix t -> start/pause/finish, today overview
bind-key t display-popup -E -w 60 -h 20 "~/bin/timer"
```

Change nothing else in the file.

- [ ] **Step 2: Verify the edit**

```bash
grep -n "bind-key t" .config/tmux/tmux.conf
```

Expected: one line, binding `t` to `display-popup` against `~/bin/timer`.

```bash
grep -n "local/bin/tt" .config/tmux/tmux.conf
```

Expected: no matches - no reference to the old script remains.

- [ ] **Step 3: Check the config parses**

tmux can validate a config without touching the running server by loading it
into a throwaway, detached server on its own socket:

```bash
tmux -L timer-syntax-check -f .config/tmux/tmux.conf new-session -d
```

Expected: no "syntax error" or "unknown command" output. Then kill it:

```bash
tmux -L timer-syntax-check kill-server
```

If the first command fails for an environment reason unrelated to the config,
say so in your report and move on. Do NOT run `source-file` against the real
server as a substitute - that would apply the main checkout's stale config.

- [ ] **Step 4: Record the deferred retirement in the spec**

In `docs/superpowers/specs/2026-09-29-tmux-timer-design.md`, under
"Retiring the old scripts", append exactly:

```markdown
Both steps are deferred until this branch is merged, because `~/.config/tmux`
and `~/bin` are symlinks into the main checkout: the new binding only becomes
live, and `~/bin/timer` only exists, once `feat/timer-tmux-popup` lands on
`main`. Re-stowing `~/Scripts/timetrack` brings `tt` back at any time.
```

- [ ] **Step 5: Run the suite and commit**

The suite is untouched by this task, but confirm it still passes:

```bash
./bin/timer-test
```

Expected: `42 checks, 0 failures`.

```bash
git add .config/tmux/tmux.conf docs/superpowers/specs/2026-09-29-tmux-timer-design.md
```

```bash
git commit -m "$(cat <<'MSG'
feat(tmux): bind prefix t to the timer popup

Replaces the Jira-coupled tt popup. Retiring the tt scripts from PATH is
deferred to the merge, since ~/.config/tmux and ~/bin link into the main
checkout.

Co-Authored-By: Claude Opus 5 (1M context) <noreply@anthropic.com>
MSG
)"
```

#### Post-merge steps

These touch the live environment and must NOT be run from the worktree. They
are for the controller or the user after the branch lands on `main`.

1. Reload tmux so the new binding takes effect:
   `tmux source-file ~/.config/tmux/tmux.conf`
2. Confirm the binding resolves and the script is in place:
   `tmux list-keys -T prefix` and `ls -l ~/bin/timer`
3. Take the old scripts off `PATH`: `cd ~/Scripts/timetrack` then `stow -D .`
4. Verify they are gone, and that the timetrack repo itself is unmodified:
   `ls -l ~/.local/bin/tt ~/.local/bin/tt-tickets ~/.local/bin/tt-worklog`
   (expect "No such file or directory" for all three), and a clean
   `status --short` in `~/Scripts/timetrack`.
5. Confirm the old tracked time is still readable - the two tools share one
   timewarrior database and nothing here rewrites history: `timew summary :week`
6. Drive the popup by hand, the check no agent can perform: press `prefix t`,
   confirm the elapsed figure ticks once a second, that `^s` starts, pauses and
   resumes, that `^f` asks both questions and the row then appears under today
   with its note, and that `q` leaves a running timer running.

---

## Notes for the implementer

- Check counts in the "Expected: PASS" steps assume every prior task's tests
  are registered and that the clock is past 01:10, so no fixture test skips.
  A lower count with `0 failures` and visible `skip` lines is fine.
- `timew track <start> - <end> [tag]` is the fixture workhorse: it records a
  closed interval without touching the clock. It needs **absolute** timestamps —
  `timew track 10min ago - 9min ago` fails with "Unrecognized date range", which
  is why the harness builds timestamps with `today_at`.
- `reset_tracking` deletes the whole test database rather than using
  `timew delete`, which keeps fixtures independent of interval id ordering.
- Do not add a `^h` history binding. Today's rollup lives on the main screen by
  design; anything beyond today is `timew`'s job.
