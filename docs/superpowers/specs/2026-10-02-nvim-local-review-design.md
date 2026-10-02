# GitLab-style local review in Neovim

Date: 2026-10-02
Status: approved design, pending implementation plan

## Goal

Review a branch locally the way a merge request is reviewed in GitLab:

1. List the commits this branch adds, fuzzy-searchable, and open any one of
   them as a diff.
2. Open the whole branch's changes in one view.
3. Step between the diff and ordinary code buffers without re-picking the
   commit that is currently under review.

`diffview.nvim` already does all the rendering. What is missing is the scoping
("which commits are new in this branch?") and the navigation around it.

## Current state

| Piece | Where | Note |
|---|---|---|
| diffview | `.config/nvim/lua/custom/plugins/diffview.lua` | installed, `default_args = { DiffviewOpen = { '--imply-local', '-uno' } }`, no keymaps |
| picker | `.config/nvim/lua/custom/plugins/snacks.lua` | `snacks.picker` is the git picker of record, `<leader>gf*` |
| house pattern | `.config/nvim/lua/custom/git_worktree.lua` + `tests/git_worktree_spec.lua` | logic in a `custom/` module, keymaps in a thin plugin spec, plain-Lua spec run with `nvim -l` |
| which-key | `.config/nvim/init.lua:402` | `<leader>g` is group `[G]it` |

## Decisions

Taken during the design review:

| # | Decision |
|---|---|
| 1 | Base branch is resolved from `origin/HEAD`, falling back to `origin/main`, `origin/master`, `origin/develop`, with a `vim.g.git_review_base` override. |
| 2 | Keymaps live under `<leader>gr` — a new which-key group `[R]eview`. |
| 3 | Toggling out of the diff follows the cursor: the file under the cursor opens in the code tabpage at the same line. |
| 4 | Scope includes the native commit-log panel (`grl`) and working-tree review (`grw`). A current-file history map and reviewing another branch without checking it out are **out of scope**. |

## Keymaps

| Key | Action | Implementation |
|---|---|---|
| `<leader>grc` | Pick a commit from this branch, open its changes | `Snacks.picker.git_log` scoped to `<base>..HEAD`, confirm → `:DiffviewOpen <sha>^!` |
| `<leader>grb` | Open the whole branch's changes | `:DiffviewOpen <base>...HEAD` |
| `<leader>grl` | Open the commit-log panel for the branch | `:DiffviewFileHistory --range=<base>...HEAD` |
| `<leader>grw` | Review uncommitted work | `:DiffviewOpen` |
| `<leader>grt` | Toggle diff ⇄ code | see below |
| `<leader>grq` | End the review | `:DiffviewClose`, clear state |

Three dots (`<base>...HEAD`) diff against the merge base, so a stale local
`main` never leaks into the diff — the same semantics GitLab uses. Two dots in
the commit *list* (`<base>..HEAD`) give exactly the commits the branch adds.

## Design

### Base resolution

```
vim.g.git_review_base                            -- explicit override, wins
git symbolic-ref --short refs/remotes/origin/HEAD -- e.g. origin/main
first of origin/main, origin/master, origin/develop that rev-parse resolves
otherwise: vim.notify(WARN) and do nothing
```

Resolved per invocation. Two `git` calls at worst; no caching, so switching
worktrees or adding a remote head needs no invalidation. Never guesses: a
repository with no resolvable base gets a notification naming the candidates
that were tried, plus the hint that `git remote set-head origin -a` fixes the
common case of a clone without `origin/HEAD`.

### Toggle

`:DiffviewOpen` and `:DiffviewFileHistory` each create their own **tabpage**.
Navigating away from that tabpage, rather than closing the view, preserves the
commit, the file list, the cursor and the scroll position at no cost — there is
no view state to serialize.

State held by the module:

```lua
M.state = {
  tabpage = nil,    -- handle of the live diffview tabpage
  last_spec = nil,  -- { cmd = 'DiffviewOpen', args = { 'abc123^!' } }
}
```

`<leader>grt` resolves to one of four outcomes:

| Situation | Outcome |
|---|---|
| Cursor is inside the diffview tabpage | `require('diffview.actions').goto_file_edit()` — leaves to the code tabpage and opens the file under the cursor there, at the same line |
| Not in the view, stored tabpage still valid | `nvim_set_current_tabpage(state.tabpage)` |
| Not in the view, tabpage gone, a `last_spec` exists | re-run `last_spec` to rebuild the same view |
| Nothing was ever opened | `vim.notify(INFO, 'No review open')` |

`goto_file_edit` is a documented diffview action
(`doc/diffview.txt:1022`); it targets the last-accessed non-diffview tabpage,
opens the local version of the inferred file there and restores the cursor. It
is already bound to `gf` inside a diffview — `<leader>grt` reuses the action so
the same key works from both sides. Known limits, inherited and acceptable: the
cursor line is only carried over from a diff window, not from the file panel,
and a file that no longer exists on disk produces diffview's own error.

State is fed by diffview's `view_opened` / `view_closed` hooks
(`doc/diffview.txt:693`), configured in the plugin spec, so a view opened by
typing `:DiffviewOpen` by hand is tracked too, and `:tabclose` from inside the
view clears the handle instead of leaving it stale.

### Module layout

`.config/nvim/lua/custom/git_review.lua`, following `git_worktree.lua`: pure
functions first, annotated with `@param`/`@return`, then the effectful entry
points.

Pure, directly testable:

- `M.base_candidates()` — the ordered fallback list
- `M.commit_diff_args(sha)` → `{ sha .. '^!' }`
- `M.branch_diff_args(base)` → `{ base .. '...HEAD' }`
- `M.history_args(base)` → `{ '--range=' .. base .. '...HEAD' }`
- `M.log_range(base)` → `base .. '..HEAD'`
- `M.toggle_action(state, in_view)` → `'goto_file' | 'enter_tab' | 'reopen' | 'none'`

Effectful:

- `M.resolve_base()` → `base, err`
- `M.pick_commit()`, `M.open_branch()`, `M.open_history()`, `M.open_worktree()`
- `M.toggle()`, `M.close()`
- `M.on_view_opened(view)`, `M.on_view_closed(view)`

Splitting the toggle's decision out as `toggle_action` keeps the branchiest
logic testable without a running UI; `M.toggle()` becomes a dispatch of four
one-line cases.

### Files touched

| | File | Change |
|---|---|---|
| new | `.config/nvim/lua/custom/git_review.lua` | the module above |
| new | `.config/nvim/tests/git_review_spec.lua` | spec for the pure functions |
| edit | `.config/nvim/lua/custom/plugins/diffview.lua` | add `keys` and `opts.hooks.view_opened` / `view_closed` |
| edit | `.config/nvim/init.lua` | one which-key line: `{ '<leader>gr', group = '[R]eview' }` |

## Testing

`.config/nvim/tests/git_review_spec.lua`, run as
`nvim -l tests/git_review_spec.lua` from `.config/nvim`, in the style of
`git_worktree_spec.lua` (`check` / `check_equal`, exit code from a failure
count). Cases:

- `base_candidates` returns the documented order
- each `*_args` builder produces the exact rev string, including the `^!` and
  `...` forms
- `log_range` uses two dots, not three
- `toggle_action` over its full decision table: in-view; out-of-view with a
  valid tabpage; out-of-view with a dead tabpage but a `last_spec`; empty state

`resolve_base` shells out to `git` and is not unit-tested; its branching is
reduced to the candidate list, which is.

## Risks

- **`--imply-local` applies to every `DiffviewOpen`.** On `<base>...HEAD` the
  right-hand side is the working tree, not `HEAD`, so uncommitted edits appear
  inside the branch diff. Usually desirable; on `<sha>^!` it has no effect.
  Left as is — a deliberate choice, not an oversight.
- **Detached HEAD or an unrecognizable base** ends in a notification. No
  fallback that silently diffs against something arbitrary.
- **A long-lived diffview tabpage** keeps its buffers loaded. Harmless; `grq`
  closes it.
- **Dependencies are public API only**: diffview's commands, documented hooks
  and `actions.goto_file_edit`, and `Snacks.picker.git_log`'s `cmd_args`
  passthrough (`snacks/picker/source/git.lua:119`, which also sets the
  `item.commit` field the confirm handler reads). No private internals.

## Out of scope

- Reviewing a branch without checking it out.
- Per-file history within the branch range (`:DiffviewFileHistory %` already
  covers the common case).
- Posting review comments anywhere. This is reading, not reviewing-with-output.
