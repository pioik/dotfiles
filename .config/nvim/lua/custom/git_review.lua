-- Reviewing a branch locally the way a merge request is reviewed in GitLab:
-- the commits the branch adds, the changes of any one of them, the changes of
-- the branch as a whole, and a way back and forth between the diff and ordinary
-- code buffers.
--
-- diffview does the rendering. This module only decides what to hand it, and
-- holds on to its tabpage so that nothing has to be picked twice.

local FALLBACK_BASES = { 'origin/main', 'origin/master', 'origin/develop' }
local ORIGIN_HEAD = 'refs/remotes/origin/HEAD'

local M = {}

--- The review this module currently knows about.
--- @class GitReviewState
--- @field tabpage integer|nil handle of the diffview tabpage, while it is open
--- @field last_spec table|nil { cmd: string, args: string[] } of the last view opened
M.state = {}

--- @return string[] remote branches to try when origin/HEAD is not set
function M.base_candidates()
  return vim.deepcopy(FALLBACK_BASES)
end

--- @param sha string
--- @return string[] rev arguments showing what that commit alone changed
function M.commit_diff_args(sha)
  return { sha .. '^!' }
end

--- Three dots: diff against the merge base, so an outdated local base branch
--- never leaks into the diff. These are GitLab's semantics.
--- @param base string
--- @return string[]
function M.branch_diff_args(base)
  return { base .. '...HEAD' }
end

--- @param base string
--- @return string[] arguments for the commit log panel
function M.history_args(base)
  return { '--range=' .. base .. '...HEAD' }
end

--- Two dots: the commits the branch adds, and no others.
--- @param base string
--- @return string
function M.log_range(base)
  return base .. '..HEAD'
end

--- @param args string[]
--- @return string|nil trimmed stdout, nil when git exits non-zero
local function git(args)
  local result = vim.system({ 'git', unpack(args) }, { text = true }):wait()
  if result.code ~= 0 then
    return nil
  end
  return vim.trim(result.stdout or '')
end

--- @return string|nil base, string|nil error
function M.resolve_base()
  if vim.g.git_review_base then
    return vim.g.git_review_base
  end

  local origin_head = git { 'symbolic-ref', '--short', ORIGIN_HEAD }
  if origin_head and origin_head ~= '' then
    return origin_head
  end

  for _, candidate in ipairs(M.base_candidates()) do
    if git { 'rev-parse', '--verify', '--quiet', candidate } then
      return candidate
    end
  end

  return nil,
    'No base branch found. Tried origin/HEAD and ' .. table.concat(FALLBACK_BASES, ', ') .. '. Set vim.g.git_review_base, or run: git remote set-head origin -a'
end

--- What <leader>grt should do next. Kept separate from the dispatch below so
--- the decision can be tested without a running view.
--- @param state GitReviewState
--- @param in_view boolean whether the cursor sits in the diffview tabpage
--- @return string one of 'goto_file', 'enter_tab', 'reopen', 'none'
function M.toggle_action(state, in_view)
  if in_view then
    return 'goto_file'
  end
  if state.tabpage and vim.api.nvim_tabpage_is_valid(state.tabpage) then
    return 'enter_tab'
  end
  if state.last_spec then
    return 'reopen'
  end
  return 'none'
end

--- Runs a diffview command and remembers it, so the toggle can rebuild the view
--- if its tabpage is closed.
--- @param cmd string
--- @param args string[]
local function open(cmd, args)
  M.state.last_spec = { cmd = cmd, args = args }
  vim.cmd[cmd] { args = args }
end

--- @return string|nil base, after telling the user why there is none
local function base_or_notify()
  local base, err = M.resolve_base()
  if not base then
    vim.notify(err, vim.log.levels.WARN)
  end
  return base
end

--- Opens the changes the whole branch introduces.
function M.open_branch()
  local base = base_or_notify()
  if base then
    open('DiffviewOpen', M.branch_diff_args(base))
  end
end

--- Opens the panel listing every commit the branch adds.
function M.open_history()
  local base = base_or_notify()
  if base then
    open('DiffviewFileHistory', M.history_args(base))
  end
end

--- Opens the uncommitted changes in the working tree.
function M.open_worktree()
  open('DiffviewOpen', {})
end

--- Picks one of the branch's commits and opens what it changed.
function M.pick_commit()
  local base = base_or_notify()
  if not base then
    return
  end

  Snacks.picker.git_log {
    title = 'Commits in ' .. M.log_range(base),
    cmd_args = { M.log_range(base) },
    confirm = function(picker, item)
      picker:close()
      open('DiffviewOpen', M.commit_diff_args(item.commit))
    end,
  }
end

--- Steps between the diff and the code without losing the view: leaving follows
--- the file under the cursor, returning lands back where the diff was left.
function M.toggle()
  local in_view = M.state.tabpage == vim.api.nvim_get_current_tabpage()
  local action = M.toggle_action(M.state, in_view)

  if action == 'goto_file' then
    require('diffview.actions').goto_file_edit()
  elseif action == 'enter_tab' then
    vim.api.nvim_set_current_tabpage(M.state.tabpage)
  elseif action == 'reopen' then
    open(M.state.last_spec.cmd, M.state.last_spec.args)
  else
    vim.notify('No review open', vim.log.levels.INFO)
  end
end

--- Ends the review: closes the view and forgets what was under review.
function M.close()
  if M.state.tabpage and vim.api.nvim_tabpage_is_valid(M.state.tabpage) then
    vim.api.nvim_set_current_tabpage(M.state.tabpage)
    vim.cmd.DiffviewClose()
  end
  M.state = {}
end

--- @param view table diffview view, carrying the tabpage it was opened in
function M.on_view_opened(view)
  M.state.tabpage = view.tabpage
end

--- Keeps a view closed from inside -- `:tabclose`, `:DiffviewClose` -- from
--- leaving a stale tabpage behind. The last spec survives, so the toggle can
--- bring the same view back.
--- @param view table
function M.on_view_closed(view)
  if M.state.tabpage == view.tabpage then
    M.state.tabpage = nil
  end
end

return M
