-- Keymaps for local, GitLab-style branch review. The logic lives in
-- custom.git_review.

--- @param method string entry point on custom.git_review
local function review(method)
  return function()
    require('custom.git_review')[method]()
  end
end

return {
  'sindrets/diffview.nvim',
  -- The keys below would otherwise make diffview lazy, which would break
  -- typing `:DiffviewOpen` by hand.
  lazy = false,
  opts = {
    default_args = {
      DiffviewOpen = {
        '--imply-local',
        '-uno',
      },
    },
    -- Track views opened by hand as well, so the toggle always knows where the
    -- diff lives.
    hooks = {
      view_opened = function(view)
        require('custom.git_review').on_view_opened(view)
      end,
      view_closed = function(view)
        require('custom.git_review').on_view_closed(view)
      end,
    },
  },
  keys = {
    { '<leader>grc', review 'pick_commit', desc = 'Review [c]ommit of this branch' },
    { '<leader>grb', review 'open_branch', desc = 'Review whole [b]ranch' },
    { '<leader>grl', review 'open_history', desc = 'Review commit [l]og panel' },
    { '<leader>grw', review 'open_worktree', desc = 'Review [w]orking tree' },
    { '<leader>grt', review 'toggle', desc = 'Review [t]oggle diff and code' },
    { '<leader>grq', review 'close', desc = 'Review [q]uit' },
  },
}
