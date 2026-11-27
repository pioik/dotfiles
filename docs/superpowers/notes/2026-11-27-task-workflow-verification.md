# Task workflow verification (Task 1)

One line per item: `<item>: yes|no — <evidence> — <consequence for tasks N>`.

- shift-enter reaches fzf in a tmux popup: pending — asked of the user; needs a real terminal keypress — until answered, Task 12 uses `alt-enter`.
- ctrl-/ reaches fzf in a popup: pending — asked of the user — until answered, Task 14 uses `alt-f` for the filter.
- ctrl-z reaches fzf in a popup: pending — asked of the user — until answered, Task 14 uses `alt-z` for park.
- `session_title` in hook input: yes, custom titles only — present on UserPromptSubmit after `/rename foo` (`"session_title":"foo"`) and on SessionStart with source `clear`/`resume`; never on Stop or SessionEnd. Claude's automatic title is not passed to hooks (it is only in the transcript as `ai-title`) — Task 3 records custom titles as `claude` and falls back to the prompt; Task 10 needs the detached Haiku title run.
- SessionStart `source`: yes — observed `startup`, `clear`, `resume`; the docs also list `compact` and `fork` — Task 10 relinks on any source.
- SessionEnd `reason`: yes — observed `clear` (`/clear`), `prompt_input_exit` (`/exit`, double Ctrl-C), `other` (failed resume); the docs also list `resume`, `logout` — Task 10 calls `task _end` regardless of reason; ephemeral archiving on `clear` is harmless because the following SessionStart re-creates an ad hoc manifest.
- `/clear` changes `session_id`: yes — SessionEnd(old id, `clear`) then SessionStart(new id, `clear`) — Task 10 `test_clear_relinks_same_task` matches.
- `sessionTitle` output: yes (docs) — `{"hookSpecificOutput":{"hookEventName":"UserPromptSubmit","sessionTitle":"<title>"}}`; on SessionStart the same shape with `"hookEventName":"SessionStart"`, applied for source `startup`, `resume`, `fork` — Task 10 uses this shape.
- `claude --session-id <uuid>`: yes — the hook's `session_id` equalled the passed UUID — Task 9 `task new` may pre-set it.
- `claude --resume` of a never-prompted session: fails — `No conversation found with session ID: <id>`, exit 1, no transcript written (a `/exit` quit does write one and resumes fine) — Task 14's `||` fallback to a fresh `claude` is required.
- CLAUDE.md in `--add-dir` repos: not loaded by default (docs) — loaded with `CLAUDE_CODE_ADDITIONAL_DIRECTORIES_CLAUDE_MD=1` — Tasks 9 and 14 set it on the claude command (ledger ruling).
