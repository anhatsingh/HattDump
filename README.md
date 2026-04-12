# HattDump

Contains all the scripts I need for day to day usage.

## Contents

- `setup_terminal.sh` - Bootstrap a fresh Mac or Linux box with my exact zsh
  terminal setup (Oh My Zsh + Powerlevel10k + all my tools + dotfiles).
- `dotfiles/` - The dotfiles that `setup_terminal.sh` drops into `$HOME`.
- `db_restore.sh` - Pulls a Postgres dump from a remote Docker container and
  restores it into a local one.
- `db_restore_ventahub.conf.example` - Example config for `db_restore.sh`.
- `reinstall_docker.sh` - Wipe and reinstall Docker.

## Terminal setup

On a fresh machine:

```bash
git clone https://github.com/anhatsingh/HattDump.git
cd HattDump
./setup_terminal.sh
```

Then open a new terminal window and you're done.

**What it installs:**

- Homebrew (and the build prereqs needed for it on Linux)
- zsh + Oh My Zsh + Powerlevel10k theme
- CLI tools: atuin, bat, eza, fzf, gh, git, git-delta, go, lazygit, node, uv,
  python, wget, zoxide, ffmpeg, yt-dlp, tldr, awscli, gnupg, and friends
- Custom OMZ plugins: zsh-autosuggestions, zsh-syntax-highlighting,
  zsh-completions, zsh-history-substring-search, zsh-autopair, fzf-tab,
  forgit, auto-notify
- MesloLGS NF nerd font (required for the Powerlevel10k prompt)
- Dotfiles: `.zshrc`, `.zprofile`, `.zshenv`, `.p10k.zsh`, `.gitconfig`

**Flags:**

```bash
./setup_terminal.sh --dry-run        # show what would be done
./setup_terminal.sh --skip-brew      # skip brew + package install
./setup_terminal.sh --skip-dotfiles  # don't touch dotfiles in $HOME
./setup_terminal.sh --skip-shell     # don't run chsh
```

The script is idempotent, so you can re-run it whenever you add a new tool or
plugin to `dotfiles/zshrc`. Any existing dotfiles are backed up under
`~/.dotfiles-backup/<timestamp>/` before being replaced.

After the script finishes, set your terminal font to **MesloLGS NF** (in
iTerm2: Preferences → Profiles → Text → Font).

## Database restore

```bash
cp db_restore_ventahub.conf.example db_restore_ventahub.conf
# Edit db_restore_ventahub.conf and fill in your server details
./db_restore.sh --config db_restore_ventahub.conf
```

The `.conf` file is gitignored so your server details stay local.
