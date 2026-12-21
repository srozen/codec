# Tabs and panes

![Two panes side by side, with the branch switcher open](images/branches.png)

## Tabs

Tabs live in the title bar. ⌘T opens one after the last tab, in the current directory; ⌘1…⌘9 go to a tab, ⇧⌘] / ⇧⌘[ or ⌃⇥ move between them.

A tab is titled after what's running in it. To name it yourself, double-click it, right-click › Rename Tab…, or press ⇧⌘R. Clear the name to go back to the automatic title. Right-click › Save Tab as Layout… keeps its panes, folders and running commands, to [open again](project-settings.md#layouts).

Rest the pointer on a tab for its folder, and the [ports](prompt-and-status-bar.md#listening-ports) its panes' programs are listening on: "Listening on :3000 (node)". The [Ports tab](prompt-and-status-bar.md#every-port-in-one-place) of the right sidebar (⇧⌘O) and Window › Listening Ports list them for every tab and window, and go to the pane of the one you choose.

Drag a tab along the tab bar to put it elsewhere; ⌘1…⌘9 follow the new order, and so does the window when Codec reopens it. Middle-click a tab to close it.

## Splits

Split any pane right (⌘D) or down (⇧⌘D), left (⌃⌘←) or up (⌃⌘↑); ⌃⌘→ and ⌃⌘↓ split right and down too. The new pane opens in the same directory. Splits nest as deep as you like.

- ⌘] / ⌘[ go to the next or previous pane, ⌥⌘ with an arrow to the pane in that direction.
- Inactive panes dim, so you always know which one has the keyboard (Settings › Appearance › Dim inactive split panes).
- Drag the line between two panes to resize them. Each split keeps its sizes when you switch tabs, when panes are added or closed (a new pane takes half of the one it split from), and when Codec reopens it.

## Picking up where you left off

Quit Codec and open it again, and your windows come back as you left them: each with its tabs in order, their names, their splits at their sizes, which tab and pane had focus, and every pane in the folder it was in. If a folder has gone since, the pane opens in the nearest one that's left.

Each pane also shows what it showed when you quit, in its colors, under a "Restored" line, and its [Commands sidebar](commands-sidebar.md) still lists the commands it ran, with their output: yesterday's build output is still there. The programs that were running don't come back: each pane starts a fresh shell below.

Closing a window yourself forgets it; quitting keeps everything that's open. Codec saves the windows as you go, so they come back even if it didn't get to quit normally; what panes showed is kept when you quit.

Settings › Appearance › Window turns both off: Reopen windows and tabs from last time, and With what each pane showed, and its commands. What panes showed is kept in `~/Library/Application Support/Codec/Saved Panes`, readable only by you, and deleted once it's been shown again.

## Reopening a closed tab

Closed a tab by mistake? ⇧⌘T (Shell › Reopen Closed Tab) brings it back, after the current tab: its splits, folders and name, and what its panes showed. It works for the last ten tabs you closed, including the tabs of a window you closed, while Codec is open.

## Closing safely

Before a tab, a pane or a window closes, or Codec quits, it checks whether that would end something still running, in the foreground or in the background (`npm run dev &` counts; the shell's own helpers don't), and names what would be terminated before asking. A program that's [listening on a port](prompt-and-status-bar.md#listening-ports) is named with it, even when it was started by something else: "“npm” and “node” (listening on :3000) are still running and will be terminated."

## When something needs you

A bell, or a command that ran longer than 10 seconds finishing, in a pane you aren't looking at:

- marks its tab,
- badges the Dock icon,
- posts a notification (click it to go there),
- plays the codec call, if sounds are on.

In the focused pane, the bell shows a small "!" at the cursor. What the bell does is up to you in [Settings › Alerts](settings.md#alerts).

A [coding agent](#coding-agents) that stops to ask you something, or finishes a turn longer than 10 seconds, in a pane you aren't looking at, does the same.

## Coding agents

You start `claude` in one tab, go on with something else in another, and the agent stops to ask whether it may run the tests. Nothing tells you, and ten minutes go by. Codec watches the agents running in its panes and shows what each one is doing on its tab and in the status bar.

![Coding agents in tabs, each with its logo: Claude waiting for permission to run the tests, with a clock of how long it has waited; Gemini editing a file; Codex finished](images/agents.png)

Each agent shows who it is before its tab's title: its maker's logo, exactly as they supply it (Claude's Spark, the OpenAI Blossom for Codex, Gemini CLI's prompt, Cursor's cube, and those of Aider, opencode, Amp, Qwen Code, Goose and Crush). An agent Codec doesn't know gets a badge of two letters instead. Beside it, Codec's signal bars say how it's doing:

- **Working**: the bars rise and fall. The status bar says what it's doing: "editing CheckoutView.swift", "running swift test", "searching for sizeChanged", "thinking", with how long the turn has taken.
- **Waiting for you**: the tab takes on the theme's call color, its edge breathing, the bars blink like a call lamp, and a clock counts how long the agent has waited. The status bar says what it asks: "wants to run swift test", "has a question". In a pane you aren't looking at, Codec alerts you as it does for a bell: the tab, the Dock, a notification ("Claude wants to run swift test"; click it to go there) and the codec call, if sounds are on.
- **Finished**: a check beside the logo, until you look at the pane. The status bar sums up the turn: "finished: edited 3 files, ran 2 commands, 1 failed". A turn longer than 10 seconds that finishes out of sight notifies you too.
- **Ready**: the logo alone, while it waits for your next prompt.

The tab's title names the folder too, "claude · codec", since agents often run in several projects at once. Hover the tab for what its agent is doing.

### What it did, step by step (zsh)

![The Commands sidebar: claude, with each file it read and edited and each command it ran under it, the last one waiting for permission](images/agent-steps.png)

In the [Commands sidebar](commands-sidebar.md), an agent's command has what it did listed under it: each file it read or edited, each command it ran, each search, with a dot for how it went (green, red for a failure, pulsing while it runs, in the call color while it waits for your permission) and how long it took. Click a file it read or edited to open it in the [editor](files-and-editor.md#editor). The newest eight are shown; click the row above them for the rest. They're kept with the command, saved and brought back with the pane, and leave the list while you filter it.

### Claude Code's and Codex's hooks

Claude Code and Codex say exactly what they're doing through their hooks ([Claude Code's](https://code.claude.com/docs/en/hooks), [Codex's](https://learn.chatgpt.com/docs/hooks)), once they run Codec's: in Settings › Shell › Coding agents, click **Install Hooks** beside each. Codec adds its own entries to `~/.claude/settings.json` or `~/.codex/hooks.json`, keeps everything else in it, and leaves a copy of the file as it was beside it (`settings.json.before-codec`, `hooks.json.before-codec`). **Remove Hooks** takes out Codec's entries and nothing else.

- Claude Code may ask you to trust a project folder before it runs any hooks there.
- Codex runs new hooks only once you've trusted them: type `/hooks` in Codex after installing them, and trust Codec's. It asks again if they change.
- Codex says it waits for your permission, but not when it's waited a while, as Claude Code does; and it reports a failed tool call as an ended one.

The hooks run a small script Codec keeps in `~/Library/Application Support/Codec/shell-integration/agent-hook`. Outside Codec it does nothing; in a Codec pane it leaves each event in a folder only that pane reads. It never prints anything and always succeeds, so the agent carries on exactly as before. It works whatever your shell is.

A permission an agent asks for counts as waiting for you only once it's gone unanswered for a moment and a half, so the ones your rules allow never flash the tab or call you.

### Other agents

Gemini, Aider, Goose, opencode, Amp, Crush, Qwen Code and Cursor's agent are recognized by name, and so are Claude Code and Codex before their hooks are installed. Name any other in Settings › Shell › Coding agents › Also count as agents (`devin, kiro`). Codec can only guess what these are doing from their output: working while they print, quiet when they stop. The guess is drawn in grey (a badge too; a logo is always drawn as supplied), and never alerts you, since quiet could mean thinking as well as waiting.

Turn all of it off in Settings › Shell › Coding agents.

The logos belong to their makers (Claude and the Claude Spark are trademarks of Anthropic, PBC, the Blossom of OpenAI, Gemini of Google, and so on). Codec shows them only to say which agent runs in a pane, and isn't affiliated with any of their makers. Where each file comes from is in `Resources/AgentLogos/NOTICE.txt`.

## When the shell exits

A clean `exit` closes the pane. If the shell crashes or is killed, the pane stays, with a banner: Return restarts the shell, Esc closes the pane. Settings › Alerts › When the shell exits can always close the pane or always keep it instead.

## Right-click menu

Right-click in a pane for Copy, Copy Output, Select Output, Paste, Select All, Split Left / Right / Up / Down, Find, Clear Buffer, Restart Shell, Open in Finder, Copy Path, Switch Branch…, Close Pane. Programs that use the mouse (vim, htop, tmux) still get their right-clicks.

## The command palette

⇧⌘P, or the ⌘ button at the right of the tab bar, opens the command palette: every action, theme, open tab, [listening port](prompt-and-status-bar.md#listening-ports) and [Intel](intel.md) item, fuzzy-searched.
