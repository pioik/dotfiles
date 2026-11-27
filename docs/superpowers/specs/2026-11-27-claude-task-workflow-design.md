# Claude task workflow — design

Every Claude Code session becomes a *task*: a session with a title, a
priority, tags, and a set of repos with a worktree in each. One durable file
per task (the manifest) ties the Claude session, its tmux session and its
worktrees together. The picker, review, resume and cleanup all read that
file instead of reconstructing a session's state from its conversation.

Reviewed interactively in `.lavish/agent-workflow.html` (5 rounds); this
document records the outcome.

## Motivation

Today a Claude session is anchored to the directory it was started in, but
the work belongs to a task that can span repos and worktrees.

- Sessions are started two ways: ad hoc from a repo after ctrl+f, or named
  through `claude-new`. The ad hoc ones end up unnamed and mixed in with
  exploring, and naming every session up front is too much friction.
- Worktrees are created by skill prose (`implement-feature`), so it isn't
  deterministic. Every run gets a fresh path, dependencies get reinstalled,
  and nothing links a worktree back to the session that made it.
- Reviewing a session's changes (`review-locally`) has to infer its
  worktrees from the conversation. When a task spans three repos, getting
  into the right worktree is tedious.
- The picker's only ranking is status. There is no notion of "this matters
  more", and a closed session cannot be found again.

Success: every session is started from `prefix C`. Starting a throwaway
session is as fast as today's ad hoc path. The picker tells sessions apart
by title, priority and tags. Any worktree of any session is one keystroke
away as a tmux window. A session can add repos mid-flight without breaking
any of that.

## Goals, non-goals, anti-goals

Goals
- One creation flow with a fast path for scratch sessions and a one-screen
  path for priority and tags.
- Titles without manual naming (Claude's Haiku title).
- Multi-repo sessions whose repo set can grow mid-session.
- Deterministic worktree creation through one CLI, with pooled reuse in
  Phase 2.
- Shell, nvim and tuicr windows per worktree, opened from the picker.
- Park and resume of tasks across tmux restarts.

Non-goals
- Replacing ctrl+f / `tmux-sessionizer`. It stays as the way to browse
  repos and use nvim; it just no longer starts Claude sessions.
- A TUI beyond fzf plus the small letter-key screens.
- Custom, user-defined tags. The tag set is fixed (see Tags).
- Cloud or background (`claude --bg`) sessions.

Anti-goals: these would be failures even if everything technically works.
- Creating a session takes longer or asks more than ctrl+f → `claude` does
  today.
- Losing work. A worktree or slot with uncommitted or unpushed work is
  never removed or reset.
- A second source of truth for "which worktrees belong to this task", for
  example tmux window names or conversation history.
- Key bindings that shadow fzf's line editing or navigation, or the
  terminal's own keys.

## Approaches

**Where worktrees live** (decided: A1)
- **A1, per-repo pools.** Worktrees are slots in a per-repo pool
  (treehouse), for example `~/.treehouse/<repo>/slot-N`. The manifest is
  the only thing grouping a task's slots. You get reuse with dependencies
  kept and stable paths (so venvs survive), and the primary repo's `.claude/`
  config loads normally. The cost is opaque paths, so you navigate through
  the picker.
- **A2, one folder per task.** Real worktrees under `~/work/<task>/`, in the
  style of nicksenap/grove. The folder is readable with `ls`, but there's
  no real pooling: moving a worktree breaks absolute venv paths, and
  ripgrep doesn't follow symlinks. Rejected.

**Build or adopt** (decided: extend own scripts, treehouse as pool engine)
- workmux is the closest off-the-shelf tool: tmux-native, with a dashboard.
  It is single-repo per worktree and would replace the picker. Rejected.
- claude-squad and agent-deck are single-repo and replace fzf with their
  own TUI. Rejected.
- The existing hook, state files and picker are sound foundations. Adding
  a `task` CLI and manifests to them costs the least for what is wanted.

**When a session gets a worktree** (decided: on first write)
- Sessions start in the main checkout of their primary repo. Reading and
  asking questions costs no slot. A slot is leased when Claude first needs
  to write in a repo.
- Leasing a slot at creation for every session was rejected. It would
  exhaust the pools with idle read-only sessions.

## Phasing

| Phase | Content | This spec |
|---|---|---|
| 0 | Hook records title and ticket. Picker shows them, sorts by priority, opens windows at the session's cwd, `prefix n` | detailed |
| 1 | `task` CLI and manifests, creation flow, meta and filter screens, multi-repo, worktree windows, park/resume/done. Worktrees via plain `git worktree add` under one root. Minimal patch to `implement-feature`/`finish-feature` | detailed |
| 2 | `task` internals switch to treehouse lease/return. `WorktreeCreate`/`WorktreeRemove` hooks. Pool root in `additionalDirectories` | outline |
| 3 | PreToolUse guards. Align `implement-feature`, `finish-feature`, `review-locally` | outline |

Phases 0 and 1 are what gets planned next. Phases 2 and 3 are recorded so
Phase 1 doesn't make choices that block them.

## Concepts

### Manifest

One JSON file per task in `${XDG_STATE_HOME:-$HOME/.local/state}/claude-tasks/<task-id>.json`.
Only the `task` CLI writes it, using write-to-temp then `mv`, the same
pattern as `claude-session-hook`. Every reader re-reads it when used, so
changes mid-session (a priority change, an added repo) show up everywhere
immediately.

```json
{
  "id": "t-3f9a1c",
  "session_id": "4f1c…",
  "title": "Tenant export for ESG report",
  "title_source": "haiku",
  "ticket": "PLAT-123",
  "prio": "medium",
  "tags": ["feature"],
  "tmux_session": "t-3f9a1c",
  "launch_dir": "/Users/olekopke/Projects/api-server",
  "repos": {
    "api-server": { "main": "/Users/olekopke/Projects/api-server",
                    "worktree": "/Users/olekopke/.claude-worktrees/api-server-t-3f9a1c",
                    "start_commit": "9c2e…" },
    "frontend":   { "main": "/Users/olekopke/Projects/frontend",
                    "worktree": null }
  },
  "primary": "api-server",
  "previous_session_ids": [],
  "owns_tmux_session": true,
  "ephemeral": false,
  "created_at": 1764240000,
  "parked": false
}
```

- `id` is generated by `task new` before Claude starts (`t-` plus 6 hex
  characters). It reaches the session as the `CLAUDE_TASK_ID` environment
  variable, the same mechanism `CLAUDE_SESSION_NAME` uses today.
- `session_id` is filled in by the SessionStart hook. If
  `claude --session-id <uuid>` works (unverified), `task new` can set it
  up front instead. That is the builder's call.
- `repos.<name>.worktree` is `null` until a worktree is leased. The branch
  is not stored; readers ask git. `start_commit` is recorded at lease time
  for the safety rule.
- `previous_session_ids`, `owns_tmux_session` and `ephemeral` are explained
  under One task, one conversation and Ad hoc sessions.
- `launch_dir` is where Claude was started. Transcripts are keyed by it, so
  resume must start Claude there.
- `title_source` is `haiku`, `user` or `prompt` (fallback). A `user` title is
  never overwritten.

The live state file written by `claude-session-hook`
(`~/.cache/claude-sessions/<session_id>.json`) is unchanged in purpose. It
holds the live status and pane and still disappears with the session. The
manifest is the durable part.

### Priority

`low | medium | high`, displayed as `L / M / H`. Defaults:
- `medium` via enter.
- `low` via shift-enter (scratch).
- `low` for sessions the hook registers itself (see Ad hoc sessions).

### Tags

The tag set is fixed and hardcoded in one place, a bash array in `task`.
There is no way to add tags at runtime.

| Tag | Key | Meaning |
|---|---|---|
| feature | f | building something that ends in an MR |
| debug | d | tracking down a bug or odd behavior, fix included |
| review | r | reviewing someone else's MR |
| qrf | q | QRF duty: alert triage, incident analysis, runbooks |
| ops | o | deploys and infrastructure (no alert involved) |
| renovate | n | Renovate and dependency MRs |
| refinement | e | refining tickets and epics |
| setup | s | setting up environments, repos, services, tooling |
| devex | v | developer experience, shared skills, plugins, CLAUDE.md, templates |
| scratch | x | quick question, throwaway |

The priority letters `l`, `m` and `h` don't collide with any tag key.

### Task lifecycle (decided)

A task created through `task new` lives **until it is explicitly removed**:

- **Removed:** `ctrl-x`, `alt-k` sweep or `task done`. The manifest is
  archived (`claude-tasks/archive/`) and disappears from the picker.
  Worktrees are removed if safe and otherwise kept and reported.
- **Only closed:** Claude exits, the tmux session is killed, tmux or the
  machine restarts. The manifest stays and the task shows as dormant.
  Pressing enter in the picker runs `task resume`, which rebuilds the tmux
  session and resumes the conversation in the same worktrees.

Ad hoc sessions differ only while they are `ephemeral` (see Ad hoc
sessions).

### One task, one conversation (decided)

A task tracks **the latest conversation in its `claude` window**.

- After `/clear`, the task's title, ticket, priority, tags, worktrees and
  tmux session stay as they were.
- Everything that addresses the task (picker row, windows, review, resume,
  done) keys on the task id, so it keeps working. Only `session_id`
  changes.
- `/compact` keeps the same session id and changes nothing.

- `CLAUDE_TASK_ID` is set only on the `claude` window's command, not
  tmux-session-wide. A `claude` started by hand in one of the task's shell
  windows is therefore an ad hoc session, not part of the task.
- When SessionStart fires with a new `session_id` for the same task (after
  `/clear`, or `/resume` of another conversation in that pane), the manifest
  switches to it. The old id is appended to `previous_session_ids`.
  `task resume` brings back the latest one.

### Ad hoc sessions (my call)

If `claude` is started outside `task` (no `CLAUDE_TASK_ID`), the SessionStart
hook creates a manifest for it when **all** of these hold:

- `TMUX_PANE` is set;
- the session isn't one of our own background title runs
  (`CLAUDE_TASK_INTERNAL=1`, which the Haiku title spawn sets);
- the session isn't a `claude -p` run. If the hook can't detect that, the
  `TMUX_PANE` check covers most cases.

Such a manifest gets priority `low`, no tags, the cwd's repo as primary with
no worktree, the pane's tmux session, and `ephemeral: true`.

- On SessionEnd, an ephemeral manifest is archived, so dead ad hoc sessions
  disappear from the picker as they do today. Any edit through `task meta`
  or `task rename` sets `ephemeral: false`, which turns the session into a
  real task that survives SessionEnd.
- SessionEnd doesn't fire when tmux is killed or the machine restarts. So
  `task ls` also archives every ephemeral manifest whose pane is no longer
  live.
- Every manifest records `owns_tmux_session`: `true` for `task new`, `false`
  for ad hoc. `park`, `done` and `ctrl-x` kill the whole tmux session only
  when it's owned. Otherwise they kill only the Claude window, matching
  today's `kill_target`.

This is a safety net, not a supported path.

## Components

### `bin/task` (new, Phase 1)

A bash script in the style of `claude-new` and `timer`: `set -euo pipefail`,
`/usr/bin/jq`, homebrew bash, small functions. Subcommands:

| Command | Does |
|---|---|
| `task new [--prio P] [--tags a,b] <repo-dir>...` | Generates an id and writes the manifest. Creates tmux session `<id>` with window `claude` running `claude --add-dir <other repos' main checkouts>` in the first repo's main checkout, with `CLAUDE_TASK_ID` set. The command drops to `$SHELL` when Claude exits, as `claude-new` does. Switches to the session. |
| `task create` | The interactive creation flow (below), run from the picker's `ctrl-c`. |
| `task meta <id>` | Letter-key screen to edit priority and tags. |
| `task filter` | Letter-key screen to edit the picker filter. |
| `task add <repo>` | Leases a worktree for `<repo>` in the current task and prints its absolute path. Adds the repo to the manifest if it's new. Usable by Claude through Bash and by the picker. |
| `task open --shell\|--nvim\|--review <id> [repo]` | Opens or switches to a window in the task's tmux session (see Worktree windows). |
| `task rename <id> <title>` | Sets the title with `title_source=user`. |
| `task park <id>` | Kills the tmux session and sets `parked=true`. |
| `task resume <id>` | Recreates the tmux session in `launch_dir` running `claude --resume <session_id> --add-dir …` (every non-primary repo's worktree, or main checkout if no worktree, plus the primary's worktree if one exists). Clears `parked`. |
| `task done <id>` | Removes every worktree that is *safe* (below), kills the tmux session (or only the Claude window if not owned) and moves the manifest to `claude-tasks/archive/`. Unsafe worktrees are kept and reported. If any remain, the manifest stays, listing them. |
| `task sweep` | Runs `done` for every task tagged `scratch` whose state is idle or your-turn, or that has no live pane. Reports the ones it skipped and why. |
| `task ls [--json]` | Lists manifests merged with live state; used by the picker. |

**When a worktree is safe to remove (decided).** No uncommitted or
untracked changes, **and** at least one of:

1. HEAD is contained in some remote-tracking branch
   (`git branch -r --contains HEAD` is non-empty, after `git fetch --prune`);
2. HEAD is still the commit the worktree was created at, so nothing was
   ever committed (the start commit is recorded in the manifest at lease
   time);
3. the branch's upstream is `[gone]` **and** `glab mr list --merged
   --source-branch <branch>` returns an MR. This covers squash merges.

Anything else is kept, with the reason reported. A worktree is never forced.

**Resolving the current task** for `add`, inside Claude's Bash: use
`$CLAUDE_TASK_ID`, else the session whose live state file records the
current `$TMUX_PANE`, and that session's manifest. If neither resolves,
fail with a clear message. The tmux session name is not used: several
tasks can share one (ad hoc sessions, or a `claude` started by hand in a
task's shell window).

**Worktree leasing in Phase 1.** `git -C <main> worktree add --detach
~/.claude-worktrees/<repo>-<id> origin/<default>` after a `git fetch`. The
default branch is resolved as in `open-review-windows.sh`.

- **Path (decided):** one dedicated root, `~/.claude-worktrees/<repo>-<id>`,
  rather than next to the main checkout.
- **Settings (decided):** that root is added once to
  `permissions.additionalDirectories` in `~/.claude/settings.json`, and to
  the auto-mode trust text that today names only `api-server-*`. Claude can
  then write in any task worktree without a prompt, including ones leased
  mid-session. Phase 2 replaces this root with the pool root the same way.
- Claude creates its branch inside the worktree.
- If the repo already has a worktree for this task, `add` prints the
  existing path, so it's idempotent.

**Telling Claude.** SessionStart hook output (`additionalContext`) gives
Claude:
- the task id and its repos with their main checkouts and worktrees;
- the rule: "Do not edit files in a main checkout. Before the first edit in
  a repo, run `task add <repo>` and work in the printed path. Do not run
  `git worktree add` yourself."

In Phase 1 this instruction is the only enforcement. Phase 3 adds hooks.

### Creation flow (`task create`, Phase 1)

1. fzf `--multi` over the sessionizer directory list. Factor `find_dirs`
   out of `claude-new` into something both can use, for example a small
   `bin/sessionizer-dirs` helper (builder's call).
2. Keys:
   - `enter` → meta screen (priority `medium`, no tags) → `task new`.
   - `shift-enter` → `task new --prio low --tags scratch` straight away.
   - `esc` → back to the picker.

   With no marked entries, the highlighted one is used.
3. **shift-enter feasibility is unverified.** fzf only sees it when tmux has
   `extended-keys on` and the terminal sends CSI-u. Verify first. If it
   can't be made reliable, bind `alt-enter` instead and update the header.

### Letter-key screens (`task meta`, `task filter`, Phase 1)

A shared bash renderer: `read -rsn1` in a loop, redrawn on every key, no
fzf. The screen has no text input, so plain letters are used. This avoids
the clash with `ctrl-m` (= Enter), `ctrl-h` (= Backspace) and
vim-tmux-navigator's `ctrl-h/j/k/l`.

- **Meta:** `l/m/h` select one priority. Tag letters toggle. `enter`
  saves, `esc` cancels.
- **Filter:** `l/m/h` toggle priorities (multi-select). Tag letters toggle.
  `0` clears all. `enter` saves, `esc` cancels.
  - Semantics: priority ∈ selected (or any, if none selected) AND (has any
    selected tag, or any, if none selected).
  - Rows in state `needs-you` always pass the filter.
  - Persisted in `${XDG_CACHE_HOME:-$HOME/.cache}/claude-tasks/filter`.

Layout (meta; filter is the same with `✓` on priorities):

```
new session · api-server, frontend

prio   [l] low   [m] medium ●   [h] high

tags   [f] feature     [d] debug
       [r] review      [q] qrf
       [o] ops         [n] renovate
       [e] refinement  [s] setup
       [v] devex       [x] scratch

⏎ start   esc back
```

### Picker v2 (`bin/claude-session-picker`, Phases 0 and 1)

Evolves the existing script; it isn't rewritten from scratch.

- **Rows** come from `task ls` (Phase 1) or from the state files (Phase 0).
  Columns: state dot, prio letter, title (ticket-prefixed if set), tags,
  state, repos (joined `·`), prompt or message snippet, age.
- **Sort:** state rank (as today) → prio (H, M, L) → recency. Dormant
  tasks (manifest with no live pane, or `parked`) go last.
- **Header:** the active filter on the left, then the key list.
- The named/all toggle (`ctrl-f`) is removed; the filter screen replaces it.
- The preview stays as it is (live pane capture). For dormant tasks it
  shows the manifest summary instead.

| Key | Action |
|---|---|
| enter | Jump to a live session, or `task resume` a dormant one |
| ctrl-c | `task create` (as today) |
| ctrl-t | `task meta` |
| ctrl-/ | `task filter`, then reload |
| ctrl-o | Open a shell window |
| ctrl-v | Open an nvim window |
| ctrl-r | Open a review window |
| alt-a | `task add`: pick a repo with fzf over the sessionizer dirs |
| alt-r | Rename |
| ctrl-z | Park |
| ctrl-x | Kill: today's behavior for live panes. For tasks, `task done` when safe, otherwise report and keep |
| alt-k | `task sweep` (replaces today's `ctrl-k` "kill ad-hoc") |

These keys leave fzf's own editing and navigation keys alone
(`ctrl-a/b/d/e/g/j/k/n/p/u/w/y`). `ctrl-/` arrives as `ctrl-_` in most
terminals; fzf accepts `ctrl-/`. The builder verifies it, and falls back to
`alt-f` if it doesn't work.

### Worktree windows (`task open`, Phase 1; Phase 0 variant)

- **Candidates:** each repo in the manifest, using its worktree if one is
  leased and its main checkout otherwise. With one candidate it opens
  directly. With several, fzf shows `repo  path  branch`.
- **Window:** created in the task's tmux session, named
  `<repo>:sh|nvim|review`. If a window with that name already exists, it
  switches to it instead of opening a second one. After creating the
  window, it switches the client to it.
- **Review:** the tuicr logic of
  `~/.claude/skills/review-locally/scripts/open-review-windows.sh` (base
  merge-base, `dirty` / `no-commits` handling, shell left behind after quit)
  is reused, not duplicated. Either extract it into a callable helper or add
  a window-name and foreground option to that script; the builder picks.
- **Phase 0 variant:** no manifest yet. The only candidate is the session's
  live cwd from the state file (as `tmux-claude-cwd` resolves it).

### `prefix n` (Phase 0)

A tmux binding to a small script that jumps to the next session in
`needs-you` or `your-turn`, ordered by prio then age. It cycles past the
current one.

### Hook changes (`bin/claude-session-hook`, Phases 0 and 1)

- **Title.**
  - Use `session_title` from the hook input when present.
  - Whether Claude's automatic Haiku title reaches hooks is unverified. If
    it doesn't, on the first UserPromptSubmit of a session with no title,
    spawn a detached `claude -p --model claude-haiku-5-5` that turns the
    prompt into a ≤6-word title and writes it into the manifest
    (`title_source=haiku`).
  - Until a title exists, the first 60 characters of the prompt are the
    title (`title_source=prompt`).
- **Pushing renames to Claude.** On UserPromptSubmit and SessionStart, if
  the manifest has a `user` title that differs from the `session_title`
  input, return `sessionTitle` so Claude's own title (and
  `claude --resume <name>`) match.
- **Ticket.** The first Jira key of a known project (`PLAT`, `CN`, `DATA`,
  `EX`, `AN`, `PROD`, kept in one array) in the first prompt, if the
  manifest has no ticket. A generic `[A-Z]+-[0-9]+` pattern was rejected
  because it matches `UTF-8`, `SHA-256` and `CVE-2024`.
- **Task linkage.** With `CLAUDE_TASK_ID` set, SessionStart writes
  `session_id` and `launch_dir` into the manifest. Without it, it creates
  the ad hoc manifest.
- **tmux session name.** Once a title exists, rename the tmux session to a
  slug of the title (≤24 characters, unique by suffix) and update
  `tmux_session`. This is the builder's call; it can be dropped if it
  causes switching glitches.
- **Writes and SessionEnd.** Manifest writes from the hook go through the
  `task` CLI (for example `task _set <id> key value`) so there's one writer.
  SessionEnd still deletes the live state file and never the manifest.

In Phase 0, the title and ticket go into the live state file, because
manifests don't exist yet.

### Skill patches (Phase 1, decided)

A minimal change, so feature work is tracked from day one:

- **`implement-feature`, Phase 4 "Worktree":** replace "create your own
  worktree with `git worktree add` at `<repo>-<TICKET>-<epoch>`, never
  reuse" with:
  - Run `task add <repo>` and work in the printed path.
  - That worktree belongs to this task alone. `task add` guarantees this, so
    the old "never reuse" rule is replaced, not kept.
  - The worktree contract for subagents (absolute path, verify toplevel and
    branch) stays unchanged.
  - Outside a task (`task add` fails to resolve one), fall back to the old
    behavior.
- **`finish-feature`:**
  - Phase 1 resolves `$WORKTREE` from the manifest when it's run inside a
    task.
  - Phase 6 replaces `git worktree remove` with `task done <id>` when the
    worktree belongs to a task. The safety rule above then applies.
  - For a multi-repo task, it pushes and opens an MR per repo with a
    worktree before calling `task done`.
- `review-locally` keeps working unchanged in Phase 1. Its switch to
  `task open --review` stays in Phase 3.

### `claude-new`

Removed in Phase 1. Its `find_dirs` moves to the shared helper, and
`@claude_name` handling is dropped; `kill_target` uses the manifest
instead. `tmux-sessionizer` still hides sessions that have the
`@claude_name` option, so `task new` sets `@claude_task` and the sessionizer
filter is switched to it.

## Phase 2 outline (pool)

- Add treehouse. `task add`/`done` call `treehouse get --lease --json` /
  `treehouse return` instead of `git worktree add/remove`. Before
  `return`, `task done` still checks clean and pushed. Whether treehouse
  itself refuses is unverified.
- `WorktreeCreate`/`WorktreeRemove` hooks in `~/.claude/settings.json`
  (not a plugin, since plugin hooks don't fire with `--tmux`) call
  `task add <repo>` and `task release`, so `claude -w` and, if verified,
  `EnterWorktree` go through the pool.
- Add the pool root to `permissions.additionalDirectories`.
- Docker compose: a reused slot keeps its directory name and so its compose
  project name. `finish-feature`'s ownership check still applies.

## Phase 3 outline (enforce and align skills)

- A PreToolUse hook on Bash rejects `git worktree add` with "use
  `task add <repo>`".
- A PreToolUse hook on Edit/Write rejects writes into a main checkout of a
  sessionizer repo with "run `task add <repo>` first". Reads and git reads
  pass.
- Drop the outside-a-task fallback from the Phase 1 skill patches.
- `review-locally` calls `task open --review`.

## Testing

Follow `bin/tmux-claude-cwd-test`: a bash test script per component that
points `XDG_STATE_HOME`/`CLAUDE_SESSIONS_DIR` at a temp dir, uses throwaway
git repos for worktree tests, and needs no running tmux server. Factor tmux
calls behind a function that tests can stub.

Logic that must be covered:
- manifest create, set and merge;
- current-task resolution;
- idempotent `add`;
- `done` safety rule, all three branches plus a dirty tree, an unpushed
  commit and a gone upstream with no merged MR (stub `glab`), and the
  partial-success case;
- the ad hoc `ephemeral` lifecycle, including the orphan cleanup in
  `task ls`, and `owns_tmux_session`;
- a non-ephemeral task surviving SessionEnd and showing as dormant;
- session id switching on `/clear`;
- sweep selection;
- filter semantics, including the `needs-you` bypass;
- ticket extraction;
- not overwriting a `user` title;
- sort order.

## Unverified, check before relying on it

1. Whether shift-enter reaches fzf inside a tmux popup (extended keys).
   Fallback: alt-enter.
2. Whether Claude's automatic title reaches hooks as `session_title`.
   Fallback: a detached Haiku call.
3. `claude --session-id <uuid>`. Fallback: the hook records `session_id`.
4. Whether `ctrl-/` reaches fzf. Fallback: `alt-f`.
5. Phase 2: whether `EnterWorktree` fires `WorktreeCreate`, and whether
   treehouse `return` refuses unpushed work.
6. Whether CLAUDE.md files in `--add-dir` repos are loaded, possibly via an
   env flag. This affects how much repo guidance Claude sees for secondary
   repos.

## Left to the builder

- The exact column widths, colors and the clipping helper, reusing
  `clip_pad`.
- Where shared helpers live: `sessionizer-dirs`, the review-window helper,
  and the letter-screen renderer.
- How to slug the tmux session name, or whether to rename at all.
- The internal `task _set` interface used by the hook.
