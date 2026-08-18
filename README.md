# dotfiles

Personal dotfiles for zsh, tmux, Neovim and Alacritty.

## Install

Symlinked into `$HOME` with [GNU Stow](https://www.gnu.org/software/stow/):

```sh
git clone <this-repo> ~/dotfiles
cd ~/dotfiles
stow .
```

## Contents

- `.zshrc`, `.p10k.zsh` — zsh + Powerlevel10k prompt
- `.tmux-sessionizer` — project/session picker
- `.config/nvim` — Neovim (kickstart-based)
- `.config/tmux` — tmux + tpm plugins
- `.config/alacritty` — Alacritty terminal (Catppuccin)
- `bin/` — helper scripts (tmux sessionizer, git worktrees, Claude helpers)
