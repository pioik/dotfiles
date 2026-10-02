-- Keymap for the git worktree switcher. The logic lives in custom.git_worktree.
return {
  'folke/snacks.nvim',
  keys = {
    {
      '<leader>gfw',
      function()
        require('custom.git_worktree').pick()
      end,
      desc = 'Git [W]orktree switch',
    },
  },
}
