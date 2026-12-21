<p align="center">
  <img src="docs/images/icon.png" width="128" height="128" alt="Codec's icon">
</p>

<h1 align="center">Codec</h1>

<p align="center">
  <strong>A native macOS terminal that remembers what you did.</strong><br>
  Every command and its output, your saved scripts and notes, your files and your history, one keystroke away, in a window of Liquid Glass.
</p>

<p align="center">
  <a href="https://codec.srozen.com/download"><img src="https://img.shields.io/badge/Download_for_macOS-4be49c?style=for-the-badge&logo=apple&logoColor=0c1310" alt="Download for macOS"></a><br>
  <sub>For macOS 26 or later, on Apple silicon or Intel. With Homebrew, or from source: see <a href="#get-it">Get it</a>.</sub>
</p>

<p align="center">
  <a href="https://github.com/srozen/codec/actions/workflows/ci.yml"><img src="https://github.com/srozen/codec/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <img src="https://img.shields.io/badge/macOS-26%2B-black?logo=apple" alt="macOS 26+">
  <img src="https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white" alt="Swift 6">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue" alt="MIT License"></a>
</p>

<p align="center">
  <img src="docs/images/hero.png" alt="Codec with the file tree, a zsh session with Codec's prompt, and the Commands sidebar">
</p>

You ran a dozen things, went on for a while, and now you need to know what that build printed twenty minutes ago. Or you need the command you ran last Tuesday, in another folder, with a different branch. Codec is a terminal built around that moment: it keeps track of what you run, where and how it went, and puts it back in front of you without leaving the keyboard. It's written in Swift for macOS, with AppKit, SwiftUI and SwiftTerm: no Electron, no account, and nothing about you or what you run leaves your Mac.

## Every command, remembered

<img src="docs/images/commands.png" alt="The Commands sidebar with a command's output open">

The **Commands sidebar** (⇧⌘L) lists everything the pane ran, under the folder it ran in: whether it worked, how long it took, the last line it printed. Click one and the terminal scrolls back to it and marks it. Open its output in a viewer you can search, copy from, or run again, even after it has scrolled out of the buffer, ⌘K cleared it, or you quit and came back the next day. Filter by what commands printed, not just what you typed. And for the commands you run again and again, Codec knows how long they usually take: the build's progress shows in the status bar and on its tab while it runs, and it tells you when today's run is slower than usual.

→ [Commands sidebar](docs/commands-sidebar.md)

## Intel: the commands you keep coming back to

<img src="docs/images/intel.png" alt="Intel in the left sidebar, organised in folders, with a script's form open">

Save a command with the blanks left in (`{{branch}}`, `{{env}}`) and run it next time from a form with defaults and choice lists. When you save one from the Commands sidebar, Codec spots the parts that tend to change (the branch, paths, URLs, numbers) and offers them as variables, one click each. Keep notes beside them as Markdown documents whose shell blocks you can **▶ Run** from the page.

Intel is plain Markdown in folders: yours in `~/.codec/intel`, and your team's in the repository's `.codec/intel`, committed and shared like the rest of the code.

→ [Intel](docs/intel.md)

## History that knows where you were

<img src="docs/images/history.png" alt="The history search, grouped by day, with folders, durations and failures">

↑ at the prompt walks back through what you've run, as in any shell, with a menu above the prompt showing where you are. ⌃R or ⌘Y opens the full search: every command with the folder it ran in, how long it took, whether it failed, ranked by how well it matches, then by whether it ran here. As you type, the rest of your last matching command waits dimmed after the cursor; → takes it.

→ [The command line](docs/command-line.md)

## Your project beside the shell

<img src="docs/images/editor.png" alt="The file tree colored by git status, and Swift code in the editor">

The **file tree** (⇧⌘E) follows you as you `cd`, colors files by git status, and fuzzy-finds any file in the project. Click a file to read it beside the terminal, highlighted in twenty-odd languages; edit it with the keys you'd expect from a code editor. Markdown renders live, with Run buttons on its shell blocks, so a project's README becomes something you can click through.

→ [Files and editor](docs/files-and-editor.md)

## A command line that behaves like a text field

Click anywhere in the command you're typing to put the cursor there, drag to select part of it, double-click a word, ⌘X it. zsh stays the editor underneath, so your completion, key bindings and plugins keep working. Double-click a path with its line number, a URL or a flag with its value to select all of it at once. Tab completion ignores case, matches inside names, and forgives a typo.

## Agents that say when they need you

<img src="docs/images/agents.png" alt="Coding agents in tabs, each with its logo: Claude waiting for permission to run the tests, with a clock of how long it has waited; Gemini editing a file; Codex finished">

Run `claude` in one tab and get on with something in another: each agent's tab wears its maker's logo. When it stops to ask whether it may run the tests, its tab lights up in the call color with a clock counting how long it's waited, and if you're elsewhere, Codec calls you. While it works, the status bar says what it's doing, "editing CheckoutView.swift"; when it's done, its tab shows a check and what the turn did. In the Commands sidebar, each file it read or edited and each command it ran are listed under it. Claude Code and Codex report through their hooks, installed from Settings in one click; Gemini, Aider and other agents are recognized by name.

→ [Tabs and panes › Coding agents](docs/tabs-and-panes.md#coding-agents)

## Splits, branches and a prompt you build

<img src="docs/images/branches.png" alt="Two panes side by side, and the branch switcher open">

Tabs and nested splits in one window. Click the branch in the status bar or in the prompt itself to switch or create branches with a fuzzy search. Build your prompt from chips (directory, branch, changes, duration, exit status, Python environment, Kubernetes context) in a visual editor, or keep your own PS1. Quit and reopen, and your windows, tabs and splits come back, each pane in its folder, showing what it showed, with its commands. Closed a tab by mistake? ⇧⌘T. Before anything closes, Codec tells you exactly what's still running in it. The status bar shows the ports a pane's programs listen on, a click from the browser, and the Ports tab (⇧⌘O) lists them all, with names you give them and the way to each one's pane; when `npm run dev` dies because the port is taken, Codec tells you which pane has it.

→ [Tabs and panes](docs/tabs-and-panes.md) · [Prompt and status bar](docs/prompt-and-status-bar.md)

## Looks the part

<img src="docs/images/themes.png" alt="Codec, Arctic, Amber and Daylight themes">

Four themes (Codec, Arctic, Amber and Daylight) drawn through everything from the prompt chips to the file icons and `ls`, which colors files as the file tree does (and with eza, shows icons in any font), with blur, opacity and optional CRT scanlines. The status bar's CPU, memory and network meters rise in codec-style bars and seven-segment digits. When a long command finishes in a pane you're not watching, its tab lights up, you get a notification, and, if you like, the codec calls.

→ [Settings](docs/settings.md)

## Get it

Codec needs **macOS 26** or later, on Apple silicon or Intel.

**Download** it from [codec.srozen.com](https://codec.srozen.com), open the disk image and drag Codec to Applications.

**Or with Homebrew:**

```bash
brew tap srozen/codec https://github.com/srozen/codec
brew install --cask srozen/codec/codec
```

Codec checks for a new version once a day, and on Codec › Check for Updates…; it tells you when there is one, and lets you turn that off.

**Or build it** with **Xcode 26** or later: `git clone https://github.com/srozen/codec.git && cd codec && make run` builds `build/Codec.app` and opens it.

Most of what's above relies on Codec's zsh integration, which loads automatically, alongside your own `.zshrc`, unchanged.

→ [Getting started](docs/getting-started.md)

## Documentation

| | |
|---|---|
| [Getting started](docs/getting-started.md) | Install, first steps, shell integration, where things are kept |
| [Tabs and panes](docs/tabs-and-panes.md) | Tabs, splits, closing safely, alerts |
| [The command line](docs/command-line.md) | Editing, selection, history, completion, command output |
| [Commands sidebar](docs/commands-sidebar.md) | Going back to earlier commands and their output |
| [Intel](docs/intel.md) | Saved scripts and notes, folders, the file format |
| [Project settings](docs/project-settings.md) | A repository's own theme, prompt, variables and startup commands, and layouts |
| [Files and editor](docs/files-and-editor.md) | File tree, editor, Markdown |
| [Prompt and status bar](docs/prompt-and-status-bar.md) | Prompt builder, branch switcher, meters |
| [Settings](docs/settings.md) | Themes, fonts, shell, alerts, sounds |
| [Keyboard shortcuts](docs/shortcuts.md) | All of them |
| [Development](docs/development.md) | Architecture, tests, CI, screenshots |

## Built with

[SwiftTerm](https://github.com/migueldeicaza/SwiftTerm) for terminal emulation, [Nerd Fonts](https://www.nerdfonts.com)' symbols for icons in any font, and Swift 6 with strict concurrency, AppKit and SwiftUI for everything else. To find your way around the code, see [Development](docs/development.md).

## License

Codec is released under the [MIT License](LICENSE). The coding agents' logos in `Resources/AgentLogos` aren't covered by it: they belong to their makers, and are included unaltered to say which agent runs in a pane (see the NOTICE.txt beside them).
