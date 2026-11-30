# Task workflow verification (Task 1)

One line per item: `<item>: yes|no — <evidence> — <consequence for tasks N>`.

- shift-enter reaches fzf in a tmux popup: no — fzf 0.74.5 rejects the key name (`unsupported key: shift-enter`) (`ctrl-enter` likewise); the `alt-enter` fallback is taken by the OS — Task 12 uses `ctrl-s` for the quick scratch task (user's choice).
- ctrl-/ reaches fzf in a popup: yes — `fzf --expect=ctrl-/,ctrl-z` in `tmux display-popup` printed `ctrl-/` on a live keypress — Task 14 uses `ctrl-/` for the filter.
- ctrl-z reaches fzf in a popup: yes — the same probe printed `ctrl-z` — Task 14 uses `ctrl-z` for park.
- `session_title` in hook input: yes, custom titles only — present on UserPromptSubmit after `/rename foo` (`"session_title":"foo"`) and on SessionStart with source `clear`/`resume`; never on Stop or SessionEnd. Claude's automatic title is not passed to hooks (it is only in the transcript as `ai-title`) — Task 3 records custom titles as `claude` and falls back to the prompt; Task 10 needs the detached Haiku title run.
- SessionStart `source`: yes — observed `startup`, `clear`, `resume`; the docs also list `compact` and `fork` — Task 10 relinks on any source.
- SessionEnd `reason`: yes — observed `clear` (`/clear`), `prompt_input_exit` (`/exit`, double Ctrl-C), `other` (failed resume); the docs also list `resume`, `logout` — Task 10 calls `task _end` for every reason except `clear` in a tmux pane without `CLAUDE_TASK_ID`: there SessionEnd writes the session's task id to a pane marker (`pane-<n>.task` in the state dir) and skips `_end`, and the following SessionStart(`clear`) in that pane consumes the marker and links the same task (renamed or still ephemeral) to the new session id, falling back to a new ad hoc task when the link fails. A `task new` session (`CLAUDE_TASK_ID` set) still calls `_end`, which keeps its non-ephemeral manifest, and relinks on SessionStart.
- `/clear` changes `session_id`: yes — SessionEnd(old id, `clear`) then SessionStart(new id, `clear`) — Task 10 `test_clear_relinks_same_task` matches.
- `sessionTitle` output: yes (docs) — `{"hookSpecificOutput":{"hookEventName":"UserPromptSubmit","sessionTitle":"<title>"}}`; on SessionStart the same shape with `"hookEventName":"SessionStart"`, applied for source `startup`, `resume`, `fork` — Task 10 uses this shape.
- `claude --session-id <uuid>`: yes — the hook's `session_id` equalled the passed UUID — Task 9 `task new` may pre-set it.
- `claude --resume` of a never-prompted session: fails — `No conversation found with session ID: <id>`, exit 1, no transcript written (a `/exit` quit does write one and resumes fine) — Task 14's `||` fallback to a fresh `claude` is required.
- CLAUDE.md in `--add-dir` repos: not loaded by default (docs) — loaded with `CLAUDE_CODE_ADDITIONAL_DIRECTORIES_CLAUDE_MD=1` — Tasks 9 and 14 set it on the claude command (ledger ruling).
