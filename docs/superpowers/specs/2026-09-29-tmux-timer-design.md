# tmux timer — design

A minimal start/pause/finish time tracker in a tmux popup, backed by
timewarrior. Replaces the Jira-coupled `tt` script family.

## Motivation

`~/Scripts/timetrack/tt` grew to 67 KB of Jira board browsing, worklog
publishing, booked-vs-tracked deltas and a dashboard. The only part still
wanted is: start a timer, pause it, finish it with a note, and see today.
Everything Jira-related goes away.

## Scope

In scope: a single script, one tmux binding, a today view, tests, and
unwiring the old scripts.

Out of scope: Jira, worklog publishing, ticket pickers, booked-time
adjustment, week/month reporting, editing past intervals. `timew` itself
remains available for anything beyond today.

## Components

### `~/bin/timer` (`dotfiles/bin/timer`)

One bash script. Depends on `timew`, `jq` (durations and tags are read out
of `timew export`'s JSON) and bash 4+ for `mapfile` — homebrew bash 5 is
first on `PATH`, so the shebang is `#!/usr/bin/env bash`, not `/bin/bash`
(macOS ships bash 3.2). No `fzf`, no network, no credentials.

### State

One file: `${XDG_DATA_HOME:-$HOME/.local/share}/timer/session`, containing
the ISO 8601 timestamp at which the current session began.

The file's existence *is* the session. A session spans any number of
timewarrior intervals, because pausing closes an interval while leaving the
session open.

### Actions

`^s` is a single toggle whose effect depends on the current state:

| state | `^s` does | timewarrior | state file |
|---|---|---|---|
| idle (no state file) | start | `timew start` (untagged) | written |
| running | pause | `timew stop` | kept |
| paused (state file, nothing active) | resume | `timew start` (untagged) | kept |

`^f` finishes:

1. If an interval is active, `timew stop`.
2. `timew export <session-start> - now` → the ids of the session's intervals.
   Timewarrior ranks ids by recency, so they shift whenever a new interval
   opens; they are collected and used within the one operation, never stored.
3. Prompt for a name, then for a note.
4. `timew tag @id… "<name>"` and `timew annotate @id… "<note>"` across all of
   them in one call each.
5. Delete the state file.

An empty name leaves the intervals untagged rather than aborting the finish;
an empty note skips the annotate. `^f` with no open session prints a notice
and returns to the screen.

Intervals are deliberately tagged only at finish. Starting therefore costs a
single keypress with no prompt, which is the whole point of the rewrite.

### Screen

Redrawn once a second via `read -t 1`, so the elapsed figure ticks live:

```
  ● 0:23:14   running

  today  3:41

  1:20  CN-604 review      reviewed the batch import MR
  0:45  brainstorming      timer design
  0:15  standup

  ^s pause   ^f finish   q quit
```

Idle renders `○ —   idle`, paused renders `⏸ 0:23:14   paused`, and the `^s`
hint tracks the state (`start` / `pause` / `resume`). The elapsed figure is
the sum of every interval since the session start, so it survives pauses.

Today's finished intervals are grouped by tag before being listed, so a
session that was paused and resumed appears as one row carrying its summed
duration. Untagged intervals group under `—`. The list lives on the main
screen, so there is no separate history view and no third binding.

`q` and `Esc` quit. Quitting never stops a running timer.

### Terminal handling

Ctrl-S is XOFF flow control, so without `stty -ixon` the keypress never
reaches the script. The script disables it on entry and restores the saved
`stty` state via an `EXIT` trap, together with cursor visibility.

## tmux binding

`dotfiles/.config/tmux/tmux.conf` — the existing `tt` binding is replaced:

```tmux
# timer (time tracking): prefix t -> start/pause/finish, today overview
bind-key t display-popup -E -w 60 -h 20 "~/bin/timer"
```

## Retiring the old scripts

- Remove the `bind-key t … ~/.local/bin/tt` line.
- `stow -D .` in `~/Scripts/timetrack`, removing the `tt`, `tt-tickets` and
  `tt-worklog` symlinks from `~/.local/bin`.

The `~/Scripts/timetrack` repo itself is left on disk and unmodified, so the
old tooling is recoverable by re-stowing. Its timewarrior data is shared —
intervals tagged by `tt` stay visible to `timer` and to `timew`.

Both steps are deferred until this branch is merged, because `~/.config/tmux`
and `~/bin` are symlinks into the main checkout: the new binding only becomes
live, and `~/bin/timer` only exists, once `feat/timer-tmux-popup` lands on
`main`. Re-stowing `~/Scripts/timetrack` brings `tt` back at any time.

## Testing

`dotfiles/bin/timer-test` runs the script's functions against a throwaway
`TIMEWARRIORDB` in a temp directory, created and removed per run. Offline by
construction.

Cases:

- toggle state machine: idle → running → paused → running
- finish tags and annotates *every* interval of a multi-interval session
- finish with an empty name leaves intervals untagged but still closes the session
- finish with an empty note skips the annotation
- finish with no open session is a no-op
- elapsed time sums across pauses
