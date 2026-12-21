# Project settings

![Going into a project with its own settings: the window takes its theme, and Codec asks before setting its variables and running its startup command](images/project-settings.png)

A project can bring its own settings, and the tabs you open for it every morning. They're files in its repository's `.codec` folder, next to [Intel](intel.md), so you can commit them and share them:

- **`.codec/config.yml`**: its theme, prompt, tab title, environment variables and startup commands.
- **`.codec/layouts/`**: its layouts, each a tab with its splits, folders and commands.

`~/.codec` has the same two for yourself. A project is a git repository, and its settings apply in all its folders.

## The config file

```yaml
theme: Amber
prompt: [directory, branch, kubernetes, duration, status]
env:
  DATABASE_URL: postgres://localhost/app_dev
  RAILS_ENV: development
startup:
  - nvm use
tab_title: api
```

Every key is optional. Codec rereads the file at each prompt, so edits show up without opening a new pane.

| Key | What it does | Asks first? |
|---|---|---|
| `theme` | `Codec`, `Arctic`, `Amber` or `Daylight` | No |
| `prompt` **(zsh)** | The Codec prompt's segments, in order: these show and no others. Colors and style stay yours, and it has no effect if you use your shell's own prompt. | No |
| `tab_title` | The tab's name while its shell is idle in the project. A name you gave the tab wins. | No |
| `env` **(zsh)** | Variables to set while the shell is in the project. Leaving puts back what was there before. | Yes |
| `startup` **(zsh)** | Commands to run at each pane's first prompt in the project, one after the other. They run like commands you typed, so they show in the Commands sidebar. | Yes |

Values are taken as written: `$HOME` in a variable isn't expanded. The prompt's segments are `directory`, `branch`, `changes`, `user`, `time`, `date`, `python`, `kubernetes`, `duration`, `status` and `jobs`.

The theme is the whole window's: it's the one the focused pane's project asks for, and it changes as the focus moves to a pane in another project. The theme in Settings is back once you leave.

### Your own defaults

`~/.codec/config.yml` takes the same keys, and applies in every repository. The project's file wins where both say something; variables are merged, and your startup commands run before the project's. It's your own file, so Codec doesn't ask about it.

## Always, This Time or Never

A repository you just cloned could set or run anything, so before its variables and startup commands apply, Codec asks at the top of the pane, saying what they are (rest the pointer on it for all of them, with the variables' values):

- **Always** uses them now and from then on, in every pane.
- **This Time** uses them in this pane until you leave the project.
- **Never** leaves them out, and doesn't ask again.
- **×** puts it off: this pane doesn't ask again, others do.

If the variables or commands change after you chose Always, by a `git pull` for example, Codec asks again before using the new ones.

Settings › Shell › Project settings lists your answers, to change or forget, and turns project settings off altogether.

## Layouts

![A layout open in its tab, and the project's layouts at the top of Intel](images/layouts.png)

A layout opens a tab with its panes, each in its folder and running its command: the server on the left, the tests on the right, a shell below.

**To make one**, arrange a tab the way you want it, start what should run in each pane, then right-click the tab › **Save Tab as Layout…** (or "Save Current Tab as Layout…" in the command palette). The form shows the file it will write, with the commands running at that moment. Save it to Personal or to the project.

![The form for saving a tab as a layout, with the file it will write](images/layout-save.png)

**To open one**, click it under **Layouts** in [Intel](intel.md) (⇧⌘I), or pick "Layout: …" in the command palette. Codec asks about the commands of a project's layout the first time, and again if they change. Never opens it without running them. Your personal layouts, and the ones you save yourself, don't ask.

Commands wait for the project's startup commands, and for your answer about its settings if there's a question. In a pane whose folder doesn't exist, the command isn't run, and the pane says so.

### The layout file

```yaml
title: dev
split: horizontal          # left | right
shares: [0.6, 0.4]
panes:
  - directory: .
    command: npm run dev
  - split: vertical        # top | bottom
    panes:
      - directory: .
        command: npm test -- --watch
      - directory: packages/api
```

| Key | Meaning |
|---|---|
| `title` | The tab's name, and the layout's in the list. Without one, the file name is used. |
| `split` | `horizontal` puts the panes side by side, `vertical` stacks them. Horizontal without one. |
| `shares` | How the panes share the length, in order. Even without one. |
| `panes` | The panes, each with a `directory` and a `command`, both optional, or a `split` of its own. |

Folders are relative to the repository; `~` and full paths work too. In a personal layout, they're relative to the project you're in when you open it, so one layout can serve many projects.

## What the files can hold

Both are simple YAML: `name: value` lines, lists as `- item` lines or `[a, b]`, quotes where you want them, and `#` comments. Indent with spaces. Values over several lines, `{…}` maps and anchors aren't supported. In a config file, a line Codec can't use is skipped and the rest applies; a layout it can't read is marked in the list, with the reason in its tooltip.
