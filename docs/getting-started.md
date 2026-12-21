# Getting started

## Requirements

- macOS 26 or later, on Apple silicon or Intel
- Xcode 26 or later (Swift 6), to build it yourself

## Install

Download Codec from [codec.srozen.com](https://codec.srozen.com), open the disk image and drag Codec to Applications.

Codec is signed with a Developer ID and notarized by Apple, so macOS opens it like any app from the web. Versions up to 0.1.6 weren't: if you have one of those, download the latest by hand once (or upgrade it with Homebrew), as it can't install a notarized version itself, and macOS asks once more for the permissions you'd given it.

Or install it with Homebrew, from the cask in this repository:

```bash
brew tap srozen/codec https://github.com/srozen/codec
brew install --cask srozen/codec/codec
```

### Updates

Once a day, Codec looks for its latest release on codec.srozen.com, or on GitHub when the website doesn't answer. When there's a newer one, it posts a notification, and Codec › Check for Updates… becomes Update to Codec 1.2.0…: choose it, or click the notification, to see what's new. **Skip This Version** stops it from announcing that one.

**Install** downloads the new version and gets it ready beside this one. Then **Install and Relaunch** puts it in place and reopens Codec with your windows, tabs and splits (programs running in them stop, and Codec asks first), or **Install on Quit** leaves it for the next time you quit. Codec only installs a version signed by the same developer as the one you have, and it checks the download against the checksum the release lists for it.

Where Codec can't replace itself, the alert offers **Download** instead, which opens the new disk image: drag Codec to Applications, then reopen it. That's when it runs from the disk image or from Downloads, or from a folder you can't write to. If Homebrew installed Codec, **Upgrade** puts `brew upgrade --cask srozen/codec/codec` at the prompt for you to run instead.

The check sends nothing about you, your Mac or what you run. Turn it off in [Settings › Updates](settings.md#updates); Check for Updates… still works.

## Build from source

```bash
git clone https://github.com/srozen/codec.git
cd codec
make run
```

`make run` builds `build/Codec.app` in release and opens it. Drag it to `/Applications` to keep it, or run it from where it is: the next `make run` rebuilds it in place, so you always run what's in your checkout.

Other targets:

```bash
make build     # debug build only
make test      # build and run all tests
make app       # build build/Codec.app without opening it
```

`make` builds with two jobs to keep memory use reasonable; override with `make run JOBS=8`. Without make: `scripts/build-app.sh [debug|release]`, `swift test`.

### Sounds

Codec plays short codec cues: a call when a background pane needs you, and, if you turn them on, a lock-on when a pane opens and a static burst when one closes or its shell crashes. Put `codec_call.mp3`, `codec_lock.mp3` and `codec_exit.mp3` in `Resources/Sounds/` and the build bundles them. They're git-ignored, since they're game audio; without them Codec synthesizes similar cues. See [Settings › Alerts](settings.md#alerts).

## First steps

Open a few panes and try the things Codec adds on top of a terminal:

1. **Split** the window with ⌘D (right) or ⇧⌘D (down). New panes open in the current directory.
2. **Run a few commands**, then press ⇧⌘L: the [Commands sidebar](commands-sidebar.md) lists them, with their output, so you can go back to any of them.
3. **Press ↑** at an empty prompt for the [history menu](command-line.md#history-menu), or ⌘Y to search everything you've run, anywhere.
4. **Press ⇧⌘E** for the [file tree](files-and-editor.md) of the project you're in, and click a file to read it beside the terminal.
5. **Press ⇧⌘I** for [Intel](intel.md): save a command you'll need again, with blanks to fill in next time.
6. **Press ⇧⌘P** for the command palette: every action, theme and tab, fuzzy-searched.

## Shell integration (zsh)

Codec loads a small hook script into zsh through `ZDOTDIR`, then your own startup files (`.zshenv`, `.zprofile`, `.zshrc`, `.zlogin`), unchanged. The hooks report:

- where each prompt starts and ends, and where each command's output starts and ends (OSC 133 marks),
- the working directory (OSC 7),
- each command's text, exit status and duration.

That's what the Commands sidebar, the status bar, ⌘↑ / ⌘↓ between commands, the lines and shades that set them apart, Copy Output, history with folders and durations, notifications for long commands, the editable command line and Codec's prompt are built on.

Turn it off in Settings › Shell › Shell integration; it applies to new panes. Other shells (bash, fish, nushell…) run as plain terminals: set one in Settings › Shell.

## Where Codec keeps things

| What | Where |
|---|---|
| Settings, window state, and the windows and tabs to reopen | `~/Library/Preferences` (the app's defaults) |
| What each pane showed, kept when you quit | `~/Library/Application Support/Codec/Saved Panes`, readable only by you |
| Command history | `~/Library/Application Support/Codec/history.jsonl`, plus your zsh history file, which Codec reads but never changes |
| Your Intel | `~/.codec/intel` |
| A project's Intel | `.codec/intel` in its git repository |
| The shell integration scripts and your prompt | `~/Library/Application Support/Codec/shell-integration` |
| Your defaults for every project, and your layouts | `~/.codec/config.yml` and `~/.codec/layouts` |
| Which projects you let set variables and run commands | `project-decisions` in the shell integration's folder, one line per answer |
| Which Python environments you let Codec activate | `venv-decisions` in that same folder, one line per answer |
