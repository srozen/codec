# Settings

Open Settings with ⌘,. Changes apply as you make them, unless a setting says it applies to new panes.

![The four themes](images/themes.png)

## Appearance

- **Theme**: Codec (green on black, after the codec screen), Arctic, Amber and Daylight. Also in the command palette.
- **Text**: the font (SF Mono by default, or any monospaced font you have) and its size, 9 to 24 points. ⌘+ / ⌘− / ⌘0 change the size from anywhere.
- **Window**: blur behind the window, its opacity, dimming inactive split panes, CRT scanlines, and whether Codec [reopens your windows and tabs](tabs-and-panes.md#picking-up-where-you-left-off) at launch, with what each pane showed and its commands.
- **Commands**: a line between commands in the terminal, with a bar beside the ones that failed, and a shade behind every other one, each on by default. See [The command line › Telling commands apart](command-line.md#telling-commands-apart-zsh).
- **Status bar**: show or hide the CPU, memory and network meters.

## Shell

- **Shell**: the program panes run (your login shell by default), and whether Option acts as Meta.
- **Shell integration**: what makes the zsh features work. See [Getting started › Shell integration](getting-started.md#shell-integration-zsh).
- **Command line**: suggestions from history as you type, ↑ and ⌃R for the history menu and search, friendlier Tab completion (these apply to new panes; your `.zshrc` settings win), and [how long commands usually take](commands-sidebar.md#how-long-it-usually-takes).
- **Command output**: fold a command's output once the command after it is done, when it's longer than so many lines (100 by default). Off by default. See [Command line › Folding output](command-line.md#folding-output).
- **Listing files**: whether `ls`, eza and Tab completion show files in the theme's colors, and whether `ls` runs eza, with icons (with a button to install eza when it's missing). See [The command line › Listing files](command-line.md#listing-files). These apply to new panes.
- **Project settings**: whether to use a repository's own [settings](project-settings.md) (`.codec/config.yml`), and your answers about the variables, startup commands and layouts of each: change one, or forget it so Codec asks again.
- **Project environments**: whether to [activate a project's Python environment](prompt-and-status-bar.md#project-environments-zsh) (`.venv`) when you go into it, and your answer for each project: change it, forget it so Codec asks again, or remove the ones about projects that can't be found anymore, which are flagged.
- **Coding agents**: whether tabs show what a [coding agent](tabs-and-panes.md#coding-agents) in them is doing and alert you when it needs you; Install Hooks (or Remove Hooks) for Claude Code and for Codex, which edit `~/.claude/settings.json` and `~/.codex/hooks.json`; and other programs to count as agents, by name.
- **Apple Intelligence**: whether failed commands offer to be [explained](commands-sidebar.md#why-did-it-fail) by Apple's on-device model.
- **History**: whether Codec records the commands you run, and a button to forget everything recorded so far. Forgetting also hides older commands from your shell's history file in Codec, without changing the file.
- **Scrolling**: how far the trackpad and the mouse wheel scroll, from 1× (the scrollback follows your fingers, a line per notch of the wheel) to 5×. 2× by default.
- **Selection**: copy text as soon as it's selected.

## Prompt

The Codec prompt (the default) and its builder, or your shell's own prompt. See [Prompt and status bar](prompt-and-status-bar.md).

## Alerts

- **When the shell exits**: close the pane unless the shell crashed (the default), always close it, or always keep it open.
- **Bell**: in the focused pane, visual only, visual plus a codec lock-on, visual plus the system alert, or nothing. And whether panes you're not looking at notify you of a bell or of a command that ran for more than 10 seconds.
- **Codec sounds**: on or off, also when opening and closing panes, and their volume, with buttons to hear each one.

## Updates

The version you have, whether Codec looks for a newer one once a day, and Check Now. See [Getting started › Updates](getting-started.md#updates).
