-- Tests for custom.git_worktree.
--
-- Run from the nvim config directory:
--   nvim -l tests/git_worktree_spec.lua

package.path = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h:h') .. '/lua/?.lua;' .. package.path

local worktree = require 'custom.git_worktree'

local failures = 0

local function check(name, ok, detail)
  if ok then
    print('ok   - ' .. name)
  else
    failures = failures + 1
    print('FAIL - ' .. name .. (detail and (': ' .. detail) or ''))
  end
end

local function check_equal(name, actual, expected)
  check(name, vim.deep_equal(actual, expected), vim.inspect(actual) .. ' ~= ' .. vim.inspect(expected))
end

local PORCELAIN = {
  'worktree /repo',
  'HEAD abc123',
  'branch refs/heads/main',
  '',
  'worktree /repo/.worktrees/feature',
  'HEAD def456',
  'branch refs/heads/feature',
  '',
  'worktree /repo/.worktrees/pinned',
  'HEAD 789abc',
  'detached',
}

-- parse_worktrees
local parsed = worktree.parse_worktrees(PORCELAIN)
check_equal('parses every worktree', #parsed, 3)
check_equal('reads the branch name', parsed[2].branch, 'feature')
check_equal('leaves a detached worktree without a branch', parsed[3].branch, nil)

local bare = worktree.parse_worktrees { 'worktree /repo.git', 'bare' }
check_equal('marks a bare repository', bare[1].bare, true)

-- build_formatter
local MIXED = {
  { path = '/repo', branch = 'main' },
  { path = '/repo/long', branch = 'refactor/controls-presenters' },
  { path = '/repo/pinned' },
}
local format = worktree.build_formatter(MIXED)
local rendered = vim.tbl_map(format, MIXED)

check_equal('keeps the short branch name', rendered[1]:match '^(%S+)', 'main')
check_equal('labels a detached worktree', rendered[3]:match '^(%S+)', 'detached')
check('never truncates a long branch name', rendered[2]:find('refactor/controls-presenters', 1, true) == 1, rendered[2])

local path_columns = vim.tbl_map(function(line)
  return line:find '/repo'
end, rendered)
check_equal('starts every path in the same column', path_columns, { path_columns[1], path_columns[1], path_columns[1] })
check_equal('sizes the column to the longest branch', path_columns[1], #'refactor/controls-presenters' + 2)

local short_only = { { path = '/repo', branch = 'main' } }
check_equal('shrinks the column when every branch is short', worktree.build_formatter(short_only)(short_only[1]), 'main /repo')

-- collect_worktrees
local outside = vim.fn.tempname()
vim.fn.mkdir(outside, 'p')
vim.cmd.cd(vim.fn.fnameescape(outside))
local collected, err = worktree.collect_worktrees()
check_equal('reports an error outside a git repository', collected, nil)
check_equal('names the error', err, 'Not inside a git repository')

-- find_unsaved_buffers / switch_to
local target = vim.fn.tempname()
vim.fn.mkdir(target, 'p')

local dirty = vim.api.nvim_create_buf(true, false)
vim.api.nvim_buf_set_name(dirty, outside .. '/dirty.txt')
vim.api.nvim_buf_set_lines(dirty, 0, -1, false, { 'unsaved' })
check_equal('finds the unsaved buffer', worktree.find_unsaved_buffers(), { dirty })
check_equal('refuses to switch with unsaved changes', worktree.switch_to(target), false)
check_equal('leaves the cwd alone when refusing', vim.fn.getcwd(), vim.fn.resolve(outside))

vim.bo[dirty].modified = false
check_equal('switches once nothing is unsaved', worktree.switch_to(target), true)
check_equal('changes the cwd to the worktree', vim.fn.getcwd(), vim.fn.resolve(target))
check_equal('leaves no buffers behind', worktree.find_unsaved_buffers(), {})
check_equal('opens no file after switching', vim.api.nvim_buf_get_name(0), '')

vim.fn.delete(outside, 'rf')
vim.fn.delete(target, 'rf')

if failures > 0 then
  print(failures .. ' failing check(s)')
  os.exit(1)
end
print 'all checks passed'
