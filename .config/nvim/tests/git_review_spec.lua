-- Tests for custom.git_review.
--
-- Run from the nvim config directory:
--   nvim -l tests/git_review_spec.lua

package.path = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h:h') .. '/lua/?.lua;' .. package.path

local review = require 'custom.git_review'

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

-- base_candidates
check_equal('falls back through the conventional base branches', review.base_candidates(), {
  'origin/main',
  'origin/master',
  'origin/develop',
})

-- rev argument builders
check_equal('diffs a single commit against its parent', review.commit_diff_args 'abc123', { 'abc123^!' })
check_equal('diffs the branch against its merge base', review.branch_diff_args 'origin/main', { 'origin/main...HEAD' })
check_equal('scopes the history panel to the branch', review.history_args 'origin/main', { '--range=origin/main...HEAD' })
check_equal('lists only the commits the branch adds', review.log_range 'origin/main', 'origin/main..HEAD')

-- toggle_action
local live_tabpage = vim.api.nvim_get_current_tabpage()
local dead_tabpage = 9999
check('a dead tabpage really is invalid', not vim.api.nvim_tabpage_is_valid(dead_tabpage), 'the test fixture needs a tabpage handle that does not exist')

check_equal('leaves the view by following the file under the cursor', review.toggle_action({ tabpage = live_tabpage }, true), 'goto_file')
check_equal('re-enters a view that is still open', review.toggle_action({ tabpage = live_tabpage }, false), 'enter_tab')
check_equal(
  'rebuilds a view whose tabpage is gone',
  review.toggle_action({ tabpage = dead_tabpage, last_spec = { cmd = 'DiffviewOpen', args = { 'abc123^!' } } }, false),
  'reopen'
)
check_equal('does nothing when no review was ever opened', review.toggle_action({}, false), 'none')
check_equal('ignores a stale tabpage when nothing can be rebuilt', review.toggle_action({ tabpage = dead_tabpage }, false), 'none')

-- resolve_base
vim.g.git_review_base = 'origin/release'
check_equal('prefers an explicit override', review.resolve_base(), 'origin/release')
vim.g.git_review_base = nil

local outside = vim.fn.tempname()
vim.fn.mkdir(outside, 'p')
vim.cmd.cd(vim.fn.fnameescape(outside))
local base, err = review.resolve_base()
check_equal('reports no base outside a git repository', base, nil)
check('names the error outside a git repository', err ~= nil and err:match 'base branch' ~= nil, vim.inspect(err))
vim.fn.delete(outside, 'rf')

if failures > 0 then
  print(failures .. ' failing check(s)')
  os.exit(1)
end
print 'all checks passed'
