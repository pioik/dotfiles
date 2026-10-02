-- Switching between the worktrees of the current repository.
--
-- Switching means: change the global cwd, start from an empty buffer list, and
-- open a file picker rooted at the new worktree. Creating and removing
-- worktrees stays in the shell -- this is a switcher, nothing more.

local BRANCH_COLUMN_WIDTH = 24
local DETACHED_LABEL = 'detached'

local M = {}

--- Parses the output of `git worktree list --porcelain`.
--- @param lines string[]
--- @return table[] worktrees entries of { path, branch?, bare? }
function M.parse_worktrees(lines)
  local worktrees, current = {}, nil
  for _, line in ipairs(lines) do
    local path = line:match '^worktree (.+)$'
    if path then
      current = { path = path }
      table.insert(worktrees, current)
    elseif current then
      current.branch = line:match '^branch refs/heads/(.+)$' or current.branch
      current.bare = current.bare or line == 'bare'
    end
  end
  return worktrees
end

--- @param worktree table
--- @return string a fixed-width branch column followed by the worktree path
function M.format_worktree(worktree)
  local branch = worktree.branch or DETACHED_LABEL
  return string.format('%-' .. BRANCH_COLUMN_WIDTH .. 's %s', branch, vim.fn.fnamemodify(worktree.path, ':~'))
end

--- @return table[]|nil worktrees, string|nil error
function M.collect_worktrees()
  local result = vim.system({ 'git', 'worktree', 'list', '--porcelain' }, { text = true }):wait()
  if result.code ~= 0 then
    return nil, 'Not inside a git repository'
  end

  -- A bare main repository is listed but has no working tree to switch into.
  local worktrees = vim.tbl_filter(function(worktree)
    return not worktree.bare
  end, M.parse_worktrees(vim.split(result.stdout or '', '\n', { trimempty = true })))

  if #worktrees == 0 then
    return nil, 'No worktrees with a working tree found'
  end
  return worktrees
end

--- @return integer[] handles of buffers holding unsaved changes to a file
function M.find_unsaved_buffers()
  return vim.tbl_filter(function(buf)
    return vim.api.nvim_buf_is_valid(buf) and vim.bo[buf].modified and vim.bo[buf].buftype == ''
  end, vim.api.nvim_list_bufs())
end

--- Deletes every buffer. Only safe once find_unsaved_buffers() came back empty,
--- because the forced delete discards unwritten changes.
local function wipe_all_buffers()
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(buf) then
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
    end
  end
end

--- @param buffers integer[]
--- @return string
local function describe_buffers(buffers)
  local names = vim.tbl_map(function(buf)
    return vim.fn.fnamemodify(vim.api.nvim_buf_get_name(buf), ':~:.')
  end, buffers)
  return table.concat(names, ', ')
end

--- Switches the editor into the given worktree, unless work would be lost.
--- @param path string worktree root
--- @return boolean switched
function M.switch_to(path)
  local unsaved = M.find_unsaved_buffers()
  if #unsaved > 0 then
    vim.notify('Unsaved changes, not switching worktree: ' .. describe_buffers(unsaved), vim.log.levels.WARN)
    return false
  end

  wipe_all_buffers()
  vim.cmd.cd(vim.fn.fnameescape(path))
  return true
end

--- Opens the worktree picker. Confirming an entry switches into that worktree.
function M.pick()
  local worktrees, err = M.collect_worktrees()
  if not worktrees then
    vim.notify(err, vim.log.levels.WARN)
    return
  end

  Snacks.picker.pick {
    title = 'Git Worktrees',
    format = 'text',
    items = vim.tbl_map(function(worktree)
      return { text = M.format_worktree(worktree), path = worktree.path }
    end, worktrees),
    confirm = function(picker, item)
      picker:close()
      if M.switch_to(item.path) then
        Snacks.picker.files()
      end
    end,
  }
end

return M
