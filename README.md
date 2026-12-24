# dotfiles

macOS shell, git, tmux and kitty configuration managed with [chezmoi](https://www.chezmoi.io): zsh with [antidote](https://github.com/mattmc3/antidote) and [starship](https://starship.rs), a templated git config, tmux with a `C-Space` prefix and vi copy-mode, and kitty.

## Bootstrap

```sh
brew install chezmoi
chezmoi init JohnWalshCoding
chezmoi diff
chezmoi apply -v
```

`chezmoi diff` shows what will change before anything is written; `apply` overwrites `~/.zshrc`, `~/.gitconfig` and `~/.tmux.conf`, and adds a line to `~/.zprofile`.

One-liner:

```sh
sh -c "$(curl -fsLS get.chezmoi.io)" -- init --apply JohnWalshCoding
```

Non-interactive:

```sh
chezmoi init JohnWalshCoding --promptBool "work machine=false" --promptString "git name=Jane Doe,git email=jane@example.com"
```

Add `--one-shot` to take a copy without keeping any chezmoi state.

Update later with `chezmoi update`; refresh the antidote checkout with `chezmoi apply -R`.

## Prompts

Answers are stored in `~/.config/chezmoi/chezmoi.toml` and never committed.

| Prompt | Data key | Controls |
|---|---|---|
| work machine | `work` | Enables the optional `workRepoUrl` prompt |
| shared or remote server | `remote` | Skips kitty, workmux, rexmux, the Rex keys, review-tour, the global gitignore and the Ubuntu install script |
| git name | `name` | `user.name` |
| git email | `email` | `user.email` |
| gpg signing key id | `signingKey` | `user.signingkey` and `commit.gpgsign = true`; blank disables signing |
| github username | `githubUser` | `[github] user`; blank omits the section |
| work layer git ssh url | `workRepoUrl` | When set on a work machine, clones that repo into `~/.zsh/work` |

## Local layers

These are never managed by this repo and are picked up when present:

- `~/.zshrc.local`, sourced near the end of `~/.zshrc`
- `~/.zsh/work/*.zsh`, sourced before `~/.local/bin` is added to `PATH`
- `~/.gitconfig.local`, included last so its values win
- `~/.tmux.conf.local`, sourced last so its bindings win

## Claude Code skill

`~/.claude/skills/chezmoi` installs a `/chezmoi` skill for Claude Code that pulls and applies this repo with a review step, or pushes local changes after checking every OS/work/remote variant still renders. Boxes without a push credential save the change to `~/dotfiles-outbox/` as a patch instead, and the machine that publishes pulls it in with `/chezmoi pull from <box>`, which reviews and applies it before pushing. It is skipped on remote profiles.

## Rex and rexmux

On a Mac, `~/.config/rex/init.lua` gives [Rex](https://www.superlogical.com/rex/docs) a tmux-style `C-Space` prefix. After it changes, run `rex config reload`. Rex itself is installed separately.

`C-Space Space` lists the coding agents on this Mac and every connected host, and choosing one goes to its tab. Agents that need an answer or have failed come first, longest wait at the top, then finished, working and idle ones. Each row says the tab, the project, the host if it isn't this Mac, the state, how long, and the agent's own message. It lists any program that reports [Program Status](https://www.superlogical.com/rex/docs/build/program-status), not only rexmux ones. A host that isn't connected, or doesn't answer in about 2 seconds, is named at the end, and choosing that row says why and offers to try again. The list is the same whichever machine's session you open it from.

After the agents come the projects that have none running: the folders in `~/projects` that hold a `.git`, on this Mac and each connected host. Choosing one starts `claude --agent coordinator` there and goes to it, in a new tab if a session with the project's name is open and in a new session if not. When Claude quits, the tab becomes a shell in the project folder. On a machine without `~/.claude/agents/coordinator.md` the row says "Start plain Claude" and that is what it does. If a tab started this way is still running Claude, choosing the project again goes to that tab. The projects folder is a setting at the top of `agents.lua`. To list the projects on a machine where nothing is open, Rex needs a session there, so one called "looking for projects" exists for a moment.

The code is in `~/.config/rex/agents.lua`. `python3 tests/test_rex_agents.py` tests it against its own Rex servers, and `--show` prints example lists.

`rexmux` runs coding agents in git worktrees, each in its own Rex tab, next to workmux. It installs to `~/.local/bin/rexmux`, with settings in `~/.config/rexmux/config.toml`, and needs Python 3.11+. Like workmux, it is skipped on remote profiles and on machines without `~/.claude/agents/coordinator.md`.

`topic` and `cxtopic` open a tab in the current Rex session when run inside Rex, and a tmux window otherwise, including in tmux running inside Rex.

`rexmux` is an exact copy from its own repo, which isn't public. To refresh it, on a machine with a checkout in `~/projects/rexmux`:

```sh
src=$(chezmoi source-path)/dot_local/bin
git -C ~/projects/rexmux show main:rexmux > "$src/executable_rexmux"
git -C ~/projects/rexmux rev-parse main > "$src/.rexmux-commit"
```

Then review, commit and apply as usual. `cat "$(chezmoi source-path)/dot_local/bin/.rexmux-commit"` prints the commit the copy came from. chezmoi never installs that file. Edit rexmux in its own repo, not here.

Rex tabs that run a command use a login shell that doesn't read `~/.zshrc`, so `~/.zprofile` puts `~/.local/bin` on `PATH` as well. chezmoi only adds that line at the end of `~/.zprofile` and keeps everything else in the file, so machine-specific lines can stay there.

## Optional dependencies

```sh
brew install starship eza git-delta neovim tmux
brew install --cask kitty font-blex-mono-nerd-font
```

Each is optional: without eza `ls` stays plain, without delta the git pager sections are omitted, and without starship the default prompt is used. nvm, pyenv and sdkman hooks are no-ops when the tool is absent. Installing delta or git-lfs later needs a `chezmoi apply` to render their git sections.

## Linux (Ubuntu)

The same bootstrap works on Ubuntu. On the first apply, `run_once_before_10-install-packages-ubuntu.sh` installs zsh, tmux, eza and delta from apt, and neovim, starship and workmux into `~/.local/bin`, so expect a sudo prompt. Run `chezmoi apply` once more afterwards so the git config picks up delta, then switch shells with `chsh -s "$(command -v zsh)"`.

On Linux the tmux status bar is orange and shows the hostname, and the battery indicator is skipped.

## Nested tmux

To avoid nesting, attach to a remote session from a terminal tab that isn't running tmux, e.g. `ssh -t <host> "tmux new -A -s main"`.

When you are nested, press `F12` in the outer tmux to pass every key, prefix included, to the inner one. The outer status bar dims and shows `KEYS OFF`. Press `F12` again to take the keys back.

Copies use OSC 52, so `y` in copy mode on a remote session lands in the local clipboard, through ssh and through an outer tmux.
