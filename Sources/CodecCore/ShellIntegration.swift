import Foundation

/// zsh integration, injected through ZDOTDIR the way kitty and Ghostty do it. The hooks report:
/// - OSC 133 prompt marks (A/B/C/D), used to jump between commands,
/// - OSC 7 working directory,
/// - OSC 6973 `exec;<command>` and `done;<status>;<seconds>` (see `IntegrationEvent`),
/// - OSC 6973 `toolchain;…`: the Python environment, mise's tool versions and other version managers' variables, when they change.
///
/// With `CODEC_VENV` set, it activates a project's `.venv` on the way in and deactivates it on the way
/// out, once the user said yes; their answers are kept in `venvDecisions`.
///
/// With `CODEC_PROJECT_FILE` set, it applies what Codec writes there for the project the shell is in
/// (see `ProjectShellFile`): the prompt, and the environment variables the user allowed, put back as
/// they were on the way out.
///
/// It also adds history suggestions as you type, ↑ and ⌃R for Codec's history, and friendlier Tab
/// completion, each when Codec sets `CODEC_SUGGESTIONS`, `CODEC_HISTORY_KEYS` or `CODEC_COMPLETION`, and
/// makes `ls` run eza when it sets `CODEC_EZA`.
///
/// The user's own startup files still load, unchanged: the bootstrap `.zshenv` restores `ZDOTDIR`
/// before zsh looks for `.zprofile` and `.zshrc`.
public struct ShellIntegration: Sendable {
    /// Where the scripts are installed; `zsh/` inside it becomes the shell's ZDOTDIR.
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    /// The default location, in Application Support.
    public static func standard(fileManager: FileManager = .default) -> ShellIntegration? {
        guard let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        return ShellIntegration(directory: support.appendingPathComponent("Codec/shell-integration"))
    }

    public var zshDirectory: URL { directory.appendingPathComponent("zsh") }
    public var zshScript: URL { zshDirectory.appendingPathComponent("codec-integration.zsh") }
    /// Generated from `PromptConfiguration`; sourced before every prompt, so edits apply to open shells.
    public var promptFile: URL { zshDirectory.appendingPathComponent("prompt.zsh") }
    /// Which virtual environments the user let Codec activate; read by the shell, written by Codec.
    public var venvDecisions: VenvDecisions { VenvDecisions(file: directory.appendingPathComponent("venv-decisions")) }
    /// Which projects the user let set variables and run commands; read and written by Codec.
    public var projectTrust: ProjectTrust { ProjectTrust(file: directory.appendingPathComponent("project-decisions")) }

    /// The script coding agents' hooks run to tell their pane what they're doing, for any shell.
    public var agentHooks: AgentHooks { AgentHooks(script: directory.appendingPathComponent("agent-hook")) }

    /// Writes the scripts, replacing older versions.
    public func install(fileManager: FileManager = .default) throws {
        try fileManager.createDirectory(at: zshDirectory, withIntermediateDirectories: true)
        try agentHooks.installScript(fileManager: fileManager)
        try Self.zshenv.write(to: zshDirectory.appendingPathComponent(".zshenv"), atomically: true, encoding: .utf8)
        try Self.zshHooks.write(to: zshScript, atomically: true, encoding: .utf8)
        if !fileManager.fileExists(atPath: promptFile.path) {
            try writePrompt(.default)
        }
    }

    /// Writes the prompt open zsh sessions pick up at their next prompt.
    public func writePrompt(_ configuration: PromptConfiguration,
                            chipFills: [PromptConfiguration.Color: String] = [:],
                            tagColors: [PromptConfiguration.Color: String] = [:], frameColor: String? = nil) throws {
        try FileManager.default.createDirectory(at: zshDirectory, withIntermediateDirectories: true)
        try configuration.zshScript(chipFills: chipFills, tagColors: tagColors, frameColor: frameColor)
            .write(to: promptFile, atomically: true, encoding: .utf8)
    }

    /// Whether integration is available for `shell` (a path or a name).
    public static func supports(shell: String) -> Bool {
        (shell as NSString).lastPathComponent == "zsh"
    }

    /// `environment` with what `shell` needs to load the integration. Unchanged for unsupported shells.
    public func environment(_ environment: [String: String], forShell shell: String) -> [String: String] {
        guard Self.supports(shell: shell) else { return environment }
        var result = environment
        if let original = environment["ZDOTDIR"] {
            result["CODEC_ORIG_ZDOTDIR"] = original
        }
        result["ZDOTDIR"] = zshDirectory.path
        result["CODEC_SHELL_INTEGRATION"] = zshScript.path
        result["CODEC_PROMPT_FILE"] = promptFile.path
        result["CODEC_VENV_DECISIONS"] = venvDecisions.file.path
        return result
    }

    static let zshenv = #"""
    # Codec shell integration bootstrap. Puts your ZDOTDIR back, loads your own
    # .zshenv, then loads Codec's hooks in interactive shells.
    if [[ -n "${CODEC_ORIG_ZDOTDIR+x}" ]]; then
      export ZDOTDIR="$CODEC_ORIG_ZDOTDIR"
      unset CODEC_ORIG_ZDOTDIR
    else
      unset ZDOTDIR
    fi
    [[ -f "${ZDOTDIR:-$HOME}/.zshenv" ]] && source "${ZDOTDIR:-$HOME}/.zshenv"
    if [[ -o interactive && -n "$CODEC_SHELL_INTEGRATION" && -f "$CODEC_SHELL_INTEGRATION" ]]; then
      source "$CODEC_SHELL_INTEGRATION"
    fi

    """#

    static let zshHooks = #"""
    # Codec shell integration for zsh.
    [[ -n "$_CODEC_HOOKED" ]] && return
    typeset -g _CODEC_HOOKED=1
    zmodload zsh/datetime 2>/dev/null
    typeset -gF _codec_started=0
    typeset -gi _codec_running=0
    typeset -gi _codec_status=0
    # The last command's status and duration, for the prompt; zero when no command ran.
    typeset -gi _codec_last_status=0
    typeset -gF _codec_last_duration=0

    _codec_osc() { builtin print -rn -- $'\e]'"$1"$'\a' }

    # Runs first, so $? is still the command's status.
    _codec_capture_status() { _codec_status=$? }
    # Sets $? for whatever runs next.
    _codec_return() { return $1 }

    # Tells Codec how many lines the prompt takes, so it can find where each command's prompt begins.
    _codec_report_prompt() {
      local newlines=${(%)PS1//[^$'\n']/}
      _codec_osc "6973;prompt;$(( ${#newlines} + 1 ))"
      _codec_reported_region=0
    }

    # Ends the prompt with the 133;B mark, where the command line starts. In PS1, so that redrawing
    # the prompt (on resize, or when a theme repaints it) marks it again.
    _codec_mark_prompt() {
      [[ "$PS1" == *$'\e]133;B'* ]] || PS1+=$'%{\e]133;B\a%}'
    }

    # Runs after the other hooks, so after most themes have built PS1.
    _codec_precmd() {
      if (( _codec_running )); then
        _codec_running=0
        _codec_last_status=$_codec_status
        _codec_last_duration=$(( EPOCHREALTIME - _codec_started ))
        _codec_osc "133;D;$_codec_status"
        _codec_osc "6973;done;$_codec_status;$_codec_last_duration"
      else
        _codec_last_status=0
        _codec_last_duration=0
      fi
      local dir=${PWD//\%/%25}
      _codec_osc "7;file://${HOST}${dir// /%20}"
      _codec_env_check
      _codec_project_check
      _codec_report_toolchain
      _codec_source_prompt
      # cl=line: clicking on the command line moves the cursor there.
      _codec_osc "133;A;cl=line"
      _codec_report_prompt
      _codec_mark_prompt
    }

    # Some themes build PS1 after Codec's hook ran: Powerlevel10k moves its own hook back to the end at
    # every prompt. The prompt they drew has no mark then, and its line count was taken from the old
    # one. The line editor starts once the prompt is drawn, with the cursor where the command line
    # begins: report both from there (the mark only while nothing is typed, or it would land after it).
    _codec_line_init() {
      [[ "$PS1" == *$'\e]133;B'* ]] && return 0
      _codec_report_prompt >/dev/tty
      [[ -z $BUFFER ]] && _codec_osc "133;B" >/dev/tty
      _codec_mark_prompt
    }

    _codec_preexec() {
      _codec_started=$EPOCHREALTIME
      _codec_running=1
      local line=${1%%$'\n'*}
      _codec_osc "133;C"
      _codec_osc "6973;exec;${line//[$'\a\e']/}"
      # The whole command, every line, for Codec's history.
      _codec_osc "6973;command;$(_codec_base64 "$1")"
      # It may install tools or make a virtual environment: report what's in effect afterwards.
      [[ ${${(z)1}[1]} == (mise|uv|pyenv|rbenv|nodenv|asdf|nvm|fnm|chruby|conda|mamba|micromamba) ]] && _codec_toolchain_stale=1
    }

    _codec_base64() { builtin print -rn -- "$1" | command base64 | command tr -d '\n' }

    # --- Project settings -------------------------------------------------------------
    # Codec writes $CODEC_PROJECT_FILE for the repository this pane is in: its folder, a prompt file of
    # its own if it has one, and the variables its .codec/config.yml sets (once allowed). They're set
    # while the shell is in that folder, and put back as they were as soon as it leaves, before Codec
    # hears of it.

    typeset -g _codec_project_prompt=     # the prompt file in effect here instead of Codec's
    typeset -g _codec_project_state=      # the variables in effect, as last applied
    typeset -ga _codec_project_saved=()   # name, whether it was set, what it was, for each

    _codec_project_check() {
      typeset -g _codec_next_root= _codec_next_prompt=
      typeset -ga _codec_next_env=()
      [[ -n $CODEC_PROJECT_FILE && -r $CODEC_PROJECT_FILE ]] && source $CODEC_PROJECT_FILE
      # `*`: outside a project, a prompt of this pane's own.
      local here=${PWD:A}
      if [[ $_codec_next_root != "*" && $here != "$_codec_next_root" && $here != "$_codec_next_root"/* ]]; then
        _codec_next_prompt=
        _codec_next_env=()
      fi
      _codec_project_prompt=$_codec_next_prompt
      local state="${(pj:\0:)_codec_next_env}"
      [[ $state == "$_codec_project_state" ]] && return 0
      _codec_project_restore
      local i name
      for (( i = 1; i < $#_codec_next_env; i += 2 )); do
        name=$_codec_next_env[i]
        if [[ -v $name ]]; then
          _codec_project_saved+=($name 1 "${(P)name}")
        else
          _codec_project_saved+=($name 0 '')
        fi
        export "$name=${_codec_next_env[i+1]}"
      done
      _codec_project_state=$state
      return 0
    }

    _codec_project_restore() {
      local i
      for (( i = 1; i < $#_codec_project_saved; i += 3 )); do
        if (( _codec_project_saved[i+1] )); then
          export "$_codec_project_saved[i]=${_codec_project_saved[i+2]}"
        else
          unset $_codec_project_saved[i]
        fi
      done
      _codec_project_saved=()
      _codec_project_state=
    }

    # The project's prompt while in it, or else Codec's.
    _codec_source_prompt() {
      local file=${_codec_project_prompt:-$CODEC_PROMPT_FILE}
      [[ -n $file && -r $file ]] || file=$CODEC_PROMPT_FILE
      [[ -n $file && -r $file ]] && source $file
      return 0
    }

    # --- Python environments and tool versions -----------------------------------------
    # With CODEC_VENV set, a virtual environment (.venv with a pyvenv.cfg) in the current folder or one
    # above it is activated on the way in and deactivated on the way out, once the user allowed it: Codec
    # asks, and keeps the answers in $CODEC_VENV_DECISIONS. One activated some other way (by hand, or by
    # mise) is left alone, and so is one the user deactivated, until they leave it. Codec's own goes in
    # front of the PATH as `activate` would put it, without touching the prompt, which Codec draws.

    typeset -g _codec_venv=            # the environment Codec activated
    typeset -g _codec_venv_pending=    # one found here that the user hasn't decided about
    typeset -g _codec_venv_dismissed=  # one deactivated by hand, left off while we're in it
    typeset -g _codec_venv_foreign=    # one activated some other way, as of the last look
    typeset -g _codec_toolchain_reported=
    typeset -gi _codec_toolchain_stale=0

    # The nearest .venv from here up, in REPLY.
    _codec_find_venv() {
      local dir=$PWD
      REPLY=
      while :; do
        [[ -f $dir/.venv/pyvenv.cfg ]] && { REPLY=$dir/.venv; return 0 }
        [[ $dir == / || -z $dir ]] && return 1
        dir=${dir:h}
      done
    }

    # allow, deny or nothing (not asked yet) for an environment, in REPLY. The last answer wins.
    _codec_venv_decision() {
      REPLY=
      [[ -n $CODEC_VENV_DECISIONS && -r $CODEC_VENV_DECISIONS ]] || return 0
      local line
      for line in "${(@f)$(<$CODEC_VENV_DECISIONS)}"; do
        [[ ${line#*$'\t'} == "$1" ]] && REPLY=${line%%$'\t'*}
      done
      return 0
    }

    _codec_venv_on() {
      local line name=
      for line in "${(@f)$(<$1/pyvenv.cfg)}"; do
        [[ $line == prompt*=* ]] && { name=${line#*=}; name=${name# } }
      done
      _codec_venv=$1
      export VIRTUAL_ENV=$1 VIRTUAL_ENV_PROMPT=${name:-${1:h:t}}
      path=($1/bin ${path:#${(b)1}/bin})
      # `deactivate` works as usual, and keeps it off while you're in the project.
      (( $+functions[deactivate] )) || deactivate() { _codec_venv_dismissed=$_codec_venv; _codec_venv_off }
    }

    _codec_venv_off() {
      [[ -n $_codec_venv ]] || return 0
      path=(${path:#${(b)_codec_venv}/bin})
      [[ $VIRTUAL_ENV == "$_codec_venv" ]] && unset VIRTUAL_ENV VIRTUAL_ENV_PROMPT
      _codec_venv=
    }

    _codec_env_check() {
      [[ $CODEC_VENV == 1 ]] || return 0
      local found
      _codec_find_venv
      found=$REPLY
      [[ -n $_codec_venv_dismissed && $found != "$_codec_venv_dismissed" ]] && _codec_venv_dismissed=
      _codec_venv_pending=
      if [[ -n $VIRTUAL_ENV && $VIRTUAL_ENV != "$_codec_venv" ]]; then
        # Activated by hand or by another tool, perhaps over Codec's: theirs to manage.
        [[ -n $_codec_venv ]] && { path=(${path:#${(b)_codec_venv}/bin}); _codec_venv= }
        _codec_venv_foreign=$VIRTUAL_ENV
        return 0
      fi
      if [[ -n $_codec_venv_foreign ]]; then
        # It was deactivated: not for Codec to bring back while we're in it.
        [[ $found == "$_codec_venv_foreign" ]] && _codec_venv_dismissed=$found
        _codec_venv_foreign=
      fi
      # Codec's was turned off some other way, or we left it.
      [[ -n $_codec_venv && -z $VIRTUAL_ENV ]] && { _codec_venv_dismissed=$_codec_venv; _codec_venv_off }
      [[ -n $_codec_venv && $found != "$_codec_venv" ]] && _codec_venv_off
      [[ -z $_codec_venv && $functions[deactivate] == *_codec_venv_off* ]] && unfunction deactivate
      [[ -n $found && $found != "$_codec_venv_dismissed" ]] || return 0
      _codec_venv_decision $found
      if [[ $found == "$_codec_venv" ]]; then
        # Turned down since (from another pane, say).
        [[ $REPLY == deny ]] && { _codec_venv_off; return 0 }
        # Another hook (mise's) may have put its folders in front.
        [[ $path[1] == "$found/bin" ]] || path=($found/bin ${path:#${(b)found}/bin})
        return 0
      fi
      case $REPLY in
        (allow) _codec_venv_on $found ;;
        (deny) ;;
        (*) _codec_venv_pending=$found ;;
      esac
      return 0
    }
    _codec_env_chpwd() { _codec_env_check }

    # Activates the environment the shell is asking about, this time only: nothing is remembered, so
    # it stays on until we leave the project, and the next visit asks again.
    _codec_venv_activate_once() {
      [[ -n $_codec_venv_pending ]] || return 0
      _codec_venv_on $_codec_venv_pending
      _codec_venv_pending=
      zle _codec_refresh_prompt
    }

    _codec_base64_nonempty() { [[ -z $1 ]] || _codec_base64 "$1" }

    # Tells Codec the virtual environment and the tools mise has picked, when any of it may have
    # changed: mise records its changes to the environment in __MISE_DIFF. Only while mise is active
    # in this shell (its hook, or its shims on the PATH): otherwise its tools aren't what runs. Without
    # it, Codec reads the other version managers' files itself, from the managers this shell has and
    # the variables they set, which are sent along with conda's.
    _codec_report_toolchain() {
      local mise=0 managers= name
      (( $+commands[mise] )) && { (( $+functions[_mise_hook] )) || [[ $PATH == */mise/shims* ]] } && mise=1
      if (( ! mise )); then
        for name in pyenv rbenv nodenv asdf fnm; do (( $+commands[$name] )) && managers+=" $name"; done
        for name in nvm chruby; do (( $+functions[$name] )) && managers+=" $name"; done
      fi
      local vars="PWD=$PWD"$'\n'"managers=${managers# }"
      for name in CONDA_PREFIX CONDA_DEFAULT_ENV PYENV_VERSION PYENV_ROOT RBENV_VERSION RBENV_ROOT NODENV_VERSION \
                  NODENV_ROOT ASDF_DATA_DIR NVM_DIR NVM_BIN FNM_DIR FNM_MULTISHELL_PATH RUBY_ROOT; do
        [[ -n ${(P)name} ]] && vars+=$'\n'"$name=${(P)name}"
      done
      local state="$vars|$VIRTUAL_ENV|$_codec_venv|$_codec_venv_pending|$mise|$__MISE_DIFF|$__MISE_SESSION"
      (( ! _codec_toolchain_stale )) && [[ $state == "$_codec_toolchain_reported" ]] && return 0
      _codec_toolchain_reported=$state
      _codec_toolchain_stale=0
      local tools=
      (( mise )) && tools=$(command mise ls --current --json 2>/dev/null)
      _codec_osc "6973;toolchain;$(_codec_base64_nonempty "$VIRTUAL_ENV");$(( $#_codec_venv > 0 ));$(_codec_base64_nonempty "$_codec_venv_pending");$(_codec_base64_nonempty "$tools");$(_codec_base64 "$vars")"
    }

    # --- Editing the command line like a text field ------------------------------
    # The zsh region (mark to cursor) is the selection. Codec sends the private sequences bound below
    # (see CommandLineEditing) for mouse selections and macOS shortcuts.

    _codec_select_by() {
      (( REGION_ACTIVE )) || { MARK=$CURSOR; REGION_ACTIVE=1 }
      zle $1
    }
    _codec_select_left() { _codec_select_by .backward-char }
    _codec_select_right() { _codec_select_by .forward-char }
    _codec_select_word_left() { _codec_select_by .backward-word }
    _codec_select_word_right() { _codec_select_by .forward-word }
    _codec_select_to_start() { _codec_select_by .beginning-of-line }
    _codec_select_to_end() { _codec_select_by .end-of-line }
    _codec_mark() { MARK=$CURSOR; REGION_ACTIVE=1 }
    _codec_unmark() { REGION_ACTIVE=0 }
    _codec_step_left() { (( CURSOR > 0 )) && (( CURSOR-- )); return 0 }
    _codec_step_right() { (( CURSOR < $#BUFFER )) && (( CURSOR++ )); return 0 }
    _codec_select_all() { MARK=0; CURSOR=$#BUFFER; REGION_ACTIVE=1 }
    _codec_save_cursor() { typeset -gi _codec_saved_cursor=$CURSOR }
    _codec_restore_cursor() { CURSOR=${_codec_saved_cursor:-$CURSOR} }
    _codec_set_anchor() { typeset -gi _codec_anchor=$CURSOR }
    _codec_to_anchor() { CURSOR=${_codec_anchor:-$CURSOR} }
    # Hands the selected text to Codec, base64-encoded, for the clipboard.
    _codec_copy() {
      (( REGION_ACTIVE )) || return 0
      local from=$(( MARK < CURSOR ? MARK : CURSOR )) to=$(( MARK < CURSOR ? CURSOR : MARK ))
      local encoded=$(builtin print -rn -- "${BUFFER[from+1,to]}" | command base64 | command tr -d '\n')
      _codec_osc "6973;clipboard;$encoded" >/dev/tty
    }
    # The word around the cursor: everything up to the surrounding whitespace, so paths stay whole.
    _codec_select_word() {
      local start=$CURSOR end=$CURSOR
      while (( start > 0 )) && [[ ${BUFFER[start]} != [[:space:]] ]]; do (( start-- )); done
      while (( end < $#BUFFER )) && [[ ${BUFFER[end+1]} != [[:space:]] ]]; do (( end++ )); done
      MARK=$start CURSOR=$end REGION_ACTIVE=1
    }
    # Re-runs the prompt hooks (yours too, such as vcs_info) and redraws, keeping what's typed. Each
    # hook, and the prompt, sees the last command's status in $?, as before the prompt: otherwise a
    # prompt that shows it (%? or %(?..)) would show this widget's instead.
    _codec_refresh_prompt() {
      local hook
      for hook in $precmd_functions; do
        [[ $hook == _codec_* ]] && continue
        _codec_return $_codec_status
        $hook
      done
      # Codec may have just been told to activate a virtual environment, or not to, or have just
      # written what the project it's in sets.
      _codec_env_check
      _codec_project_check
      _codec_report_toolchain >/dev/tty
      # The prompt file counts prompts to put a blank line before all but the first; this is the same prompt again.
      (( ${_codec_prompt_count:-0} > 0 )) && (( _codec_prompt_count-- ))
      _codec_source_prompt
      # A hook may have built PS1 anew, and a new prompt style may take more or fewer lines.
      _codec_mark_prompt
      _codec_report_prompt >/dev/tty
      _codec_return $_codec_status
      zle reset-prompt
    }
    _codec_recalled() { typeset -g _codec_recalled_line=$BUFFER; _codec_clear_suggestion }
    _codec_cut() { (( REGION_ACTIVE )) && { _codec_copy; zle kill-region }; REGION_ACTIVE=0; return 0 }
    _codec_delete_to_start() {
      if (( REGION_ACTIVE )); then zle kill-region; REGION_ACTIVE=0; else zle backward-kill-line; fi
    }
    _codec_move_to_start() { REGION_ACTIVE=0; zle .beginning-of-line }
    _codec_move_to_end() { _codec_take_suggestion || { REGION_ACTIVE=0; zle .end-of-line } }

    # Typing, pasting or deleting with a selection replaces it. These wrap whatever the widgets were
    # (plugins such as zsh-autosuggestions wrap them too), so existing behavior is kept.
    _codec_self_insert() {
      (( REGION_ACTIVE )) && { zle kill-region; REGION_ACTIVE=0 }
      zle _codec_orig_self-insert
    }
    _codec_bracketed_paste() {
      (( REGION_ACTIVE )) && { zle kill-region; REGION_ACTIVE=0 }
      zle _codec_orig_bracketed-paste
    }
    _codec_backward_delete_char() {
      if (( REGION_ACTIVE )); then zle kill-region; REGION_ACTIVE=0; else zle _codec_orig_backward-delete-char; fi
    }
    _codec_delete_char() {
      if (( REGION_ACTIVE )); then zle kill-region; REGION_ACTIVE=0; else zle _codec_orig_delete-char; fi
    }

    # Plain cursor movement ends a selection, as in a text field. Codec is told when a selection
    # appears or goes away, so Copy and Cut know where to look.
    typeset -gi _codec_reported_region=0
    _codec_collapse_on_move() {
      if (( REGION_ACTIVE )); then
        case $LASTWIDGET in
          (*forward-char|*backward-char|*forward-word|*backward-word|*beginning-of-line|*end-of-line|*-line-or-*|*history*)
            REGION_ACTIVE=0 ;;
        esac
      fi
      local active=$(( REGION_ACTIVE ? 1 : 0 ))
      if (( active != _codec_reported_region )); then
        _codec_reported_region=$active
        _codec_osc "6973;region;$active" >/dev/tty
      fi
    }

    _codec_setup_editing() {
      local widget
      for widget in self-insert bracketed-paste backward-delete-char delete-char; do
        zle -A $widget _codec_orig_$widget
      done
      zle -N self-insert _codec_self_insert
      zle -N bracketed-paste _codec_bracketed_paste
      zle -N backward-delete-char _codec_backward_delete_char
      zle -N delete-char _codec_delete_char
      for widget in _codec_select_left _codec_select_right _codec_select_word_left _codec_select_word_right \
                    _codec_select_to_start _codec_select_to_end _codec_mark _codec_unmark _codec_step_left \
                    _codec_step_right _codec_select_all _codec_select_word _codec_cut _codec_delete_to_start \
                    _codec_move_to_start _codec_move_to_end _codec_save_cursor _codec_restore_cursor \
                    _codec_set_anchor _codec_to_anchor _codec_copy _codec_refresh_prompt _codec_recalled \
                    _codec_venv_activate_once; do
        zle -N $widget
      done
      local map
      for map in emacs viins; do
        # Shift+arrows, Shift+Option+arrows and Shift+Home/End extend the selection.
        bindkey -M $map $'\e[1;2D' _codec_select_left $'\e[1;2C' _codec_select_right \
          $'\e[1;4D' _codec_select_word_left $'\e[1;4C' _codec_select_word_right \
          $'\e[1;2H' _codec_select_to_start $'\e[1;2F' _codec_select_to_end
        # Codec's private sequences.
        bindkey -M $map $'\e[57001~' _codec_mark $'\e[57002~' _codec_step_left $'\e[57003~' _codec_step_right \
          $'\e[57004~' _codec_unmark $'\e[57005~' _codec_cut $'\e[57006~' _codec_select_word \
          $'\e[57007~' _codec_select_all $'\e[57008~' _codec_select_to_start $'\e[57009~' _codec_select_to_end \
          $'\e[57010~' _codec_delete_to_start $'\e[57011~' _codec_move_to_start $'\e[57012~' _codec_move_to_end \
          $'\e[57013~' _codec_save_cursor $'\e[57014~' _codec_restore_cursor \
          $'\e[57015~' _codec_set_anchor $'\e[57016~' _codec_to_anchor $'\e[57017~' _codec_copy \
          $'\e[57018~' _codec_refresh_prompt $'\e[57019~' _codec_recalled $'\e[57020~' _codec_venv_activate_once
        # Forward delete, if nothing else claims it.
        [[ $(bindkey -M $map $'\e[3~') == *undefined-key ]] && bindkey -M $map $'\e[3~' delete-char
      done
      autoload -Uz add-zle-hook-widget && add-zle-hook-widget line-pre-redraw _codec_collapse_on_move
      add-zle-hook-widget line-init _codec_line_init
      add-zle-hook-widget line-pre-redraw _codec_suggest
      add-zle-hook-widget line-finish _codec_clear_suggestion
      add-zle-hook-widget line-finish _codec_forget_recalled
      # Show the selection in the theme's selection color, unless the user styled it.
      [[ -n $CODEC_SELECTION_STYLE && ${(j: :)zle_highlight} != *region:* ]] && zle_highlight+=(region:$CODEC_SELECTION_STYLE)
    }

    # --- History ----------------------------------------------------------------------

    # A suggestion from history, dimmed after the cursor, as you type: → or End takes it, ⌥→ a word.
    # zsh-autosuggestions does this itself when it's loaded.
    typeset -g _codec_suggestion_style=${CODEC_SUGGESTION_STYLE:-fg=8}
    _codec_suggesting() { [[ $CODEC_SUGGESTIONS == 1 ]] && (( ! $+functions[_zsh_autosuggest_start] )) }
    _codec_clear_suggestion() {
      [[ -n $POSTDISPLAY || ${(j: :)region_highlight} == *memo=codec* ]] || return 0
      POSTDISPLAY=
      region_highlight=("${(@)region_highlight:#*memo=codec*}")
    }
    _codec_suggest() {
      _codec_suggesting || return 0
      _codec_clear_suggestion
      (( CURSOR == $#BUFFER && ! REGION_ACTIVE && PENDING == 0 )) || return 0
      [[ -n $BUFFER && $BUFFER != *$'\n'* && $KEYMAP != vicmd && $BUFFER != "$_codec_recalled_line" ]] || return 0
      # The most recent command that starts with what's typed and goes further.
      local match=${history[(r)${(b)BUFFER}?*]}
      [[ -n $match && $match != *$'\n'* ]] || return 0
      POSTDISPLAY=${match#$BUFFER}
      region_highlight+=("$#BUFFER $(( $#BUFFER + $#POSTDISPLAY )) $_codec_suggestion_style,memo=codec")
    }
    _codec_forget_recalled() { _codec_recalled_line= }
    _codec_take_suggestion() {
      [[ -n $POSTDISPLAY ]] && (( CURSOR == $#BUFFER )) || return 1
      BUFFER+=$POSTDISPLAY
      CURSOR=$#BUFFER
      _codec_clear_suggestion
    }
    _codec_forward_char() { _codec_take_suggestion || zle _codec_orig_forward-char }
    _codec_end_of_line() { _codec_take_suggestion || zle _codec_orig_end-of-line }
    _codec_forward_word() {
      setopt localoptions extendedglob
      if [[ -n $POSTDISPLAY ]] && (( CURSOR == $#BUFFER )); then
        BUFFER+=${(M)POSTDISPLAY##[[:space:]]#[^[:space:]]##}
        CURSOR=$#BUFFER
      else
        zle _codec_orig_forward-word
      fi
    }
    _codec_accept_line() { _codec_clear_suggestion; zle _codec_orig_accept-line }
    _codec_setup_suggestions() {
      _codec_suggesting || return 0
      local widget
      for widget in forward-char end-of-line forward-word accept-line; do
        zle -A $widget _codec_orig_$widget
      done
      zle -N forward-char _codec_forward_char
      zle -N end-of-line _codec_end_of_line
      zle -N forward-word _codec_forward_word
      zle -N accept-line _codec_accept_line
    }

    # ↑ opens Codec's history menu and ⌃R its history search, starting from what's typed. Only where
    # those keys still do zsh's default; in a multi-line command ↑ still moves up a line.
    _codec_history_request() { _codec_osc "6973;history;$1;$(_codec_base64 "$BUFFER")" >/dev/tty }
    _codec_history_up() {
      if [[ $LBUFFER == *$'\n'* ]]; then
        zle .up-line-or-history
      else
        _codec_clear_suggestion
        _codec_history_request menu
      fi
    }
    _codec_history_search() { _codec_clear_suggestion; _codec_history_request search }
    _codec_setup_history_keys() {
      [[ $CODEC_HISTORY_KEYS == 1 ]] || return 0
      zle -N _codec_history_up
      zle -N _codec_history_search
      local map key bound
      for map in emacs viins; do
        for key in $'\e[A' $'\eOA'; do
          bound=$(bindkey -M $map $key)
          bound=${bound##* }
          [[ $bound == (up-line-or-history|up-line-or-search|up-line-or-beginning-search|up-history|undefined-key) ]] &&
            bindkey -M $map $key _codec_history_up
        done
        bound=$(bindkey -M $map '^R')
        bound=${bound##* }
        [[ $bound == (history-incremental-search-backward|history-incremental-pattern-search-backward) ]] &&
          bindkey -M $map '^R' _codec_history_search
      done
    }

    # --- Completion ---------------------------------------------------------------------
    # Friendlier Tab: any case, matches inside names (dev finds Development), one typo forgiven in
    # longer words, and a menu to pick from with the arrows. Styles you set yourself win.
    _codec_style() { [[ -n $(zstyle -L "$1" "$2" 2>/dev/null) ]] || zstyle "$@" }
    _codec_setup_completion() {
      [[ $CODEC_COMPLETION == 1 ]] || return 0
      if (( ! $+functions[compdef] )); then
        autoload -Uz compinit
        local dump=${XDG_CACHE_HOME:-$HOME/.cache}/codec/zcompdump-$ZSH_VERSION
        command mkdir -p ${dump:h} 2>/dev/null
        compinit -i -d $dump
      fi
      zmodload -i zsh/complist 2>/dev/null
      _codec_style ':completion:*' matcher-list 'm:{[:lower:][:upper:]}={[:upper:][:lower:]}' \
        'm:{[:lower:][:upper:]}={[:upper:][:lower:]} r:|[._-]=* r:|=*' \
        'm:{[:lower:][:upper:]}={[:upper:][:lower:]} l:|=* r:|=*'
      _codec_style ':completion:*' completer _complete _approximate
      _codec_style ':completion:*:approximate:*' max-errors 'reply=( $(( ($#PREFIX + $#SUFFIX) / 4 )) numeric )'
      _codec_style ':completion:*' menu select
      _codec_style ':completion:*' list-dirs-first true
      _codec_style ':completion:*' group-name ''
      _codec_style ':completion:*:descriptions' format '%F{8}%d%f'
      _codec_style ':completion:*:warnings' format '%F{8}No matches for %d%f'
      _codec_style ':completion:*' list-colors "${(s.:.)LS_COLORS:-di=34:ln=36:ex=32}" "ma=${CODEC_MENU_SELECTION:-7}"
      _codec_style ':completion:*' squeeze-slashes true
      setopt COMPLETE_IN_WORD AUTO_MENU
      unsetopt LIST_BEEP
    }

    # --- Listing files ------------------------------------------------------------------
    # ls runs eza, with icons and folders first, when it's installed. An ls alias or function of your
    # own wins, unless it only turns on color.
    _codec_setup_listing() {
      [[ $CODEC_EZA == 1 ]] && (( $+commands[eza] )) || return 0
      (( $+functions[ls] )) && return 0
      setopt localoptions extendedglob
      [[ -z ${aliases[ls]} || ${aliases[ls]} == (command |)ls( ##(-G|--color(=auto|=tty|)))# ]] || return 0
      alias ls='eza --icons=auto --group-directories-first'
    }

    # Install on the first prompt so these hooks wrap whatever .zshrc set up.
    _codec_install() {
      precmd_functions=(_codec_capture_status ${precmd_functions:#_codec_install} _codec_precmd)
      preexec_functions+=(_codec_preexec)
      chpwd_functions+=(_codec_env_chpwd)
      _codec_setup_editing
      _codec_setup_suggestions
      _codec_setup_history_keys
      _codec_setup_completion
      _codec_setup_listing
      [[ -n $HISTFILE ]] && _codec_osc "6973;histfile;$HISTFILE"
      _codec_precmd
    }
    precmd_functions+=(_codec_install)

    """#
}
