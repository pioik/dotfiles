# Claude Task Workflow (Phases 0 and 1) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Every Claude session is a task with a durable manifest (title, ticket, priority, tags, repos and worktrees). `prefix C` lists, creates, filters, opens, parks, resumes and finishes tasks.

**Architecture:**
- **`bin/task`** is a new bash CLI and the only writer of manifests (`~/.local/state/claude-tasks/<id>.json`). Its logic is split into sourced libraries under `bin/lib/`.
- **`claude-session-hook`** keeps its live state files and links Claude sessions to manifests through `task _…` subcommands.
- **`claude-session-picker`** turns into a front end for `task ls`.
- **Worktrees** come from plain `git worktree add` under `~/.claude-worktrees` (the pool arrives in Phase 2).

**Tech Stack:** bash 5 (homebrew, `#!/usr/bin/env bash`), `/usr/bin/jq`, fzf, tmux, git, glab, Claude Code hooks.

**Spec:** `docs/superpowers/specs/2026-11-27-claude-task-workflow-design.md`

## Global Constraints

- **Prerequisite:** `bin/claude-session-picker`, `.config/tmux/tmux.conf` and `.config/tmux-sessionizer/tmux-sessionizer.conf` have uncommitted changes on `main`. The user **commits** them (not stashes) before execution starts. The plan depends on them: Task 14 builds on the picker's `kill_target`, `kill_unnamed`, `ctrl-f` toggle and `ctrl-k`, and `sessionizer-dirs` must list the new `TS_LITERAL_PATHS` entry `~/.claude`.
- **Branch:** `feat/claude-task-workflow`, created from an up-to-date `origin/main`.
- **Workspace: a git worktree, never the live checkout.** `~/bin` is a symlink to `~/dotfiles/bin`, and `~/.claude/settings.json` runs `$HOME/bin/claude-session-hook` for every Claude session. Editing the hook or `bin/task` in the live checkout would change every running session mid-task. Tasks 2–17 run in a worktree of the branch (superpowers:using-git-worktrees). Automated tests run there.
- **Live checks run at phase gates.** Manual checks that need the real tmux, picker or hook (Tasks 4, 5, 11, 12, 13, 16, 17) are collected into the Phase 0 gate and Task 17. A gate merges the branch into the live checkout's `main` (fast-forward), reloads tmux, and then runs them.
- **Scripts call siblings by their own dir**, not `~/bin`: `SCRIPT_DIR="$(dirname "$(realpath "$0")")"`, then `"$SCRIPT_DIR/<name>"`. Tests in the worktree therefore exercise the worktree's code. This also replaces the picker's hardcoded `~/bin/claude-new`.
- **Scripts:** `set -euo pipefail`, `JQ="${JQ:-/usr/bin/jq}"`, small functions (≤ ~40 lines), named constants, no compound shell one-liners in docs.
- **Manifest dir:** `${CLAUDE_TASKS_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/claude-tasks}`. Archive: `<dir>/archive/`.
- **Worktree root:** `${CLAUDE_WORKTREES_ROOT:-$HOME/.claude-worktrees}`. Path: `<root>/<repo>-<id>`.
- **Live state dir (unchanged):** `${CLAUDE_SESSIONS_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/claude-sessions}`.
- **Filter file:** `${XDG_CACHE_HOME:-$HOME/.cache}/claude-tasks/filter`.
- **Task id:** `t-` plus 6 lowercase hex characters. Env var `CLAUDE_TASK_ID`, set only on the claude window's command.
- **Internal runs:** `CLAUDE_TASK_INTERNAL=1` marks our own background `claude -p` runs.
- **Priority:** `low|medium|high`, displayed `L/M/H`. Defaults: enter `medium`; shift-enter `low` + `scratch`; ad hoc `low`.
- **Tags (fixed, in this order):** feature f, debug d, review r, qrf q, ops o, renovate n, refinement e, setup s, devex v, scratch x. Priority letters are `l m h`.
- **Haiku model id:** `claude-haiku-5-5`.
- **Ticket keys:** `TICKET_PROJECTS=(PLAT CN DATA EX AN PROD)`, a named array in one place. Regex: `(^|[^A-Za-z0-9])(PLAT|CN|DATA|EX|AN|PROD)-[0-9]+([^A-Za-z0-9]|$)`, built from the array. This deviates from the spec's generic `\b[A-Z][A-Z0-9]+-[0-9]+\b`, which also matched `UTF-8`, `SHA-256`, `ISO-8601` and `CVE-2024`. The spec has been updated to match.
- **Tests:** `bin/<name>-test` in the style of `bin/tmux-claude-cwd-test`. They use temp dirs, throwaway git repos and no tmux server. External commands go through `TASK_TMUX`, `TASK_GLAB`, `TASK_CLAUDE` (default `tmux`, `glab`, `claude`), so tests can pass stub scripts. The suite ends with `N checks, 0 failures`.
- **`task` from the hook:** called through `TASK_BIN`, which defaults to `$HOME/bin/task`. That is an absolute path, like the hook entries in `settings.json`. A Taskwarrior `task` on `PATH` (it often comes with timewarrior) can therefore never take over the hook's calls.
- **Commits:** Conventional Commits. Refactors get their own commits. End each message with `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`.
- **Files outside the repo:** `~/.claude/skills/*` and `~/.claude/settings.json` are not under git. Before editing one, copy it to `<file>.bak-20261127`, and note the change in the task's commit message body.

## Review Focus

1. **Repo paths with spaces or a trailing slash.** `task new ~/Projects/foo/` must key the repo as `foo` and work. → Task 7 `test_repo_key_strips_trailing_slash`.
2. **A worktree folder deleted by hand, while the manifest still points to it.** `task open` and `task done` must not crash: `open` falls back to the main checkout, and `done` treats the worktree as gone and drops it from the manifest. → Task 8 `test_done_handles_missing_worktree_dir`, Task 13 `test_open_missing_worktree_falls_back_to_main`.
3. **Two hook events racing on the same manifest.** For example, a title write and a session link at once must not lose either field. A lock left behind by a killed writer must not block the manifest forever. → Task 7 `test_set_is_atomic_under_concurrent_writes` (lock via `mkdir` lock dir), `test_stale_lock_is_broken`, `test_lock_timeout_fails_loudly`.
4. **The repo has no `origin` or no default branch.** `task add` must fail with a clear message and leave no half-made worktree or manifest entry. → Task 8 `test_lease_without_origin_fails_cleanly`.
5. **A picker row for a session that started before the upgrade** (state file, no manifest). It must still appear and still be killable. → Task 9 `test_ls_includes_unregistered_live_sessions`.
6. **`task add` resolving the wrong task.** Two ad hoc Claudes in one tmux session, or a `claude` started by hand in a task's shell window, must each resolve to their own manifest (or to none), never to a neighbor. → Task 9 `test_add_resolves_by_pane_not_tmux_session`, `test_add_from_hand_started_claude_in_task_session`.
7. **The Haiku title run feeding back into the hook.** The internal `claude -p` must not create a picker row or a manifest, and must not be spawned again while one is pending. → Task 10 `test_internal_runs_are_ignored_entirely`, `test_haiku_spawned_once_while_pending`.

---

## File map

| File | Status | Responsibility |
|---|---|---|
| `docs/superpowers/notes/2026-11-27-task-workflow-verification.md` | Create | Findings from the verification spike (Task 1) |
| `bin/sessionizer-dirs` | Create | Prints sessionizer candidate dirs (moved out of `claude-new`) |
| `bin/sessionizer-dirs-test` | Create | Tests for it |
| `bin/claude-session-hook` | Modify | Phase 0: title and ticket in state. Phase 1: manifest linkage via `task` |
| `bin/claude-session-hook-test` | Create | Hook tests |
| `bin/claude-session-picker` | Modify | Phase 0 columns and keys. Phase 1: front end for `task ls` |
| `bin/claude-session-picker-test` | Create | Row formatting and sort tests |
| `bin/claude-next-waiting` | Create | `prefix n` jump |
| `bin/claude-next-waiting-test` | Create | Ordering tests |
| `bin/lib/task-manifest.sh` | Create | Manifest CRUD, lookup, archive, lock |
| `bin/lib/task-worktree.sh` | Create | Lease, safety rule, removal |
| `bin/lib/task-screen.sh` | Create | Letter-key screens, filter predicate |
| `bin/task` | Create | CLI dispatch and commands |
| `bin/task-test` | Create | Tests for `task` and the libs |
| `bin/claude-new` | Delete (Task 15) | Replaced by `task create` |
| `bin/tmux-sessionizer` | Modify | Hide `@claude_task` sessions |
| `.config/tmux/tmux.conf` | Modify | `prefix n`, `extended-keys` (if Task 1 says so) |
| `~/.claude/skills/review-locally/scripts/open-review-windows.sh` | Modify (no git) | `--session`, `--name`, `--focus` options |
| `~/.claude/settings.json` | Modify (no git) | Worktree root in `additionalDirectories` and auto-mode trust text |
| `~/.claude/skills/implement-feature/SKILL.md` | Modify (no git) | Phase 4 uses `task add` |
| `~/.claude/skills/finish-feature/SKILL.md` | Modify (no git) | Resolves via manifest, ends with `task done` |

Dependency order:
- **Phase 0:** 1 → 2 → 3 → 4 → 5 → Phase 0 gate.
- **Phase 1:** 6 → 7 → 8 → 9 → (10, 11, which are independent of each other) → (12, 13) → 14 → 15 → 16 → 17 (the Phase 1 gate).

---

## Phase 0

### Task 1: Verification spike

Settle the spec's "Unverified" items before any code depends on them. This task produces no product code.

**Files:**
- Create: `docs/superpowers/notes/2026-11-27-task-workflow-verification.md`

**Interfaces:**
- Produces: a notes file with one line per item: `<item>: yes|no — <evidence> — <consequence for tasks N>`. Tasks 3, 10, 12 and 14 read it.

- [ ] **Step 1: shift-enter in fzf inside a tmux popup.** Run `tmux display-popup -E "printf 'a\nb\n' | fzf --bind 'shift-enter:become(echo SHIFT {})' --bind 'enter:become(echo ENTER {})'; read"` and press shift-enter. If it prints `ENTER`, retry after `tmux set -g extended-keys on`, then `tmux set -as terminal-features 'xterm*:extkeys'`. Record which config (if any) makes `SHIFT` print. If none does, the creation key is `alt-enter`.
- [ ] **Step 2: ctrl-/ and ctrl-z in fzf inside a popup.** Same harness with `--bind 'ctrl-/:become(echo SLASH)' --bind 'ctrl-z:become(echo PARK)'`. If ctrl-/ doesn't work, the filter key is `alt-f`. If ctrl-z suspends fzf or the popup instead of printing `PARK`, the park key is `alt-z` (ctrl-z is the terminal's suspend key, which the spec's anti-goals protect).
- [ ] **Step 3: Hook input fields.** Add a temporary `SessionStart`/`UserPromptSubmit` hook in a scratch project's `.claude/settings.local.json` that appends stdin to a temp file. Start `claude`, send one prompt, wait for the auto title, send a second prompt, run `/rename foo`, send a third, then `/clear`. Record:
  - whether `session_title` appears, and in which events;
  - the `source` field values on SessionStart (expect `startup`, `clear`);
  - the `reason` field on SessionEnd.

  Delete the scratch hook afterwards.
- [ ] **Step 4: `sessionTitle` output format.** Ask the claude-code-guide agent for the exact JSON a `UserPromptSubmit` hook returns to set the session title, and test it once with the scratch hook.
- [ ] **Step 5: `claude --session-id`.** Run `claude --help` and check for `--session-id`. If it exists, start `claude --session-id <uuidgen>` and confirm the hook's `session_id` equals it.
- [ ] **Step 5b: Resuming an empty conversation.** Start `claude`, quit without a prompt, then run `claude --resume <that session_id>`. Record whether it errors out (and its exit code) or starts empty. Task 14's resume fallback depends on this.
- [ ] **Step 6: Write the notes file and commit.**

```bash
git add docs/superpowers/notes/2026-11-27-task-workflow-verification.md
git commit -m "docs(claude): record verification results for the task workflow"
```

### Task 2: Extract `sessionizer-dirs` (refactor)

**Files:**
- Create: `bin/sessionizer-dirs`, `bin/sessionizer-dirs-test`
- Modify: `bin/claude-new` (`find_dirs` → call `sessionizer-dirs`)

**Interfaces:**
- Produces: `sessionizer-dirs` prints one absolute dir per line, using the same semantics as today's `claude-new` `find_dirs` (`TS_SEARCH_PATHS`, `TS_EXTRA_SEARCH_PATHS` with `:depth`, `TS_MAX_DEPTH`, plus `TS_LITERAL_PATHS` as in `tmux-sessionizer`). Config is read from `$XDG_CONFIG_HOME/tmux-sessionizer/tmux-sessionizer.conf`.

- [ ] **Step 1: Write the failing tests.** Use a temp `XDG_CONFIG_HOME` with a conf that sets `TS_SEARCH_PATHS=($ROOT/a)`, `TS_EXTRA_SEARCH_PATHS=($ROOT/b:2)` and `TS_LITERAL_PATHS=($ROOT/lit)`.
  - `test_depth_one_lists_children`: `$ROOT/a/x` is listed and `$ROOT/a/x/y` is not.
  - `test_extra_path_depth_suffix`: `$ROOT/b/x/y` is listed.
  - `test_literal_paths_listed_verbatim`: `$ROOT/lit` is listed and its children are not.
  - `test_git_dirs_pruned`: no line ends in `/.git`.
- [ ] **Step 2: Run `bash bin/sessionizer-dirs-test`.** Expected: fails, because the command is not found.
- [ ] **Step 3: Implement `bin/sessionizer-dirs`** by moving `find_dirs` from `claude-new` and adding the `TS_LITERAL_PATHS` loop from `tmux-sessionizer`. Replace `claude-new`'s `find_dirs` body with `sessionizer-dirs`.
- [ ] **Step 4: Run the test again.** Expected: `4 checks, 0 failures`. Manually check that `claude-new --list` still lists the same dirs as before.
- [ ] **Step 5: Commit** `refactor(bin): extract sessionizer-dirs from claude-new`.

### Task 3: Hook records title and ticket (Phase 0)

**Files:**
- Modify: `bin/claude-session-hook`
- Create: `bin/claude-session-hook-test`

**Interfaces:**
- Produces: the state file gains `.title` (string), `.title_source` (`claude|prompt`) and `.ticket` (string or absent). The picker (Task 4) reads them.

- [ ] **Step 1: Write the failing tests.** Feed JSON on stdin with `CLAUDE_SESSIONS_DIR` set to a temp dir:
  - `test_session_title_is_recorded`: a UserPromptSubmit with `session_title:"Fix poll"` gives `.title=="Fix poll"` and `.title_source=="claude"`.
  - `test_prompt_fallback_title`: no `session_title`, prompt of 80 chars → `.title` is the first 60 chars and `.title_source=="prompt"`.
  - `test_fallback_never_overwrites_claude_title`: a claude title, then a prompt without `session_title` → the title is unchanged.
  - `test_ticket_extracted_once`: prompt "look at PLAT-123 and DATA-9" → `.ticket=="PLAT-123"`. A later prompt with "CN-4" keeps `PLAT-123`.
  - `test_no_ticket_for_lowercase`: "plat-123" → no `.ticket`.
  - `test_ignores_non_ticket_tokens`: "fix the UTF-8 export, see SHA-256 and CVE-2024-1 for PLAT-12" → `.ticket=="PLAT-12"`.
  - `test_ticket_needs_word_boundary`: "XPLAT-12" and "PLAT-12x" → no `.ticket`.

  (Field name per Task 1. If Task 1 found no `session_title`, keep only the fallback tests.)
- [ ] **Step 2: Run `bash bin/claude-session-hook-test`.** Expected: the new tests FAIL.
- [ ] **Step 3: Implement.** Add `--arg title`, `--arg title_source` and `--arg ticket` to the existing jq update, with the precedence the tests pin. Extract the ticket with bash `[[ =~ ]]` and the regex from the constraint, built from `TICKET_PROJECTS`. Take the key from `BASH_REMATCH`.
- [ ] **Step 4: Run the tests.** Expected: all pass.
- [ ] **Step 5: Commit** `feat(claude-hook): record session title and ticket`.

### Task 4: Picker shows title and ticket, opens windows at cwd (Phase 0)

**Files:**
- Modify: `bin/claude-session-picker`, `~/.claude/skills/review-locally/scripts/open-review-windows.sh`
- Create: `bin/claude-session-picker-test`

**Interfaces:**
- Consumes: Task 3 state fields.
- Produces:
  - `claude-session-picker --format-row <state-file>` prints one tab-separated row (used by tests).
  - `open-review-windows.sh` accepts `--session <tmux-session> --name <window-name> --focus` before its paths. Defaults keep today's behavior.
  - `claude-session-picker --open <shell|nvim|review> <pane>` opens or switches to the window `<repo>:<sh|nvim|review>` in the pane's tmux session, at the cwd `tmux-claude-cwd` resolves.

- [ ] **Step 1: Write the failing tests.**
  - `test_row_label_prefers_ticket_and_title`: title "Fix poll", ticket "PLAT-1" → label column `PLAT-1 Fix poll`.
  - `test_row_label_falls_back_to_project`: no title → `project` (as today).
  - `test_open_reuses_existing_window`: a stub `TASK_TMUX` whose `list-windows` returns `api-server:sh` → `select-window` is called and `new-window` is not.
  - `test_default_filter_is_all`: `--rows` without a filter file lists a state file that has a title and no `name`.
- [ ] **Step 2: Run `bash bin/claude-session-picker-test`.** Expected: FAIL.
- [ ] **Step 3: Implement.**
  - The label is built from `ticket` + `title`, else `name`, else `project`.
  - The picker opens on `all` instead of `named`. Ad hoc sessions now have titles, so hiding them by default would hide exactly the rows this phase labels. `ctrl-f` still toggles, and Task 14 removes it.
  - Replace `~/bin/claude-new` with `"$SCRIPT_DIR/claude-new"` (global constraint).
  - Bindings: `ctrl-o` → `--open shell`, `ctrl-v` → `--open nvim`, `ctrl-r` → `--open review` (calls `open-review-windows.sh --session S --name repo:review --focus <cwd>`).
  - Add the three options to the review script; `--focus` uses `switch-client` + `select-window` instead of `-d`.
- [ ] **Step 4: Run the tests.** Expected: pass. (Live check at the Phase 0 gate.)
- [ ] **Step 5: Commit** `feat(claude-picker): show titles and open shell/nvim/review windows`. The body notes the change to `open-review-windows.sh` (backup at `.bak-20261127`).

### Task 5: `prefix n` jumps to the next waiting session

**Files:**
- Create: `bin/claude-next-waiting`, `bin/claude-next-waiting-test`
- Modify: `.config/tmux/tmux.conf` (`bind-key n run-shell "~/bin/claude-next-waiting"`; this overrides tmux's default next-window on `n`, which stays reachable via `prefix )`/mouse)

**Interfaces:**
- Produces: `claude-next-waiting --order` prints live panes in jump order (used by tests). Without arguments it jumps to the first pane after the current one, wrapping around.

- [ ] **Step 1: Write the failing tests.**
  - `test_order_needs_you_before_your_turn`
  - `test_order_ties_broken_by_older_first`
  - `test_skips_working_and_idle`
  - `test_cycles_past_current_pane`: current pane is first in order → the second one is chosen.

  Priority ordering joins in Task 14 (the manifest is needed). Add `test_order_high_prio_first` there.
- [ ] **Step 2: Run `bash bin/claude-next-waiting-test`.** Expected: FAIL.
- [ ] **Step 3: Implement** `--order` (read the state files, filter live panes, sort) and the jump, reusing the picker's `jump` logic (call `claude-session-picker --jump <pane>`).
- [ ] **Step 4: Run the tests.** Expected: pass. (Live check at the Phase 0 gate.)
- [ ] **Step 5: Commit** `feat(tmux): prefix n jumps to the next session waiting on you`.

> **Phase 0 deviation from the spec table:** sorting by priority starts in Phase 1, because priority lives in the manifest. Phase 0 sorts by status and recency, as today.

### Phase 0 gate

- [ ] **Step 1:** Run every `bin/*-test` in the worktree. Expected: each ends in `0 failures`.
- [ ] **Step 2:** Fast-forward the live checkout's `main` to the branch, then reload tmux (`tmux source ~/.config/tmux/tmux.conf`).
- [ ] **Step 3: Live checks:**
  1. Send a prompt in a new Claude session. Within a second, the picker row shows the title (and the ticket, if the prompt had one).
  2. `prefix C`, then `ctrl-o` on a live session → a shell window opens in the session's cwd. Pressing it again switches to the same window. Repeat with `ctrl-v` and `ctrl-r`.
  3. `prefix n` cycles through the sessions waiting on you and skips working ones.
- [ ] **Step 4:** If a live check fails, fix it in the worktree, then repeat Steps 1–3.

---

## Phase 1

### Task 6: Worktree root in Claude settings

**Files:**
- Modify (no git): `~/.claude/settings.json`

- [ ] **Step 1:** Back up the file. Then use the `update-config` skill to add `"$HOME/.claude-worktrees"` (expanded to `/Users/olekopke/.claude-worktrees`) to `permissions.additionalDirectories`. Extend the auto-mode environment text that names `api-server-*` with: "task worktrees under `/Users/olekopke/.claude-worktrees/` (any repo)".
- [ ] **Step 2:** Run `mkdir -p ~/.claude-worktrees`. Start `claude` in some repo and ask it to write a file into `~/.claude-worktrees/probe.txt`. Expected: no permission prompt. Delete the probe file.
- [ ] **Step 3:** No commit (the file is outside the repo). Record the change in the next commit's body.

### Task 7: Manifest library

**Files:**
- Create: `bin/lib/task-manifest.sh`, `bin/task-test`

**Interfaces:**
- Produces (functions; every one takes the task id first):
  - `manifest_new_id` → prints `t-xxxxxx`
  - `repo_key <repo-dir>` → basename without trailing slash
  - `manifest_create <id> <repo-dir>...` → writes the defaults: `prio:"medium"`, `tags:[]`, `owns_tmux_session:true`, `ephemeral:false`, `parked:false`, `previous_session_ids:[]`, `primary:` the first repo key, `repos:{key:{main,worktree:null}}`, `tmux_session:id`, `created_at:now`
  - `manifest_get <id> <jq-filter>` → raw jq output
  - `manifest_set <id> <jq-path> <json-value>` → atomic write under the lock `<dir>/.lock.<id>`:
    - `mkdir` spin for at most `LOCK_WAIT_SECONDS=2`.
    - A lock dir older than `LOCK_STALE_SECONDS=10` is left over from a killed writer. It is removed once, and then the lock is retried.
    - On timeout, it prints `manifest <id> is locked (<lock dir>)` to stderr and returns non-zero. It never writes without the lock.
  - `manifest_add_repo <id> <repo-dir>` → idempotent
  - `manifest_link_session <id> <session-id> <launch-dir>` → sets `session_id`. If a different `session_id` was set, the old one is appended to `previous_session_ids`. Sets `launch_dir` only if empty.
  - `manifest_archive <id>`
  - `manifest_ids` → active ids
  - `manifest_find_by_session <session-id>` → id or nothing
  - `manifest_all_json` → every active manifest as one JSON array, from a single `jq -s` (used by `task ls`)

- [ ] **Step 1: Write the failing tests** in `bin/task-test`, which sources the lib with `CLAUDE_TASKS_DIR` set to a temp dir:
  - `test_new_id_format` (matches `^t-[0-9a-f]{6}$`)
  - `test_repo_key_strips_trailing_slash`
  - `test_create_writes_defaults` (each default above)
  - `test_set_and_get_roundtrip`
  - `test_set_is_atomic_under_concurrent_writes` (20 background `manifest_set` calls on distinct keys → all 20 present)
  - `test_stale_lock_is_broken` (a lock dir with an mtime 60 s in the past → `manifest_set` succeeds)
  - `test_lock_timeout_fails_loudly` (a fresh lock dir held by the test → non-zero, the message names the lock, and the manifest is unchanged)
  - `test_add_repo_is_idempotent`
  - `test_link_session_moves_old_id_to_previous` (link s1, link s2 → `session_id=="s2"`, `previous_session_ids==["s1"]`; linking s2 again doesn't duplicate)
  - `test_link_keeps_first_launch_dir`
  - `test_archive_moves_file`
  - `test_find_by_session`
  - `test_all_json_lists_active_only` (archived manifests are excluded)
- [ ] **Step 2: Run `bash bin/task-test`.** Expected: FAIL.
- [ ] **Step 3: Implement `bin/lib/task-manifest.sh`.** Writes go to a temp file then `mv`, the same pattern as the hook.
- [ ] **Step 4: Run the tests.** Expected: all pass.
- [ ] **Step 5: Commit** `feat(task): add manifest library`.

### Task 8: Worktree library (lease, safety, removal)

**Files:**
- Create: `bin/lib/task-worktree.sh`
- Modify: `bin/task-test`

**Interfaces:**
- Produces:
  - `default_branch <repo-dir>` → `origin/HEAD` target, else the first existing of `origin/main origin/master main master` (same order as `open-review-windows.sh`)
  - `worktree_lease <main-dir> <id>` → `git fetch`, `git worktree add --detach <root>/<repo>-<id> <default>`. Prints `<path>\t<start-commit>`. Non-zero with a message on failure, and leaves nothing behind.
  - `worktree_unsafe_reason <worktree> <start-commit>` → prints nothing and returns 0 when safe. Otherwise it prints one reason (`dirty`, `unpushed`, `missing`). This is a query only: no fetch inside.
  - `worktree_refresh_remote <worktree>` → `git fetch --prune` (the command, kept separate from the query)
  - `worktree_remove <main-dir> <worktree>` → `git worktree remove` (never `--force`). If the dir is already gone, it runs `git worktree prune`.

- [ ] **Step 1: Write the failing tests.** Build a bare `origin` plus clone fixtures in a temp dir, and stub `TASK_GLAB`.
  - `test_lease_creates_detached_worktree_at_default`
  - `test_lease_without_origin_fails_cleanly` (no dir is created; non-zero)
  - `test_safe_when_untouched` (HEAD == start commit)
  - `test_safe_when_pushed` (a commit on a branch pushed to origin)
  - `test_safe_when_upstream_gone_and_mr_merged` (push, delete the remote branch, glab stub prints one MR)
  - `test_unsafe_when_upstream_gone_and_no_mr` (glab stub prints nothing → `unpushed`)
  - `test_unsafe_when_dirty` (an untracked file → `dirty`)
  - `test_unsafe_when_local_commit_unpushed`
  - `test_done_handles_missing_worktree_dir` (dir removed by hand → `missing`; `worktree_remove` succeeds via prune)
- [ ] **Step 2: Run the tests.** Expected: FAIL.
- [ ] **Step 3: Implement.** The safety rule uses this exact order:
  1. status porcelain non-empty → `dirty`
  2. HEAD == start → safe
  3. `git branch -r --contains HEAD` non-empty → safe
  4. upstream `[gone]` and `$TASK_GLAB mr list --merged --source-branch <branch>` non-empty → safe
  5. otherwise → `unpushed`
- [ ] **Step 4: Run the tests.** Expected: all pass.
- [ ] **Step 5: Commit** `feat(task): add worktree lease and safety rule`.

### Task 9: `task` CLI core: new, add, ls, rename, internal subcommands

**Files:**
- Create: `bin/task`
- Modify: `bin/task-test`

**Interfaces:**
- Consumes: Tasks 7 and 8.
- Produces (commands):
  - `task new [--prio P] [--tags a,b] <repo-dir>...` → creates the manifest and the tmux session `<id>` (option `@claude_task <id>`). Window `claude` runs `env CLAUDE_TASK_ID=<id> claude --add-dir <other mains>; exec $SHELL` in the first repo's main checkout. Then it switches the client inside tmux, or runs `attach-session` outside it (the same as `claude-new`'s `switch_to`). `--session-id` is pre-set if Task 1 found the flag.
  - `task add <repo-dir-or-key>` → resolves the current task, then adds the repo if new. If the repo has no worktree, it runs `worktree_lease` and records `worktree` and `start_commit`. It prints the worktree path. Idempotent. Resolution order (`resolve_current_task`):
    1. `$CLAUDE_TASK_ID`.
    2. `$TMUX_PANE` (Claude's Bash inherits it): the live state file whose `.pane` matches, then its `session_id`, then `manifest_find_by_session`. Panes are unique, so two ad hoc Claudes in one tmux session, or a hand-started `claude` in a task's shell window, each resolve to their own manifest.
    3. Otherwise it fails with `no task for this session`. There is deliberately no lookup by tmux session name, because several tasks can share one tmux session.
  - `task ls [--json]` → one JSON object per line: `{id,title,ticket,prio,tags,state,pane,repos,snippet,updated_at,dormant,ephemeral}`.
    - It merges manifests with live state by `session_id`, using one `jq` run over `manifest_all_json` and the slurped state files, not one `jq` per manifest. The picker reloads after every action.
    - It adds unregistered live state files as rows with `id:""` and `prio:"low"`.
    - It archives ephemeral manifests whose pane is not live.
    - `dormant` = no live pane or `parked`.
  - `task rename <id> <title>` → `title`, `title_source:"user"`, `ephemeral:false`
  - `task _set <id> <jq-path> <json-value>`, `task _link <id> <session-id> <launch-dir>`, `task _adhoc <session-id> <cwd> <tmux-session>` (prints the new id; `prio low`, `ephemeral true`, `owns_tmux_session false`), `task _end <session-id>` (archives if ephemeral), `task _id-for-session <session-id>`, `task _context <id>` (prints the additionalContext text below)

  `_context` text (exact copy):

```
You are working on task <id>. Repos: <key>: main checkout <main>, worktree <worktree|none>; ...
Do not edit files in a main checkout. Before the first edit in a repo, run `task add <repo>` and work in the printed path. Do not run `git worktree add` yourself.
```

- [ ] **Step 1: Write the failing tests** (stub `TASK_TMUX` records argv):
  - `test_new_creates_manifest_and_tmux_session` (asserts `new-session -ds <id>`, `set-option … @claude_task <id>`, the command contains `CLAUDE_TASK_ID=<id>` and `--add-dir <second repo>`)
  - `test_new_applies_prio_and_tags`
  - `test_new_attaches_outside_tmux` (`TMUX` unset → `attach-session`, not `switch-client`)
  - `test_add_resolves_task_from_env`, `test_add_resolves_task_from_pane`, `test_add_fails_without_task`
  - `test_add_resolves_by_pane_not_tmux_session` (two ad hoc manifests with the same `tmux_session` and different panes → each pane resolves to its own)
  - `test_add_from_hand_started_claude_in_task_session` (an ad hoc manifest whose pane is in tmux session `<task-id>`, no `CLAUDE_TASK_ID` → resolves to the ad hoc manifest, not the task)
  - `test_add_is_idempotent_for_leased_repo`
  - `test_ls_merges_live_state`
  - `test_ls_marks_parked_and_paneless_dormant`
  - `test_ls_includes_unregistered_live_sessions`
  - `test_ls_archives_orphaned_ephemeral`
  - `test_rename_sets_user_title_and_clears_ephemeral`
  - `test_adhoc_and_end_lifecycle`: `_adhoc` → `_end` archives the manifest. `_adhoc` → `rename` → `_end` keeps it. (Task 11 adds the same check for `task meta`.)
  - `test_context_lists_repos_and_rule`
- [ ] **Step 2: Run the tests.** Expected: FAIL.
- [ ] **Step 3: Implement `bin/task`.** It sources `"$(dirname "$(realpath "$0")")/lib/"*.sh` (the realpath matters because `~/bin` is a symlink) and dispatches with a `case`.
- [ ] **Step 4: Run the tests.** Expected: all pass.
- [ ] **Step 5: Commit** `feat(task): add task CLI with new, add, ls, rename`.

### Task 10: Hook uses manifests (Phase 1)

**Files:**
- Modify: `bin/claude-session-hook`, `bin/claude-session-hook-test`

**Interfaces:**
- Consumes: `task _link/_adhoc/_end/_set/_context/_id-for-session`.
- Behavior by event:
  - **SessionStart with `CLAUDE_TASK_ID`:** `task _link`, then emit `{"hookSpecificOutput":{"hookEventName":"SessionStart","additionalContext":<task _context>}}`.
  - **Any event with `CLAUDE_TASK_INTERNAL=1`:** `exit 0` as the very first step, before the state file is written. Our own background runs never create a picker row, a state file or a manifest.
  - **SessionStart without `CLAUDE_TASK_ID`:** only if `TMUX_PANE` is set: `task _adhoc`, plus the same context output.
  - **UserPromptSubmit:**
    - Title/ticket from Task 3, written to the manifest via `task _set` when `title_source != "user"`.
    - Return `sessionTitle` (format from Task 1) when the manifest title is `user`-sourced and differs from `session_title`.
    - If Task 1 found no `session_title`, and `title_source` is neither `haiku`, `haiku-pending` nor `user`:
      - first `task _set <id> .title_source '"haiku-pending"'`;
      - then spawn `env -u TMUX_PANE CLAUDE_TASK_INTERNAL=1 nohup $TASK_CLAUDE -p --model claude-haiku-5-5 "<title prompt>"` detached, writing the result via `task _set` (`title_source:"haiku"`).

      The pending marker stops later prompts from spawning more runs. Unsetting `TMUX_PANE` is a second guard against the run being treated as a pane session. A `haiku-pending` older than `HAIKU_PENDING_TIMEOUT_SECONDS=120` (taken from `updated_at`) counts as failed, so the next prompt may spawn again.
  - **SessionEnd:** delete the state file (as today), then `task _end`.
  - All `task` calls go through `TASK_BIN` (default `$HOME/bin/task`) and never fail the hook: `|| true`, with stderr to `/dev/null`.
  - Not implemented: renaming the tmux session to a title slug. The spec leaves it optional, and the picker already shows titles.

- [ ] **Step 1: Write the failing tests** (stub `TASK_BIN` logs argv and prints canned output):
  - `test_sessionstart_links_task_and_emits_context`
  - `test_sessionstart_adhoc_requires_tmux_pane`
  - `test_internal_runs_are_ignored_entirely` (`CLAUDE_TASK_INTERNAL=1` with `TMUX_PANE` set → no state file, no `TASK_BIN` call, exit 0)
  - `test_haiku_spawned_once_while_pending` (stub `TASK_CLAUDE` logs calls; two prompts in a row → one spawn, and `_set .title_source "haiku-pending"` comes before it)
  - `test_haiku_respawned_after_pending_timeout`
  - `test_task_bin_defaults_to_home_bin` (`TASK_BIN` unset, with a decoy `task` first on `PATH` → the decoy is never called)
  - `test_clear_relinks_same_task` (SessionStart with a new `session_id` and the same `CLAUDE_TASK_ID` → `_link` called with the new id)
  - `test_user_title_pushed_as_session_title`
  - `test_title_written_to_manifest_unless_user_sourced`
  - `test_sessionend_calls_end_after_removing_state`
  - `test_task_failure_never_breaks_hook` (stub exits 1 → hook exits 0)
- [ ] **Step 2: Run `bash bin/claude-session-hook-test`.** Expected: FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run the tests.** Expected: all pass.
- [ ] **Step 5: Commit** `feat(claude-hook): link sessions to task manifests`.

### Task 11: Letter-key screens and `task meta` / `task filter`

**Files:**
- Create: `bin/lib/task-screen.sh`
- Modify: `bin/task`, `bin/task-test`

**Interfaces:**
- Produces:
  - `TASK_TAGS=(feature:f debug:d review:r qrf:q ops:o renovate:n refinement:e setup:s devex:v scratch:x)`
  - `screen_meta_key <state> <key>` → the new state. State is `prio|tag,tag`; `l/m/h` set the priority and tag keys toggle. This is a pure function.
  - `screen_filter_key <state> <key>` → the new state. State is `prios|tags`; `l/m/h` toggle priorities and `0` clears both.
  - `screen_run <meta|filter> <header> <initial-state>` → the interactive `read -rsn1` loop. It renders the spec's layout and prints the final state on `enter`. `esc` returns 1.
  - `filter_matches <filter-state> <prio> <tags-csv> <state>` → 0 if it matches. Empty groups match everything, and `needs-you` always matches.
  - `task meta <id>` (runs the meta screen and writes prio and tags, setting `ephemeral:false`), `task filter` (reads and writes the filter file)
- Layout: the spec's block, verbatim. In the meta screen the selected priority is marked `●` and selected tags `✓`. In the filter screen, priorities use `✓`.

- [ ] **Step 1: Write the failing tests:**
  - `test_meta_priority_is_single_select`
  - `test_meta_tag_toggles`
  - `test_filter_priorities_multi_select`
  - `test_filter_zero_clears`
  - `test_unknown_key_is_ignored`
  - `test_filter_empty_matches_all`
  - `test_filter_prio_and_tag_combine_with_and`
  - `test_filter_tags_combine_with_or`
  - `test_needs_you_always_matches`
  - `test_meta_command_clears_ephemeral` (`_adhoc` → `task meta` → `_end` keeps the manifest)
- [ ] **Step 2: Run the tests.** Expected: FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run the tests.** Expected: pass. Check the rendering in the worktree with `tmux display-popup -E "<worktree>/bin/task meta <id>"` against a temp `CLAUDE_TASKS_DIR`; this touches no live state.
- [ ] **Step 5: Commit** `feat(task): add meta and filter screens`.

### Task 12: `task create` flow

**Files:**
- Modify: `bin/task`, `bin/task-test`, and `.config/tmux/tmux.conf` if Task 1 requires `extended-keys`

**Interfaces:**
- Consumes: `sessionizer-dirs`, `screen_run meta`, `task new`.
- Produces: `task create` runs fzf `--multi` over `sessionizer-dirs` with `--expect=<quick-key>,enter`. Here `<quick-key>` is `shift-enter` or `alt-enter`, per Task 1.
  - The quick key runs `task new --prio low --tags scratch <dirs>`.
  - `enter` runs `screen_run meta "new session · <keys>" "medium|"` and then `task new --prio P --tags T <dirs>`.
  - `esc` exits 0.
  - With no marks, it uses the highlighted row.
  - The header shows `⏎ details  <quick-key> scratch  tab mark`.

- [ ] **Step 1: Write the failing test** `test_create_parses_expect_output`. Factor the decision into `create_dispatch <expect-line> <dirs...>`, which prints the `task new` argv, and test it for the quick key, enter (stubbed screen) and empty.
- [ ] **Step 2: Run the tests.** Expected: FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run the tests.** Expected: pass. (Live check in Task 17.)
- [ ] **Step 5: Commit** `feat(task): add interactive task creation`.

### Task 13: `task open`

**Files:**
- Modify: `bin/task`, `bin/task-test`

**Interfaces:**
- Consumes: Task 4's `open-review-windows.sh --session --name --focus`.
- Produces: `task open --shell|--nvim|--review <id> [repo-key]`.
  - Candidates: each repo's worktree if it's set and the dir exists, else its main checkout.
  - One candidate opens directly. Several show fzf `repo<TAB>path<TAB>branch`.
  - The window `<repo>:sh|nvim|review` is created in `tmux_session`, or switched to if it already exists.
  - nvim: `nvim .`. Review delegates to the review script with `--session <tmux_session> --name <repo>:review --focus <path>`.

- [ ] **Step 1: Write the failing tests:**
  - `test_open_single_candidate_skips_fzf`
  - `test_open_prefers_worktree_over_main`
  - `test_open_missing_worktree_falls_back_to_main`
  - `test_open_existing_window_is_reused`
  - `test_open_review_delegates_with_session_and_name`
- [ ] **Step 2: Run the tests.** Expected: FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run the tests.** Expected: pass.
- [ ] **Step 5: Commit** `feat(task): open shell, nvim and review windows per worktree`.

### Task 14: `park`, `resume`, `done`, `sweep` and picker v2

**Files:**
- Modify: `bin/task`, `bin/task-test`, `bin/claude-session-picker`, `bin/claude-session-picker-test`, `bin/claude-next-waiting`, `bin/claude-next-waiting-test`

**Interfaces:**
- Produces (commands):
  - `task park <id>` → kills the tmux session if `owns_tmux_session`, else only the claude window. Sets `parked:true`.
  - `task resume <id>` → `new-session -ds <tmux_session> -c <launch_dir>`, running `env CLAUDE_TASK_ID=<id> claude --resume <session_id> --add-dir … || env CLAUDE_TASK_ID=<id> claude --add-dir …; exec $SHELL`. The dirs are per the spec. The fallback covers a conversation with no prompt yet, for example right after `/clear` (behavior per Task 1 Step 5b). It is also used when `session_id` is empty. Sets `parked:false` and switches (attaches outside tmux).
  - `task done <id>`:
    - for each worktree, `worktree_refresh_remote` then `worktree_unsafe_reason`;
    - removes the safe ones and records `worktree:null`;
    - prints `kept <repo> <path>: <reason>` for each unsafe one;
    - if all were removed: kill (as in park) and `manifest_archive`;
    - exits 1 if anything was kept.
  - `task sweep` → `done` for each task tagged `scratch` whose state is in `idle|your-turn` or which is dormant. Prints a summary.
- Picker v2:
  - `build_rows` reads `task ls --json` and applies `filter_matches` with the filter file.
  - Columns: dot, `L/M/H`, label (`ticket title`), tags, state, repos joined `·`, snippet, age.
  - Sort: state rank → prio H, M, L → `updated_at` desc. Dormant goes last.
  - Header: `filter: <prios> · <tags>` followed by the key list.
  - Keys (`ctrl-/` or `alt-f`, and `ctrl-z` or `alt-z`, per Task 1):

    | Key | Action |
    |---|---|
    | enter | jump, or resume a dormant task |
    | ctrl-c | `task create` |
    | ctrl-t | meta |
    | ctrl-/ | filter, then reload |
    | ctrl-o / ctrl-v / ctrl-r | open |
    | alt-a | `task add` via an fzf over `sessionizer-dirs` |
    | alt-r | rename (fzf `--print-query` prompt) |
    | ctrl-z | park |
    | ctrl-x | `task done`, or today's `kill_target` for `id:""` rows |
    | alt-k | sweep |

  - `ctrl-x` and `alt-k` use `execute` (not `execute-silent`) through `claude-session-picker --done <id>` / `--sweep`. These print the command's output. When anything was kept (exit 1) or skipped, they wait for a key (`press any key`) before fzf reloads, so the `kept <repo> <path>: <reason>` lines are actually seen. On full success they return at once.
  - The `ctrl-f` toggle and `ctrl-k` binding are removed.
  - Preview: dormant → `task ls` record pretty-printed; live → today's `--watch`.
- `claude-next-waiting --order` adds priority between state and age.

- [ ] **Step 1: Write the failing tests:**
  - `task-test`:
    - `test_park_kills_owned_session_only`
    - `test_park_adhoc_kills_window`
    - `test_resume_rebuilds_add_dirs` (primary worktree + others' worktree-or-main)
    - `test_resume_falls_back_to_fresh_claude` (the command contains the `|| … claude --add-dir` fallback; an empty `session_id` → no `--resume` at all)
    - `test_done_removes_safe_keeps_unsafe` (one each → exit 1, the manifest stays, the safe one has `worktree:null`)
    - `test_done_archives_when_all_removed`
    - `test_sweep_only_scratch_and_inactive`
  - `claude-session-picker-test`:
    - `test_sort_state_then_prio_then_recency`
    - `test_dormant_last`
    - `test_filter_applied_to_rows`
    - `test_unregistered_row_uses_kill_target`
    - `test_done_wrapper_pauses_only_on_kept` (stub `TASK_BIN done` exits 1 → it prompts; exit 0 → no prompt)
  - `claude-next-waiting-test`:
    - `test_order_high_prio_first`
- [ ] **Step 2: Run all three suites.** Expected: the new tests FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run all three suites.** Expected: all pass.
- [ ] **Step 5: Commit** in two parts: first `feat(task): add park, resume, done and sweep`, then `feat(claude-picker): list, filter and manage tasks`.

### Task 15: Retire `claude-new`

**Files:**
- Delete: `bin/claude-new`
- Modify: `bin/tmux-sessionizer` (`@claude_name` → `@claude_task` in both `list-sessions` filters)

- [ ] **Step 1:** Search for references: `grep -rn "claude-new\|@claude_name\|CLAUDE_SESSION_NAME" ~/dotfiles ~/.claude/skills ~/.claude/settings.json`. Update every hit. The hook's `name` field stays readable for old state files but is no longer set.
- [ ] **Step 2:** Run every `bin/*-test` suite. Expected: all pass. (Live check in Task 17.)
- [ ] **Step 3: Commit** `refactor(bin): retire claude-new in favor of task create`.

### Task 16: Skill patches (outside git)

**Files:**
- Modify (no git): `~/.claude/skills/implement-feature/SKILL.md`, `~/.claude/skills/finish-feature/SKILL.md`

- [ ] **Step 1: Back up** both files with `.bak-20261127`.
- [ ] **Step 2: `implement-feature`.**
  - Edit Phase 4 "Worktree" and the rules at lines 37–38 and the Common mistakes rows on reuse. Replace "claim a worktree nobody else is using … `<repo-parent>/<repo>-<TICKET-ID>-<epoch>` … never reuse" with the spec text:
    - Run `task add <repo>` and work in the printed path.
    - The worktree belongs to this task alone.
    - The subagent worktree contract is unchanged.
    - Outside a task (`task add` fails with "no task"), use the old procedure.
  - Keep the old procedure as a fallback subsection.
- [ ] **Step 3: `finish-feature`.**
  - Phase 1: if `task _id-for-session`, or `$CLAUDE_TASK_ID`, resolves to a task, take `$WORKTREE` (or several, one per repo) from the manifest.
  - Phase 6: inside a task, run `task done <id>` instead of `git worktree remove`.
  - For multi-repo tasks, push and open an MR per repo with a worktree before `task done`.
- [ ] **Step 4: Verify** by reading both files end to end: no remaining instruction tells Claude to run `git worktree add` inside a task. (The dry `implement-feature` run moves to Task 17, because it needs the live `task`.)
- [ ] **Step 5:** No commit (files outside the repo). Note the change in the final summary.

### Task 17: End-to-end check (Phase 1 gate)

- [ ] **Step 1:** Run every `bin/*-test` in the worktree. Expected: each ends in `0 failures`.
- [ ] **Step 1b:** Fast-forward the live checkout's `main` to the branch, then reload tmux. Running sessions pick up the new hook with their next event. Sessions that started before the merge show as unregistered rows (Review Focus 5).
- [ ] **Step 2: Manual walk-through**, ticking off each item:
  1. `prefix C` → `ctrl-c` → quick key on one repo → session starts with `L scratch`. The title appears after the first prompt.
  2. `ctrl-c` → enter on two repos → meta: `h`, `f` → `H feature`, with both repos in the row.
  3. In that session, ask Claude to change a file in the second repo. It runs `task add`, and the worktree appears under `~/.claude-worktrees` without a permission prompt.
  4. `ctrl-o` / `ctrl-v` / `ctrl-r` on that row: the worktree fzf appears and windows `repo:sh|nvim|review` open. A second press switches to them.
  5. `/clear` in the session: same picker row, same title.
  6. `ctrl-z` park → dormant row → enter resumes the same conversation.
  7. Kill tmux entirely and restart: the task is dormant and resumes.
  8. Filter `ctrl-/`: `m h` + `f` → only matching rows, plus any `needs-you`.
  9. `ctrl-x` on a task with an unpushed commit: kept, with the reason shown. After pushing: removed and archived.
  10. `alt-k` sweeps only idle scratch tasks.
  11. `prefix n` cycles waiting sessions, high priority first.
  12. ctrl+f no longer lists task sessions.
  13. In one ordinary tmux session, start two `claude`s by hand, and ask each one to run `task add` on a different repo. Each worktree lands in its own ad hoc manifest.
  14. In a scratch task, run a ticket-free `implement-feature` up to the worktree step only. It calls `task add`.
  15. A prompt mentioning "UTF-8" sets no ticket.
- [ ] **Step 3:** Fix anything that fails in the worktree, commit the fix in the owning task's style, and repeat from Step 1.
