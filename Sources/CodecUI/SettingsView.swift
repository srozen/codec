import SwiftUI
import AppKit
import CodecCore

struct SettingsView: View {
    /// The running version, and a way to check for a newer one: nil in a development build.
    struct Updates {
        var version: String
        var checkNow: () -> Void
    }

    let preferences: Preferences
    let sounds: any SoundPlaying
    var history: HistoryStore?
    /// The answers about which virtual environments to activate, to forget them.
    var venvDecisions: VenvDecisions?
    /// The answers about projects' variables and commands, to change them.
    var projectTrust: ProjectTrust?
    /// Runs a command in a new terminal tab: nil where there's no app to open one.
    var runCommand: ((String) -> Void)?
    var updates: Updates?
    /// The script coding agents' hooks run, to install them: nil when it couldn't be installed.
    var agentHooks: AgentHooks?

    var body: some View {
        TabView {
            AppearanceSettings(prefs: preferences)
                .tabItem { Label("Appearance", systemImage: "paintpalette") }
            ShellSettings(prefs: preferences, history: history, venvDecisions: venvDecisions, projectTrust: projectTrust,
                          runCommand: runCommand, agentHooks: agentHooks)
                .tabItem { Label("Shell", systemImage: "terminal") }
            PromptSettings(prefs: preferences)
                .tabItem { Label("Prompt", systemImage: "chevron.right.square") }
            NotificationSettings(prefs: preferences, sounds: sounds)
                .tabItem { Label("Alerts", systemImage: "bell.badge") }
            UpdateSettings(prefs: preferences, updates: updates)
                .tabItem { Label("Updates", systemImage: "arrow.down.circle") }
        }
        // A bounded size: long tabs scroll inside the window instead of growing it off the screen.
        .frame(minWidth: 560, idealWidth: 620, maxWidth: 900, minHeight: 420, idealHeight: 620)
    }

    /// The Settings window: resizable, sized to fit the screen, with each tab scrolling on its own.
    @MainActor
    static func makeWindow(preferences: Preferences, sounds: any SoundPlaying, history: HistoryStore? = nil,
                           venvDecisions: VenvDecisions? = nil, projectTrust: ProjectTrust? = nil,
                           runCommand: ((String) -> Void)? = nil,
                           updates: Updates? = nil, agentHooks: AgentHooks? = nil) -> NSWindow {
        let controller = NSHostingController(rootView: SettingsView(preferences: preferences, sounds: sounds, history: history,
                                                                    venvDecisions: venvDecisions, projectTrust: projectTrust,
                                                                    runCommand: runCommand, updates: updates, agentHooks: agentHooks))
        controller.sizingOptions = [.minSize]
        let window = NSWindow(contentViewController: controller)
        window.title = "Settings"
        window.styleMask = [.titled, .closable, .resizable, .fullSizeContentView]
        window.toolbarStyle = .preference
        window.isReleasedWhenClosed = false
        let visible = NSScreen.main?.visibleFrame.height ?? 800
        window.setContentSize(NSSize(width: 620, height: min(640, visible - 80)))
        window.setFrameAutosaveName("CodecSettings")
        window.center()
        return window
    }
}

private struct AppearanceSettings: View {
    @ObservedObject var prefs: Preferences

    private let monospacedFonts: [String] = NSFontManager.shared
        .availableFontFamilies
        .filter { family in
            guard let font = NSFont(name: family, size: 12) else { return false }
            return font.isFixedPitch
        }

    var body: some View {
        Form {
            Section("Theme") {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 116), spacing: 12)], spacing: 12) {
                    ForEach(CodecTheme.all) { theme in
                        ThemeCard(theme: theme, selected: theme.id == prefs.themeID)
                            .onTapGesture { prefs.themeID = theme.id }
                    }
                }
                .padding(.vertical, 4)
                Text(prefs.theme.summary)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            Section("Text") {
                Picker("Font", selection: $prefs.fontName) {
                    Text("SF Mono").tag("")
                    Divider()
                    ForEach(monospacedFonts, id: \.self) { Text($0).tag($0) }
                }
                LabeledContent("Size") {
                    HStack {
                        Slider(value: $prefs.fontSize, in: 9...24, step: 1)
                        Text("\(Int(prefs.fontSize)) pt")
                            .monospacedDigit()
                            .frame(width: 44, alignment: .trailing)
                    }
                }
            }

            Section("Window") {
                Toggle("Blur behind window", isOn: $prefs.blur)
                LabeledContent("Opacity") {
                    Slider(value: $prefs.opacity, in: 0.5...1)
                }
                .disabled(!prefs.blur)
                Toggle("Dim inactive split panes", isOn: $prefs.dimInactivePanes)
                Toggle("CRT scanlines", isOn: $prefs.scanlines)
                Toggle("Reopen windows and tabs from last time", isOn: $prefs.restoreWindows)
                    .help("At launch, opens the windows, tabs and splits you had, each pane in its folder. Programs that were running don't come back.")
                Toggle("With what each pane showed, and its commands", isOn: $prefs.restorePaneContents)
                    .disabled(!prefs.restoreWindows)
                    .help("Keeps each pane's scrollback and the Commands sidebar when you quit, in ~/Library/Application Support/Codec, readable only by you.")
            }

            Section("Commands") {
                Toggle("Line between commands", isOn: $prefs.commandSeparators)
                    .help("Draws a line above each command's prompt in the terminal, and a bar in the margin beside a command that failed or is running. Needs shell integration (zsh).")
                Toggle("Shade every other command", isOn: $prefs.shadeAlternateCommands)
                    .help("Gives every other command, with its output, a slightly different background. Needs shell integration (zsh).")
            }

            Section("Status bar") {
                Toggle("Show CPU, memory and network meters", isOn: $prefs.showSystemStats)
            }
        }
        .formStyle(.grouped)
    }
}

private struct ThemeCard: View {
    let theme: CodecTheme
    let selected: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(theme.backgroundColor)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 0) {
                        Text("~/code ").foregroundStyle(Color(nsColor: theme.ansi[4]))
                        Text("main").foregroundStyle(Color(nsColor: theme.ansi[5]))
                    }
                    Text("$ make test").foregroundStyle(theme.foregroundColor)
                    HStack(spacing: 3) {
                        ForEach(1..<7) { i in
                            Circle()
                                .fill(Color(nsColor: theme.ansi[i]))
                                .frame(width: 7, height: 7)
                        }
                    }
                }
                .font(.system(size: 9, design: .monospaced))
                .padding(10)
            }
            .frame(height: 70)
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(selected ? theme.accentColor : Color.primary.opacity(0.12), lineWidth: selected ? 2.5 : 1)
            }
            Text(theme.name)
                .font(.callout.weight(selected ? .semibold : .regular))
        }
        .contentShape(Rectangle())
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }
}

private struct ShellSettings: View {
    @ObservedObject var prefs: Preferences
    var history: HistoryStore?
    var venvDecisions: VenvDecisions?
    var runCommand: ((String) -> Void)?
    var agentHooks: AgentHooks?
    @State private var confirmingClear = false
    /// Checked again whenever a window comes forward, so the offer to install goes once it's done.
    @State private var ezaInstalled = Eza.isInstalled()
    @StateObject private var venvs: VenvDecisionsModel
    @StateObject private var projects: ProjectDecisionsModel

    init(prefs: Preferences, history: HistoryStore?, venvDecisions: VenvDecisions?, projectTrust: ProjectTrust?, runCommand: ((String) -> Void)?,
         agentHooks: AgentHooks? = nil) {
        self.prefs = prefs
        self.agentHooks = agentHooks
        self.history = history
        self.venvDecisions = venvDecisions
        self.runCommand = runCommand
        _venvs = StateObject(wrappedValue: VenvDecisionsModel(decisions: venvDecisions))
        _projects = StateObject(wrappedValue: ProjectDecisionsModel(trust: projectTrust))
    }

    var body: some View {
        Form {
            Section {
                TextField("Shell", text: $prefs.shellPath, prompt: Text("Login shell (\(Preferences.loginShell))"))
                Toggle("Use Option as Meta key", isOn: $prefs.optionAsMeta)
            }
            Section {
                Toggle("Shell integration", isOn: $prefs.shellIntegration)
            } footer: {
                Text("Lets Codec track commands in zsh: exit status and duration in the status bar, ⌘↑ / ⌘↓ to jump between commands, and notifications when long commands finish. Your own startup files load unchanged. Applies to new panes.")
                    .foregroundStyle(.secondary)
            }
            Section {
                Toggle("Suggest commands from history as you type", isOn: $prefs.suggestCommands)
                Toggle("↑ opens the history menu, ⌃R searches history", isOn: $prefs.historyKeys)
                Toggle("Friendlier Tab completion", isOn: $prefs.friendlyCompletion)
                Toggle("Show how long commands usually take", isOn: $prefs.showUsualDuration)
                    .help("While a command you've run before is running, shows how far along it likely is, from how long it took the last few times; once it's done, how it compared.")
            } header: {
                Text("Command line")
            } footer: {
                Text("Suggestions appear dimmed after the cursor: → or End takes them, ⌥→ one word. Friendlier completion ignores case, matches inside names (“dev” finds “Development”), forgives a typo in longer words and lets you pick with the arrows. Settings from your .zshrc win. Applies to new panes; zsh only.")
                    .foregroundStyle(.secondary)
            }
            Section {
                Toggle("Fold long output when the next command runs", isOn: $prefs.foldLongOutput)
                if prefs.foldLongOutput {
                    Stepper(value: $prefs.foldLongOutputLines, in: Preferences.foldLongOutputLineCounts, step: 50) {
                        LabeledContent("Longer than") {
                            HStack(spacing: 6) {
                                TextField("Lines", value: $prefs.foldLongOutputLines, format: .number)
                                    .labelsHidden()
                                    .multilineTextAlignment(.trailing)
                                    .frame(width: 64)
                                Text("lines")
                            }
                        }
                    }
                }
            } header: {
                Text("Command output")
            } footer: {
                Text("A folded command shows one row in place of its output: how many lines, how long it took, how it ended and its last line. Click the row to unfold it, or fold any command yourself with the Fold button at the right of its command line, or with ⌥⌘[ and ⌥⌘]. Output folds once the command after it is done and the shell is back at its prompt. zsh only.")
                    .foregroundStyle(.secondary)
            }
            Section {
                Toggle("Color files by type", isOn: $prefs.colorFileListings)
                Toggle("Use eza for ls, with icons", isOn: $prefs.ezaForLs)
                if !ezaInstalled { installEza }
            } header: {
                Text("Listing files")
            } footer: {
                Text("Colors ls, eza and Tab completion in the theme’s palette, as files are in the file tree, unless your .zshrc sets its own. With eza, ls shows an icon by each name and folders first. Icons show in any font. Applies to new panes; eza in zsh only.")
                    .foregroundStyle(.secondary)
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
                ezaInstalled = Eza.isInstalled()
            }
            Section {
                Toggle("Use projects’ own settings (.codec/config.yml)", isOn: $prefs.projectSettings)
                ProjectDecisionsList(model: projects)
                    .onAppear { projects.reload() }
            } header: {
                Text("Project settings")
            } footer: {
                Text("A repository can have its own theme, prompt segments and tab title, which apply while you’re in it, and environment variables and startup commands, which Codec asks about first: Always, This Time, or Never. If they change after you allowed them, it asks again. ~/.codec/config.yml has your own defaults for every repository. Variables, prompts and startup commands need zsh.")
                    .foregroundStyle(.secondary)
            }
            Section {
                Toggle("Activate a project’s Python environment (.venv)", isOn: $prefs.activateVenvs)
                if venvDecisions != nil {
                    VenvDecisionsList(model: venvs)
                        .onAppear { venvs.reload() }
                }
            } header: {
                Text("Project environments")
            } footer: {
                Text("When you go into a folder with a .venv, or below one, Codec asks whether to activate it: Always, This Time, or Never. Your answers are listed above, to change or forget; one about a project that can’t be found is flagged, in case it moved or its disk isn’t connected. Once allowed, Codec activates it on the way in and deactivates it on the way out. One you activate yourself, or that mise activates, is left alone. The status bar counts the environment (a conda one too) and the tool versions mise, pyenv, nvm, asdf and the like picked; click it for the list, with where each comes from. Applies to new panes; zsh only.")
                    .foregroundStyle(.secondary)
            }
            Section {
                Toggle("Offer to explain failed commands", isOn: $prefs.explainFailures)
            } header: {
                Text("Apple Intelligence")
            } footer: {
                Text("Adds Explain to a failed command’s output in the Commands sidebar. The command, its folder, its exit status and the end of its output go to Apple’s on-device model; nothing leaves your Mac.")
                    .foregroundStyle(.secondary)
            }
            Section {
                Toggle("Show what coding agents are doing", isOn: $prefs.showAgentStatus)
                if prefs.showAgentStatus {
                    if let agentHooks {
                        AgentHooksRow(hooks: agentHooks, agent: .claude, name: "Claude Code")
                        AgentHooksRow(hooks: agentHooks, agent: .codex, name: "Codex",
                                      afterInstalling: "Codex runs them once you trust them: type /hooks in Codex.")
                    }
                    TextField("Also count as agents", text: $prefs.otherAgents, prompt: Text("devin, kiro"))
                        .help("Programs Codec doesn’t know as coding agents, by name, separated by commas")
                }
            } header: {
                Text("Coding agents")
            } footer: {
                Text("A tab running Claude Code, Codex, Aider or another coding agent shows what it’s doing: working, waiting for you (with how long it’s waited), or finished. When one waits for you, or finishes a turn longer than 10 seconds, in a pane you aren’t looking at, Codec alerts you as it does for a bell. Claude Code and Codex report exactly what they’re doing once their hooks are installed: Codec adds its own entries to ~/.claude/settings.json or ~/.codex/hooks.json, keeps yours, and leaves a copy of the file as it was beside it. Other agents (Gemini, Aider, opencode, Goose and more, and any you name above) are guessed from their output, shown in grey, and never alert. Applies to new panes.")
                    .foregroundStyle(.secondary)
            }
            Section {
                Toggle("Remember commands I run", isOn: $prefs.recordHistory)
                if let history {
                    Button("Clear History…", role: .destructive) { confirmingClear = true }
                        .confirmationDialog("Clear Codec’s command history?", isPresented: $confirmingClear) {
                            Button("Clear History", role: .destructive) { history.clear() }
                        } message: {
                            Text("Codec forgets every command recorded so far, and hides the older ones from your shell’s history file. The file itself isn’t changed.")
                        }
                }
            } header: {
                Text("History")
            } footer: {
                Text("Codec keeps where each command ran, how long it took and whether it failed, alongside your shell’s own history. Commands typed with a leading space aren’t kept. Search it with ⌘Y.")
                    .foregroundStyle(.secondary)
            }
            Section {
                LabeledContent("Speed") {
                    HStack {
                        Slider(value: $prefs.scrollSpeed, in: Preferences.scrollSpeeds, step: 0.5)
                        Text(prefs.scrollSpeed.formatted(.number.precision(.fractionLength(0...1))) + "×")
                            .monospacedDigit()
                            .frame(width: 44, alignment: .trailing)
                    }
                }
            } header: {
                Text("Scrolling")
            } footer: {
                Text("How far the trackpad and the mouse wheel scroll: at 1× the scrollback follows your fingers and moves a line for each notch of the wheel. Also applies in full-screen programs such as vim and less.")
                    .foregroundStyle(.secondary)
            }
            Section {
                Toggle("Copy text as soon as it’s selected", isOn: $prefs.copyOnSelect)
            } header: {
                Text("Selection")
            } footer: {
                Text("Double-click selects a whole word, path, URL or address; triple-click selects a line. Hold ⌥ while dragging to select a rectangle. Right-click a command’s output to copy or select all of it.")
                    .foregroundStyle(.secondary)
            }
            Section("When the shell exits") {
                Picker("When the shell exits", selection: $prefs.exitBehavior) {
                    ForEach(ExitBehavior.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
            }
        }
        .formStyle(.grouped)
    }

    /// With Homebrew, installing runs in a new tab, where you can watch it (and answer it), and turns
    /// eza on for the panes after it. Without, eza's own instructions.
    @ViewBuilder private var installEza: some View {
        LabeledContent {
            if let command = Eza.installCommand(), let runCommand {
                Button("Install with Homebrew") {
                    prefs.ezaForLs = true
                    runCommand(command)
                }
                .help("Runs \(command) in a new tab")
            } else {
                Link("How to Install eza…", destination: Eza.instructions)
            }
        } label: {
            Text("eza isn’t installed").foregroundStyle(.secondary)
        }
    }
}

private struct NotificationSettings: View {
    @ObservedObject var prefs: Preferences
    let sounds: any SoundPlaying

    var body: some View {
        Form {
            Section("Bell") {
                Picker("In the focused pane", selection: $prefs.bell) {
                    ForEach(BellBehavior.allCases) { Text($0.label).tag($0) }
                }
            }
            Section {
                Toggle("Notify me from background panes", isOn: $prefs.notifyInBackground)
            } footer: {
                Text("A bell in a pane you’re not looking at, or a command that ran for more than \(Int(prefs.longCommandThreshold)) seconds finishing there, posts a notification and marks its tab.")
                    .foregroundStyle(.secondary)
            }
            Section("Codec sounds") {
                Toggle("Play codec sounds", isOn: $prefs.codecSounds)
                Toggle("Also when opening and closing panes", isOn: $prefs.paneSounds)
                    .disabled(!prefs.codecSounds)
                LabeledContent("Volume") {
                    Slider(value: $prefs.soundVolume, in: 0...1)
                }
                .disabled(!prefs.codecSounds)
                HStack {
                    Spacer()
                    Button("Call") { sounds.play(.call) }
                    Button("Lock-on") { sounds.play(.lock) }
                    Button("Close") { sounds.play(.exit) }
                }
                .disabled(!prefs.codecSounds)
            }
        }
        .formStyle(.grouped)
    }
}

private struct UpdateSettings: View {
    @ObservedObject var prefs: Preferences
    let updates: SettingsView.Updates?

    var body: some View {
        Form {
            Section {
                LabeledContent("Version", value: updates?.version ?? "Development build")
                Toggle("Check for updates automatically", isOn: $prefs.checkForUpdates)
                if let updates {
                    HStack {
                        Spacer()
                        Button("Check Now") { updates.checkNow() }
                    }
                }
            } footer: {
                Text("Once a day, Codec looks for its latest release on codec.srozen.com and posts a notification when there’s a newer one. Nothing about you, your Mac or what you run is sent. If you installed Codec with Homebrew, Homebrew upgrades it.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

/// Whether an agent runs Codec's hook script, with the button that changes it.
private struct AgentHooksRow: View {
    let hooks: AgentHooks
    let agent: AgentHooks.Agent
    let name: String
    /// What else it takes once they're installed, if anything.
    var afterInstalling: String?
    private var settings: URL { agent.settings }
    @State private var state: AgentHooks.State = .notInstalled
    @State private var failure: String?

    var body: some View {
        LabeledContent {
            switch state {
            case .installed:
                Button("Remove Hooks") { perform(hooks.remove) }
            case .outdated:
                Button("Update Hooks") { perform { try hooks.install(settings: $0, for: agent, fileManager: $1) } }
            case .notInstalled:
                Button("Install Hooks") { perform { try hooks.install(settings: $0, for: agent, fileManager: $1) } }
            case .unreadable:
                Button("Show Settings File") { NSWorkspace.shared.activateFileViewerSelecting([settings]) }
            }
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                Text(failure ?? description)
                    .font(.caption)
                    .foregroundStyle(failure == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.red))
            }
        }
        .onAppear { state = hooks.state(settings: settings, for: agent) }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            state = hooks.state(settings: settings, for: agent)
        }
    }

    private var description: String {
        switch state {
        case .installed: afterInstalling.map { "Reports what it’s doing to Codec. \($0)" } ?? "Reports what it’s doing to Codec"
        case .outdated: "Its hooks are from an older Codec"
        case .notInstalled: "Doesn’t report to Codec yet: shown from its output"
        case .unreadable: "~/\(agent.file) isn’t JSON Codec can read, so it’s left alone"
        }
    }

    private func perform(_ change: (URL, FileManager) throws -> Void) {
        do {
            try change(settings, .default)
            failure = nil
        } catch {
            failure = error.localizedDescription
        }
        state = hooks.state(settings: settings, for: agent)
    }
}
