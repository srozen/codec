import AppKit
import Combine
import SwiftTerm
import SwiftUI
import CodecCore

/// What a pane needs from the window that holds it.
@MainActor
protocol PaneHost: AnyObject {
    /// Whether the user is looking at this pane: app active, window key, tab selected, pane focused.
    func isInFront(_ pane: Pane) -> Bool
    /// Splits `pane` along `axis`, the new pane after it (right or below) or before it (left or above).
    func split(_ pane: Pane, axis: SplitAxis, before: Bool)
    /// The user asked to close the pane; the host may confirm first.
    func requestClose(_ pane: Pane)
    /// The pane's shell is gone and the pane should be removed now.
    func paneDidFinish(_ pane: Pane)
    /// The shell asked for the history (↑ or ⌃R at the prompt), starting from what's typed.
    func showHistory(for pane: Pane, request: IntegrationEvent.HistoryRequest, typed: String)
    /// Explain Failure, from the terminal's context menu: show the command in the Commands sidebar and explain it.
    func explainFailure(of entry: TimelineEntry, in pane: Pane)
    /// ⌘-click on the name of a file in the terminal: show it in the editor, or a folder in Finder.
    func openFile(_ url: URL, from pane: Pane)
    /// Where `pane` is among the window's tabs, in words: "Tab 2 › left pane".
    func place(of pane: Pane) -> String?
    /// Brings `pane` to the front: its window, its tab, and the focus.
    func reveal(_ pane: Pane)
    /// What the window is called, for telling windows apart in a list.
    var windowTitle: String? { get }
    /// Find in All Panes, from the terminal's context menu: the Commands sidebar, searching every pane.
    func findInAllPanes(from pane: Pane)
    /// The project `pane` is in wants another theme than before, or none of its own any more.
    func projectThemeDidChange(_ pane: Pane)
}

/// One shell in one pane: owns the process, the terminal view and the pane's `Session`.
@MainActor
final class Pane: LocalProcessTerminalViewDelegate {
    /// Posted when a command finishes: it may have changed the files or the repository, which the
    /// editor's marks of changed lines follow.
    static let commandDidFinish = Notification.Name("CodecPaneCommandDidFinish")
    /// Posted when the user decided whether to activate a virtual environment, its path the object:
    /// every pane asking about it takes the answer.
    static let venvDecided = Notification.Name("CodecPaneVenvDecided")

    let session = Session()
    /// Every command run here, for the Commands sidebar.
    let timeline = PaneTimeline()
    let view: PaneView
    var terminal: CodecTerminalView { view.terminal }
    weak var host: (any PaneHost)?

    let environment: AppEnvironment
    var preferences: Preferences { environment.preferences }
    /// The project the shell is in and what its settings do here (see `PaneProject.swift`).
    var project = PaneProjectState()
    private var projectObserver: NSObjectProtocol?
    private let activity = ActivityCounter()
    private var timer: Timer?
    private var ticks = 0
    private(set) var fontSize: CGFloat
    /// The Settings font size `fontSize` was last derived from; ⌘+/⌘− zoom stays relative to it.
    private var baseFontSize: CGFloat
    private var oscObservation: TerminalOscObservation?
    private var promptRefresh: AnyCancellable?
    private(set) var isShutDown = false
    /// Where this pane's coding agents leave what their hooks report.
    let agentEvents: AgentEventFolder
    private var agentEventSource: DispatchSourceFileSystemObject?
    /// When the pane last printed, to guess what an agent without hooks is doing.
    private var lastOutput = Date.distantPast
    private var fileLinkMonitor: Any?
    private var fileLinkObservers: [NSObjectProtocol] = []
    private var venvObserver: NSObjectProtocol?
    /// Virtual environments the user put off deciding about here: not asked about again in this pane.
    private var venvsPutOff: Set<String> = []
    /// One to activate this time only, once the shell is back at its prompt.
    private var venvToActivateOnce: String?
    /// Where the pointer is, in window coordinates; tests put it where they like.
    lazy var pointerLocation: () -> NSPoint? = { [weak self] in self?.terminal.window?.mouseLocationOutsideOfEventStream }

    /// A pane with a shell in `directory`, showing first what it showed last time when there's `contents`.
    init(directory: String?, environment: AppEnvironment, restoring contents: SavedPaneContents? = nil) {
        self.environment = environment
        agentEvents = AgentEventFolder(url: environment.agentEventsFolder.appendingPathComponent(session.id.uuidString))
        fontSize = CGFloat(environment.preferences.fontSize)
        baseFontSize = fontSize
        view = PaneView(session: session, preferences: environment.preferences)
        view.onRestart = { [weak self] in self?.restart() }
        view.onDismiss = { [weak self] in
            guard let self else { return }
            self.host?.paneDidFinish(self)
        }
        view.onVenvDecision = { [weak self] venv, decision in self?.decide(venv, decision) }
        view.onProjectDecision = { [weak self] question, answer in self?.decide(question, answer) }
        projectObserver = NotificationCenter.default.addObserver(forName: Self.projectDecided, object: nil, queue: .main) { [weak self] note in
            let root = note.object as? String
            MainActor.assumeIsolated {
                guard let self, let root, self.project.current?.root == root else { return }
                self.refreshProject()
            }
        }
        venvObserver = NotificationCenter.default.addObserver(forName: Self.venvDecided, object: nil, queue: .main) { [weak self] note in
            let path = note.object as? String
            MainActor.assumeIsolated {
                guard let self, let path else { return }
                let project = (path as NSString).deletingLastPathComponent
                let asking = self.session.pendingVenv?.path == path
                guard asking || self.session.directory == project || self.session.directory.hasPrefix(project + "/") else { return }
                // The shell looks again at the prompt: now, if it's waiting at one, or after the running command.
                if asking { self.session.pendingVenv = nil }
                self.refreshPrompt()
            }
        }

        terminal.processDelegate = self
        terminal.bellStyle = .sound
        terminal.onBell = { [weak self] in self?.handleBell() }
        terminal.contextMenuProvider = { [weak self] event in self?.contextMenu(at: event.locationInWindow) }
        terminal.shouldOwnPress = { [weak self] event in
            guard let self else { return false }
            return self.pressFold(event) || self.pressFile(event) || self.pressBranch(event)
                || self.beginCommandLineGesture(event)
        }
        terminal.onOwnedDrag = { [weak self] event in self?.continueCommandLineGesture(event) }
        terminal.onOwnedRelease = { [weak self] _ in
            guard let self else { return }
            if let fold = self.pressedFold {
                self.pressedFold = nil
                if let entry = self.timeline.value.entry(id: fold), !self.unfold(entry) { NSSound.beep() }
            } else if let file = self.pressedFile {
                self.pressedFile = nil
                self.view.fileLink.isPressed = false
                self.host?.openFile(file, from: self)
            } else if self.pressedBranch {
                self.pressedBranch = false
            } else {
                self.endCommandLineGesture()
            }
        }
        terminal.addSubview(branchHotspot)
        terminal.onDropFiles = { [weak self] urls in self?.insertPaths(urls) }
        // SwiftTerm doesn't let a subclass see ⌘ go down or the pointer move; a monitor can. While ⌘
        // is held, SwiftTerm has the window report every move. Letting go of ⌘ counts in any window, so
        // the line never outlasts it.
        fileLinkMonitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .mouseMoved]) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, event.window === self.terminal.window || !event.modifierFlags.contains(.command) else { return }
                self.refreshFileLink(modifiers: event.modifierFlags)
            }
            return event
        }
        // ⌘ can be let go where Codec doesn't hear it: in Finder after ⌘-clicking a folder, or after ⌘⇥.
        fileLinkObservers = [NSApplication.didResignActiveNotification, NSWindow.didResignKeyNotification].map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let sender = (note.object as AnyObject?).map(ObjectIdentifier.init)
                MainActor.assumeIsolated {
                    guard let self, name == NSApplication.didResignActiveNotification
                        || sender == self.terminal.window.map(ObjectIdentifier.init) else { return }
                    self.hideFileLink(pointer: nil)
                }
            }
        }
        view.onScroll = { [weak self] in
            guard let self else { return }
            self.refreshCommandSeparators()
            if self.openableNames != nil { self.refreshFileLink(modifiers: self.fileLinkModifiers, rescan: true) }
        }
        view.onLayout = { [weak self] in self?.refreshCommandSeparators() }
        view.onPointerMoved = { [weak self] in self?.refreshFolds() }
        view.folds.onButtonClick = { [weak self] in self?.foldAtButton() }
        view.finder.beforeSearch = { [weak self] expression in self?.unfoldOutput(matching: expression) }
        terminal.onRelease = { [weak self] clicks, dragged, point in
            self?.terminalGestureEnded(clicks: clicks, dragged: dragged, at: point)
        }
        terminal.onCopy = { [weak self] in self?.copyCommandLineSelection() ?? false }
        terminal.canCopy = { [weak self] in self?.hasCommandLineSelection ?? false }
        terminal.onCut = { [weak self] in self?.cutCommandLineSelection() }
        terminal.canCut = { [weak self] in self?.hasCommandLineSelection ?? false }
        let counter = activity
        terminal.setProcessOutputHandler { counter.tick() }
        let terminalOnAnyQueue = terminal
        oscObservation = terminal.observeOscEvents { [weak self] event in
            let payload = String(decoding: event.payload, as: UTF8.self)
            switch event.code {
            case 133 where payload == "B":
                // The prompt ends here; what follows on this row is the command line. Events arrive after
                // the parser has moved on, and a command typed ahead may be on screen already: the screen
                // only says where this prompt is if the cursor is still where the mark left it.
                let column = event.cursor.col
                let screen = terminalOnAnyQueue.terminalContentSnapshot(region: .history(maximumScrollbackRows: 0))
                    .flatMap { snapshot in
                        snapshot.cursorRow == snapshot.liveTopRow + event.cursor.row && snapshot.cursorColumn == column
                            ? Pane.screenRows(snapshot) : nil
                    }
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self?.promptEndColumn = column
                        self?.promptWasDrawn(on: screen)
                    }
                }
            case 133 where payload == "C":
                // Output is about to start. Capture the screen right away, while the command line is
                // surely still on it; the block is worked out once zsh reports which command it was.
                let rows = terminalOnAnyQueue.terminalContentSnapshot(region: .history(maximumScrollbackRows: 500))
                    .map(Pane.screenRows)
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.pendingCommandScreen = rows }
                }
            case IntegrationEvent.oscCode:
                guard let parsed = IntegrationEvent(payload: payload) else { return }
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.handle(parsed) }
                }
            default:
                return
            }
        }

        // A prompt waiting for a command shows a new prompt style straight away, not after the next command.
        promptRefresh = environment.promptWritten.sink { [weak self] in
            MainActor.assumeIsolated {
                // This pane may have a prompt of its own, made from the one in Settings.
                self?.refreshProject(redraw: false)
                self?.refreshPrompt()
            }
        }
        session.directory = directory ?? NSHomeDirectory()
        // Before the shell starts, so its first prompt is the project's already.
        refreshProject(redraw: false)
        applyPreferences()
        if let contents { restore(contents) }
        environment.panes.add(self)
        watchAgentEvents()
        start()
    }

    // MARK: - Keeping what it showed

    /// What the pane shows (its scrollback, up to the prompt it's at) and the commands it ran, to show
    /// them again later. Nil when there's nothing.
    func savedContents(at date: Date = Date()) -> SavedPaneContents? {
        var transcript = ""
        var firstRow = 0
        // A full-screen program has the screen: its scrollback isn't what's showing.
        if terminal.terminalInputStateSnapshot()?.isAlternateBuffer == false,
           let snapshot = terminal.terminalContentSnapshot(region: .history(maximumScrollbackRows: CodecTerminalView.scrollback)) {
            let end = newestBlockEnd ?? snapshot.cursorRow + 1
            var rows = snapshot.rows.filter { $0.absoluteRow < end }
            // Blank rows at the end go, but not the row standing in for a folded command's output.
            let lastFold = timeline.entries.compactMap { $0.fold != nil ? $0.block?.output : nil }.max() ?? -1
            while let last = rows.last, last.absoluteRow > lastFold,
                  last.text.trimmingCharacters(in: .whitespaces).isEmpty { rows.removeLast() }
            firstRow = rows.first?.absoluteRow ?? end
            transcript = TerminalTranscript.text(of: rows)
        }
        guard !transcript.isEmpty || !timeline.entries.isEmpty else { return nil }
        return SavedPaneContents(transcript: transcript, timeline: timeline.value.rebased(firstRow: firstRow),
                                 listStart: timeline.listStart, saved: date)
    }

    /// Shows what the pane showed last time, with a line to tell it from what comes next, and takes up
    /// its commands. Their rows are found again from the text once the terminal has its real width.
    private func restore(_ contents: SavedPaneContents) {
        if !contents.transcript.isEmpty {
            terminal.feed(text: contents.transcript)
            let when = contents.saved.formatted(date: .abbreviated, time: .shortened)
            // A blank line before the shell's first prompt. It also takes the hit when the terminal is
            // rewrapped for its real width just after the prompt, which can pull the prompt up a row.
            terminal.feed(text: "\u{1B}[2m── Restored · \(when) ──\u{1B}[0m\r\n\r\n")
        }
        timeline.restore(contents.timeline, listStart: contents.listStart)
        blocks.replace(with: contents.timeline.entries.compactMap(\.block))
        rowsMayHaveMoved = true
    }

    // MARK: - Process

    /// The environment the shell starts with.
    func shellEnvironment(shell: String) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        for key in ["TERM_SESSION_ID", "ITERM_SESSION_ID", "ITERM_PROFILE", "TMUX", "TMUX_PANE",
                    "__CFBundleIdentifier", "CODEC_ORIG_ZDOTDIR", "_CODEC_HOOKED", "CODEC_SHELL_INTEGRATION",
                    "CODEC_AGENT_EVENTS", "CODEC_PROJECT_FILE"] {
            env.removeValue(forKey: key)
        }
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["TERM_PROGRAM"] = "Codec"
        env["TERM_PROGRAM_VERSION"] = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        env["CODEC_PANE_ID"] = session.id.uuidString
        // Coding agents' hooks leave what they report here, whatever the shell.
        if preferences.showAgentStatus { env["CODEC_AGENT_EVENTS"] = agentEvents.url.path }
        env["CODEC_PROJECT_FILE"] = projectFile.path
        if env["LANG"] == nil { env["LANG"] = "en_US.UTF-8" }
        env["CODEC_SELECTION_STYLE"] = "bg=" + theme.selection.hexString
        env["CODEC_SUGGESTIONS"] = preferences.suggestCommands ? "1" : "0"
        env["CODEC_HISTORY_KEYS"] = preferences.historyKeys ? "1" : "0"
        env["CODEC_COMPLETION"] = preferences.friendlyCompletion ? "1" : "0"
        env["CODEC_VENV"] = preferences.activateVenvs ? "1" : "0"
        // Suggestions in the theme's muted color; the completion menu's pick in its selection color.
        env["CODEC_SUGGESTION_STYLE"] = "fg=" + (theme.background.blended(withFraction: 0.45, of: theme.foreground) ?? theme.foreground).hexString
        env["CODEC_MENU_SELECTION"] = theme.selection.sgrBackground
        env["CODEC_EZA"] = preferences.ezaForLs ? "1" : "0"
        if preferences.colorFileListings {
            env = FileListingColors.environment(env, accent: theme.accent.sgrForeground)
        }
        if preferences.shellIntegration, let integration = environment.shellIntegration {
            env = integration.environment(env, forShell: shell)
        }
        return env
    }

    private func start() {
        let shell = preferences.resolvedShell()
        let name = (shell as NSString).lastPathComponent
        session.processName = name
        session.exitStatus = nil
        session.running = nil
        timeline.abandonRunning()
        terminal.startProcess(
            executable: shell,
            args: [],
            environment: shellEnvironment(shell: shell).map { "\($0.key)=\($0.value)" },
            execName: "-" + name,
            currentDirectory: session.directory.isEmpty ? NSHomeDirectory() : session.directory)
        refreshGitBranch()
        startTimer()
    }

    func restart() {
        guard !isShutDown else { return }
        if session.exitStatus == nil {
            // Still running: ending the shell brings us back here through processTerminated.
            terminal.terminate()
            return
        }
        view.setExitBannerVisible(false)
        terminal.feed(text: "\r\n")
        start()
        view.window?.makeFirstResponder(terminal)
    }

    /// Ends the shell for good: the pane is going away.
    func shutDown() {
        guard !isShutDown else { return }
        isShutDown = true
        timer?.invalidate()
        oscObservation?.cancel()
        promptRefresh?.cancel()
        branchPopover?.close()
        if let fileLinkMonitor { NSEvent.removeMonitor(fileLinkMonitor) }
        fileLinkMonitor = nil
        fileLinkObservers.forEach(NotificationCenter.default.removeObserver)
        fileLinkObservers = []
        if let venvObserver { NotificationCenter.default.removeObserver(venvObserver) }
        venvObserver = nil
        if let projectObserver { NotificationCenter.default.removeObserver(projectObserver) }
        projectObserver = nil
        removeProjectFiles()
        agentEventSource?.cancel()
        agentEventSource = nil
        agentEvents.remove()
        if terminal.process.running { terminal.terminate() }
        environment.notifier.clear(id: session.id.uuidString)
        session.listeningPorts = []
        environment.panes.remove(self)
    }

    /// What closing this pane would terminate: the program in the foreground and any background jobs.
    var runningPrograms: [String] {
        guard session.exitStatus == nil, terminal.process.running else { return [] }
        let shell = terminal.process.shellPid
        return RunningPrograms.names(shell: shell, foreground: ProcessInspector.foregroundProcess(ptyFD: terminal.process.childfd),
                                     children: ProcessInspector.children(of: shell), name: ProcessInspector.name(of:))
    }

    /// Closing this pane would end something besides the shell.
    var hasRunningJob: Bool { !runningPrograms.isEmpty }

    /// What closing some panes would terminate, for asking first.
    struct Running {
        /// Each program once, as the shells have them.
        var programs: [String] = []
        /// The ports they, or what they started, are listening on.
        var ports: [ListeningPort] = []

        /// How many programs `list` names.
        var count: Int { RunningPrograms.programs(programs, listening: ports).count }
        /// "“npm” and “node” (listening on :3000)".
        var list: String { RunningPrograms.list(programs, listening: ports) }
    }

    // MARK: - Polling

    private func startTimer() {
        timer?.invalidate()
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        timer.tolerance = 0.05
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func tick() {
        let printed = activity.drain() > 0
        if printed { lastOutput = Date() }
        if printed, !session.unseenOutput, host?.isInFront(self) == false {
            session.unseenOutput = true
        }
        if printed { view.finder.contentChanged() }
        if printed { refreshCommandSeparators() }
        if printed, openableNames != nil { refreshFileLink(modifiers: fileLinkModifiers, rescan: true) }
        if printed { printedSincePortScan = true }
        if !printed { foldLongOutputIfDue() }
        ticks += 1
        if ticks % 4 == 0 {
            pollProcess()
            pollPorts()
            guessAgentActivity()
        }
        if session.running != nil, timeline.running?.fullScreen == false,
           terminal.terminalInputStateSnapshot()?.isAlternateBuffer == true {
            timeline.markRunningFullScreen()
        }
        updateBranchHotspot()
    }

    private func pollProcess() {
        guard terminal.process.running else { return }
        if let foreground = ProcessInspector.foregroundProcess(ptyFD: terminal.process.childfd),
           let name = ProcessInspector.name(of: foreground), name != session.processName {
            session.processName = name
        }
        // Without integration, follow the shell's working directory by asking the kernel.
        if !session.integrated,
           let directory = ProcessInspector.workingDirectory(of: terminal.process.shellPid),
           directory != session.directory {
            session.directory = directory
            refreshGitBranch()
            refreshProject()
        }
    }

    private func refreshGitBranch() {
        let branch = GitInfo.branch(at: URL(fileURLWithPath: session.directory))
        if branch != session.gitBranch { session.gitBranch = branch }
    }

    // MARK: - Listening ports

    /// How often to look at what the pane's programs listen on, in seconds.
    static let portScanInterval = 3
    /// How long after a port shows up its program's output is read for the address it serves at:
    /// programs say so as they start, and what they print later (requests, mostly) isn't that.
    static let portAddressWindow: TimeInterval = 20

    private var secondsSincePortScan = 0
    private var printedSincePortScan = false
    /// When each port was first seen.
    private var portsFirstSeen: [Int: Date] = [:]
    /// Opens an address in the browser; tests look at what would open instead.
    lazy var openURL: (URL) -> Void = { NSWorkspace.shared.open($0) }

    /// Every pane there is, this one included.
    var panes: PaneDirectory { environment.panes }

    /// Every second: looks at the ports every few seconds, and within a second of something being
    /// printed, which is when a server says it's ready. Costs one call to the kernel while the shell
    /// has started nothing.
    private func pollPorts() {
        secondsSincePortScan += 1
        guard secondsSincePortScan >= Self.portScanInterval || printedSincePortScan else { return }
        refreshListeningPorts()
    }

    /// Asks the kernel which TCP ports the programs under the shell listen on, and reads what was
    /// printed lately for the address of those that are new.
    func refreshListeningPorts(at date: Date = Date()) {
        secondsSincePortScan = 0
        printedSincePortScan = false
        guard !isShutDown, session.exitStatus == nil, terminal.process.running else { return setListeningPorts([]) }
        let scanned = ListeningPorts.scan(shell: terminal.process.shellPid,
                                          foregroundGroup: ProcessInspector.foregroundProcess(ptyFD: terminal.process.childfd))
        var ports = ListeningPorts.merging(scanned, keepingAddressesOf: session.listeningPorts)
        portsFirstSeen = portsFirstSeen.filter { seen in ports.contains { $0.port == seen.key } }
        for port in ports where portsFirstSeen[port.port] == nil { portsFirstSeen[port.port] = date }
        let unannounced = ports.indices.filter { index in
            ports[index].address == nil
                && date.timeIntervalSince(portsFirstSeen[ports[index].port] ?? date) < Self.portAddressWindow
        }
        if !unannounced.isEmpty, let printed = recentOutput() {
            for index in unannounced { ports[index].address = ListeningPorts.address(for: ports[index].port, in: printed) }
        }
        setListeningPorts(ports)
    }

    private func setListeningPorts(_ ports: [ListeningPort]) {
        if ports.isEmpty { portsFirstSeen = [:] }
        guard ports != session.listeningPorts else { return }
        session.listeningPorts = ports
        environment.panes.portsDidChange()
    }

    /// The last lines printed, up to the cursor: the running command's, when it printed fewer than `rows`.
    private func recentOutput(rows: Int = 300) -> String? {
        guard terminal.terminalInputStateSnapshot()?.isAlternateBuffer == false,
              let live = terminal.terminalContentSnapshot(region: .history(maximumScrollbackRows: 0)) else { return nil }
        let end = live.cursorRow + 1
        let start = max(timeline.running?.block?.output ?? 0, end - rows, 0)
        return lines(of: start..<end).lines.joined(separator: "\n")
    }

    /// Opens what a port serves in the browser.
    func open(_ port: ListeningPort) {
        openURL(port.url)
    }

    /// Calls the process listening on `port` by a name of the user's ("Storefront"), wherever its
    /// ports show, for as long as it runs. A blank name, or none, goes back to its program's.
    func name(_ port: ListeningPort, as name: String?) {
        setListeningPorts(ListeningPorts.naming(port, name, in: session.listeningPorts))
    }

    /// What to tell about the port a failed command found taken, and the pane to go to for it.
    struct PortConflictStatus {
        /// "Port 3000 is in use by “node” in Tab 2 › left pane".
        var text: String
        /// The pane holding the port, while it still does; nil when it's this one, too.
        var holder: Pane?
    }

    /// Whether a command that found a port taken would still find it so, and where its holder is now.
    func portConflictStatus(of entry: TimelineEntry) -> PortConflictStatus? {
        guard var conflict = entry.portConflict else { return nil }
        guard let holder = environment.panes.pane(id: conflict.pane),
              let held = holder.session.listeningPorts.first(where: { $0.port == conflict.port }) else {
            return PortConflictStatus(text: conflict.sentence(stillHeld: false))
        }
        // By the name its process goes by now, if it was given one.
        conflict.program = held.displayName
        if holder === self { return PortConflictStatus(text: conflict.sentence(place: "this pane")) }
        let elsewhere = holder.host !== host
        let place = holder.host?.place(of: holder).map { elsewhere ? "another window, \($0)" : $0 }
        return PortConflictStatus(text: conflict.sentence(place: place ?? (elsewhere ? "another window" : "another pane")),
                                  holder: holder)
    }

    /// A command failed: if what it printed says a port was taken, finds the pane whose program has it.
    private func recordPortConflict(of id: Int, output: String) {
        guard let entry = timeline.value.entry(id: id), case .failed(let code) = entry.status, code > 0,
              let port = PortConflict.port(inOutput: output, command: entry.command),
              let holder = environment.panes.holder(of: port) else { return }
        timeline.setPortConflict(PortConflict(port: port, program: holder.port.program, pane: holder.pane.session.id.uuidString),
                                 of: id)
    }

    // MARK: - Shell integration

    func handle(_ event: IntegrationEvent) {
        switch event {
        case .clipboard(let text):
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            return
        case .commandText(let text):
            runningCommandText = text
            timeline.updateRunningCommand(text)
            // The whole command, which may be more than its first line.
            let usual = usualDuration(of: text)
            if session.running != nil, session.running?.usual != usual { session.running?.usual = usual }
            timeline.setRunningUsualDuration(usual)
            return
        case .historyFile(let path):
            environment.history.useShellFile(URL(fileURLWithPath: path))
            return
        case .historyRequest(let request, let typed):
            host?.showHistory(for: self, request: request, typed: typed)
            return
        case .toolchain:
            session.apply(event)
            if let pending = session.pendingVenv, venvsPutOff.contains(pending.path) { session.pendingVenv = nil }
            return
        case .commandStarted:
            runningCommandText = nil
            runningDirectory = session.directory
            promptIsDrawn = false
            waitingPromptRow = nil
            // A server takes a moment to start listening: look a couple of seconds from now.
            secondsSincePortScan = Self.portScanInterval - 2
        default:
            break
        }
        let command = session.running?.command ?? ""
        let started = session.running?.started
        session.apply(event)
        // Answered while a command ran: the prompt is back.
        if case .prompt = event {
            if venvToActivateOnce != nil { activateVenvOnceIfAtPrompt() }
            // Its settings may have been edited since the last prompt.
            refreshProject()
        }
        if case .commandStarted(let started) = event {
            var block: CommandBlocks.Block?
            if let screen = pendingCommandScreen {
                pendingCommandScreen = nil
                block = CommandBlocks.locate(command: started, in: screen.rows, cursorRow: screen.cursorRow,
                                             promptLines: session.promptLines)
            }
            if let block {
                // The new command isn't listed yet: the ones before it are above its prompt.
                relocateBlocksIfNeeded(above: block.prompt)
                captureFinishedOutput(end: block.prompt)
                // Rows only grow; going back means the scrollback was cleared under the older commands.
                if let last = blocks.blocks.last, block.prompt <= last.prompt { timeline.forgetBlocks() }
                blocks.record(block)
            }
            // The command before this one is done being looked at: its output folds if it's long.
            if preferences.foldLongOutput, let previous = timeline.entries.last, !previous.isRunning {
                outputsToFold.append(previous.id)
            }
            let usual = usualDuration(of: started)
            session.running?.usual = usual
            timeline.begin(command: started, directory: session.directory, started: session.running?.started ?? Date(),
                           block: block, usualDuration: usual, toolchain: session.toolchain)
            refreshCommandSeparators()
        }
        guard case .commandFinished(let exitCode, let duration) = event else { return }
        // Whatever ran is over, an agent included.
        if session.agent != nil { session.agent = nil }
        let finished = timeline.running
        let usual = finished?.usualDuration
        timeline.finish(exitCode: exitCode, duration: duration, output: nil)
        // What it was listening on is gone with it.
        refreshListeningPorts()
        // Its output runs up to the next prompt, found once that's drawn.
        if let finished, finished.block != nil, !finished.fullScreen { outputToCapture = finished.id }
        if preferences.recordHistory {
            environment.history.record(HistoryEntry(
                command: runningCommandText ?? command, date: started ?? Date().addingTimeInterval(-duration),
                directory: runningDirectory ?? session.directory, exitCode: exitCode, duration: duration))
        }
        runningCommandText = nil
        refreshGitBranch()
        NotificationCenter.default.post(name: Self.commandDidFinish, object: self)
        let reaction = preferences.attentionPolicy.reactionToFinishedCommand(
            duration: duration, paneInFront: host?.isInFront(self) ?? false)
        let program = CommandNames.program(of: command)
        var outcome = "\(exitCode == 0 ? "Completed" : "Exit status \(exitCode)") after \(Formatting.duration(duration))"
        if exitCode == 0, let usual {
            switch UsualDuration.Comparison(duration: duration, usual: usual) {
            case .asUsual: outcome += ", as usual"
            case .slower(let ratio): outcome += ", \(UsualDuration.Comparison.slower(ratio).multiplier) its usual \(Formatting.seconds(usual))"
            case .faster: outcome += ", faster than its usual \(Formatting.seconds(usual))"
            }
        }
        perform(reaction,
                title: exitCode == 0 ? "“\(program)” finished" : "“\(program)” failed",
                body: "\(outcome) · \(session.abbreviatedDirectory)")
    }

    /// The user's answer about activating a virtual environment: remembered for every pane when they
    /// allowed or refused it; only in this one when they put it off or took it this time only.
    func decide(_ venv: Toolchain.PythonEnvironment, _ answer: VenvAnswer) {
        let decision: VenvDecisions.Decision
        switch answer {
        case .always: decision = .allow
        case .never: decision = .deny
        case .notNow:
            venvsPutOff.insert(venv.path)
            if session.pendingVenv?.path == venv.path { session.pendingVenv = nil }
            return
        case .once:
            // The shell activates the one it's asking about, which is this one while we're still in its project.
            if session.pendingVenv?.path == venv.path { session.pendingVenv = nil }
            venvToActivateOnce = venv.path
            activateVenvOnceIfAtPrompt()
            return
        }
        do {
            try environment.shellIntegration?.venvDecisions.set(decision, for: venv.path)
        } catch {
            Log.pane.error("Couldn't record the answer about \(venv.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return NSSound.beep()
        }
        NotificationCenter.default.post(name: Self.venvDecided, object: venv.path)
    }

    private func activateVenvOnceIfAtPrompt() {
        guard let path = venvToActivateOnce, isAtCommandLine else { return }
        venvToActivateOnce = nil
        let project = (path as NSString).deletingLastPathComponent
        guard session.directory == project || session.directory.hasPrefix(project + "/") else { return }
        terminal.send(CommandLineEditing.Action.activateVenvOnce.sequence)
    }

    /// How long `command` usually takes here, from the history; nil when that's not known, or not shown.
    func usualDuration(of command: String) -> TimeInterval? {
        guard preferences.showUsualDuration else { return nil }
        return UsualDuration.of(command, in: runningDirectory ?? session.directory, history: environment.history.history.entries)
    }

    func jumpToCommand(previous: Bool) {
        let row = previous ? terminal.previousSemanticPromptRow() : terminal.nextSemanticPromptRow()
        if let row {
            terminal.scrollTo(row: row)
        } else if !previous {
            terminal.scrollTo(row: Int.max)
        }
    }

    // MARK: - Editing the command line

    /// The shell is waiting at its prompt with Codec's integration loaded, so its command line can be
    /// edited like a text field. Never true while a program runs, so editing keys can't reach it.
    var isAtCommandLine: Bool {
        session.integrated && session.running == nil && session.exitStatus == nil && !isShutDown
            && terminal.terminalInputStateSnapshot()?.isAlternateBuffer == false
    }

    /// Part of the command line is selected: zsh's region, the only highlight on the command line.
    var hasCommandLineSelection: Bool {
        isAtCommandLine && session.commandLineSelection
    }

    /// A gesture Codec owns on the command line: measured against the cursor where the press began,
    /// since zsh moves the cursor while it runs.
    private struct CommandLineGesture {
        var caret: CGRect
        var columns: Int
        var anchor: Int
        var dragOffset = 0
    }

    private var commandLineGesture: CommandLineGesture?

    /// Takes a plain press on the command line's row: click to place the cursor, drag to select,
    /// double-click for a word, triple-click for the whole command. Elsewhere, the terminal handles it.
    func beginCommandLineGesture(_ event: NSEvent) -> Bool {
        guard isAtCommandLine, event.type == .leftMouseDown,
              event.modifierFlags.intersection([.shift, .option, .command, .control]).isEmpty,
              terminal.currentMouseMode == .off,
              let grid = TerminalGrid(terminal: terminal),
              let hit = CommandLineEditing.hit(event.locationInWindow, caret: grid.caret), hit.row == 0 else { return false }
        terminal.selectNone()
        commandLineGesture = nil
        switch event.clickCount {
        case 1:
            terminal.send(CommandLineEditing.press(at: hit.boundary))
            commandLineGesture = CommandLineGesture(caret: grid.caret, columns: grid.columns, anchor: hit.boundary)
        case 2:
            // The first click put the cursor there.
            terminal.send(CommandLineEditing.Action.selectWord.sequence)
        default:
            terminal.send(CommandLineEditing.Action.selectAll.sequence)
        }
        return true
    }

    func continueCommandLineGesture(_ event: NSEvent) {
        guard var gesture = commandLineGesture,
              let hit = CommandLineEditing.hit(event.locationInWindow, caret: gesture.caret) else { return }
        let offset = CommandLineEditing.offset(of: hit, columns: gesture.columns) - gesture.anchor
        guard offset != gesture.dragOffset else { return }
        terminal.send(CommandLineEditing.drag(to: offset))
        gesture.dragOffset = offset
        commandLineGesture = gesture
    }

    func endCommandLineGesture() {
        commandLineGesture = nil
        // zsh copies only if something ended up selected.
        if preferences.copyOnSelect { terminal.send(CommandLineEditing.Action.copy.sequence) }
    }

    /// Copies the command-line selection. False when the terminal's own selection should be copied.
    func copyCommandLineSelection() -> Bool {
        guard !terminal.selectionActive, hasCommandLineSelection else { return false }
        terminal.send(CommandLineEditing.Action.copy.sequence)
        return true
    }

    /// Copies the selected part of the command line and removes it.
    func cutCommandLineSelection() {
        guard hasCommandLineSelection else { return }
        terminal.send(CommandLineEditing.Action.cut.sequence)
    }

    /// Runs a command-line editing action. Outside Codec's zsh, falls back to readline's keys where
    /// they mean the same thing, and does nothing in full-screen programs.
    func editCommandLine(_ action: CommandLineEditing.Action) {
        if isAtCommandLine {
            terminal.send(action.sequence)
        } else if session.exitStatus == nil, terminal.terminalInputStateSnapshot()?.isAlternateBuffer == false,
                  let fallback = action.readlineFallback {
            terminal.send(fallback)
        }
    }

    // MARK: - Selecting text

    /// After the terminal handled a click or drag: widen double-click selections to the whole token,
    /// and copy the selection when copy-on-select is on.
    func terminalGestureEnded(clicks: Int, dragged: Bool, at point: NSPoint) {
        if clicks == 2, !dragged, terminal.currentMouseMode == .off {
            selectWholeToken(at: point)
        }
        if preferences.copyOnSelect, terminal.selectionActive, let text = terminal.getSelection(), !text.isEmpty {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
    }

    /// Selects the path, URL, email, `host:port`… under a point, where the terminal's own word
    /// selection stops at punctuation.
    func selectWholeToken(at point: NSPoint) {
        guard let grid = TerminalGrid(terminal: terminal), let token = token(at: point, in: grid),
              terminal.getSelection() != token.text else { return }
        terminal.selectByDragging(from: grid.center(row: token.first.row, column: token.first.column),
                                  to: grid.trailingEdge(row: token.last.row, column: token.last.column))
    }

    /// The token under a window point, as a double-click selects it, with its first and last cells.
    private func token(at point: NSPoint, in grid: TerminalGrid)
        -> (text: String, first: (row: Int, column: Int), last: (row: Int, column: Int))? {
        let cell = grid.cell(at: point)
        guard let line = grid.logicalLine(containing: cell.row),
              let index = line.cells.firstIndex(where: { $0.row == cell.row && $0.column == cell.column }),
              let range = SmartSelection.range(in: line.characters, at: index) else { return nil }
        return (String(line.characters[range]), line.cells[range.lowerBound], line.cells[range.upperBound - 1])
    }

    // MARK: - Opening files

    /// A file or folder ⌘-pressed, opened when the press ends.
    private var pressedFile: URL?

    /// Takes a ⌘-click on the name of a file or folder that exists, as `ls` lists it or a compiler
    /// reports it. Anything else, URLs included, the terminal handles.
    func pressFile(_ event: NSEvent) -> Bool {
        guard event.type == .leftMouseDown, event.clickCount == 1,
              event.modifierFlags.intersection([.shift, .option, .command, .control]) == .command,
              terminal.currentMouseMode == .off,
              let path = file(at: event.locationInWindow) else { return false }
        pressedFile = URL(fileURLWithPath: path)
        view.fileLink.isPressed = true
        return true
    }

    /// The file or folder named at a window point. Its name is relative to where the command that
    /// printed it ran, or to a folder the command was given (`ls Sources`); on the command line being
    /// typed, to the shell's directory.
    func file(at point: NSPoint) -> String? {
        guard let grid = TerminalGrid(terminal: terminal), let token = token(at: point, in: grid) else { return nil }
        return file(named: token.text, at: grid.viewportTop + token.first.row)
    }

    private func file(named name: String, at row: Int) -> String? {
        let entry = newestBlockEnd.map { row < $0 } == true ? command(atRow: row) : nil
        let directories = FileReference.directories(command: entry?.command ?? "", in: entry?.directory ?? session.directory)
        return FileReference.resolve(name, in: directories)
    }

    /// A name on screen that a ⌘-click would open.
    private struct OpenableName {
        var text: String
        var first: (row: Int, column: Int)
        var last: (row: Int, column: Int)
        var path: String

        func contains(_ cell: (row: Int, column: Int)) -> Bool {
            (cell.row, cell.column) >= (first.row, first.column) && (cell.row, cell.column) <= (last.row, last.column)
        }
    }

    /// Every name on screen ⌘ would open, found when ⌘ went down and again when the screen changes,
    /// so moving the pointer doesn't ask the disk. Nil while ⌘ is up.
    private var openableNames: [OpenableName]?
    private var isPointingAtFile = false
    /// The modifiers when the marks were last drawn, to redraw them with when the screen changes.
    private var fileLinkModifiers: NSEvent.ModifierFlags = []

    /// Marks what ⌘ would open, if ⌘ is down, or takes the marks away.
    func refreshFileLink(modifiers: NSEvent.ModifierFlags, rescan: Bool = false) {
        guard let point = pointerLocation() else { return hideFileLink(pointer: nil) }
        updateFileLink(at: point, modifiers: modifiers, rescan: rescan)
    }

    /// While ⌘ is down, marks every name on screen a click would open, and the one under the pointer
    /// most, with a tag saying what opens and the pointing hand. Otherwise takes the marks away.
    func updateFileLink(at point: NSPoint, modifiers: NSEvent.ModifierFlags, rescan: Bool = false) {
        guard !isShutDown, modifiers.intersection([.shift, .option, .command, .control]) == .command,
              terminal.currentMouseMode == .off, terminal.window != nil,
              let grid = TerminalGrid(terminal: terminal) else {
            return hideFileLink(pointer: point)
        }
        fileLinkModifiers = modifiers
        if rescan || openableNames == nil { openableNames = openableNames(in: grid) }
        let names = openableNames ?? []
        let cell = grid.cell(at: point)
        let hovered = terminal.bounds.contains(terminal.convert(point, from: nil))
            ? names.firstIndex { $0.contains(cell) } : nil
        let link = view.fileLink
        link.font = terminal.font
        func frames(_ name: OpenableName) -> [NSRect] {
            (name.first.row...name.last.row).map { row in
                let start = row == name.first.row ? name.first.column : 0
                let end = row == name.last.row ? name.last.column + 1 : grid.columns
                return link.convert(grid.frame(row: row, columns: start..<end), from: nil)
            }
        }
        link.show(marks: names.indices.filter { $0 != hovered }.flatMap { frames(names[$0]) },
                  frames: hovered.map { frames(names[$0]) } ?? [],
                  tag: hovered.map { fileLinkTag(names[$0].path, named: names[$0].text) })
        if hovered != nil {
            NSCursor.pointingHand.set()
        } else if isPointingAtFile, terminal.bounds.contains(terminal.convert(point, from: nil)) {
            NSCursor.iBeam.set()
        }
        isPointingAtFile = hovered != nil
    }

    /// Every name on the screen that's a file or folder, each looked for where the command that printed
    /// it ran. The prompt's are marked too: only command blocks tell its lines from output, a prompt
    /// where only Return was pressed has none, and a block found in the wrong place would leave output
    /// unmarked.
    private func openableNames(in grid: TerminalGrid) -> [OpenableName] {
        relocateBlocksIfNeeded()
        let end = newestBlockEnd
        var known: [Int: [String]] = [:]
        func directories(forRow row: Int) -> [String] {
            let index = end.map { row < $0 } == true ? blocks.index(containing: row) : nil
            if let directories = known[index ?? -1] { return directories }
            let entry = index.flatMap { index in timeline.entries.last { $0.block == blocks.blocks[index] } }
            let found = FileReference.directories(command: entry?.command ?? "", in: entry?.directory ?? session.directory)
            known[index ?? -1] = found
            return found
        }
        var names: [OpenableName] = []
        var row = 0
        // A screen full of names is a few hundred; past that, it's not worth asking the disk about more.
        while row < grid.rows.count, names.count < 400 {
            guard let line = grid.logicalLine(containing: row) else { break }
            defer { row = max(row + 1, (line.cells.last?.row ?? row) + 1) }
            var index = 0
            while index < line.characters.count {
                guard let range = SmartSelection.range(in: line.characters, at: index) else {
                    index += 1
                    continue
                }
                let text = String(line.characters[range])
                let first = line.cells[range.lowerBound], last = line.cells[range.upperBound - 1]
                if let path = FileReference.resolve(text, in: directories(forRow: grid.viewportTop + first.row)) {
                    names.append(OpenableName(text: text, first: first, last: last, path: path))
                }
                index = range.upperBound
            }
        }
        return names
    }

    /// What the tag beside the name under the pointer shows: the file's icon, and the path that opens
    /// when it's more than the name says.
    private func fileLinkTag(_ path: String, named name: String) -> FileLinkView.Tag {
        let file = (path as NSString).lastPathComponent
        let icon = FileReference.isDirectory(path)
            ? FileIcons.image(for: FolderType.of(folderNamed: file), state: .closed, theme: theme)
            : FileIcons.image(for: FileType.of(fileNamed: file), theme: theme)
        return FileLinkView.Tag(icon: icon, path: FileReference.label(for: path, named: name, from: session.directory))
    }

    private func hideFileLink(pointer point: NSPoint?) {
        openableNames = nil
        guard view.fileLink.isShowing else { return }
        view.fileLink.show(marks: [], frames: [], tag: nil)
        if isPointingAtFile, let point, terminal.bounds.contains(terminal.convert(point, from: nil)) { NSCursor.iBeam.set() }
        isPointingAtFile = false
    }

    /// The command, running or finished, whose prompt or output holds an absolute row.
    private func command(atRow row: Int) -> TimelineEntry? {
        relocateBlocksIfNeeded()
        guard let index = blocks.index(containing: row) else { return nil }
        let block = blocks.blocks[index]
        return timeline.entries.last { $0.block == block }
    }

    // MARK: - Command output

    /// Where each command's prompt and output begin.
    private(set) var blocks = CommandBlocks()
    /// The screen as it was when the newest command's output began.
    private var pendingCommandScreen: (rows: [ScreenRow], cursorRow: Int)?

    nonisolated static func screenRows(_ snapshot: TerminalContentSnapshot) -> (rows: [ScreenRow], cursorRow: Int) {
        (snapshot.rows.map { ScreenRow(row: $0.absoluteRow, text: $0.text, isWrapped: $0.isWrapped) }, snapshot.cursorRow)
    }

    /// Where the newest block ends: the current prompt's first row at the prompt, or past the last line
    /// while a command runs.
    private var newestBlockEnd: Int? {
        guard let snapshot = terminal.terminalContentSnapshot(region: .history(maximumScrollbackRows: 0)) else { return nil }
        guard session.running == nil, session.integrated else { return snapshot.cursorRow + 1 }
        let screen = Pane.screenRows(snapshot)
        return CommandBlocks.promptStart(cursorRow: screen.cursorRow, in: screen.rows, promptLines: session.promptLines)
    }

    /// The output of the command whose block holds a window point.
    func outputRange(at point: NSPoint) -> Range<Int>? {
        relocateBlocksIfNeeded()
        guard let grid = TerminalGrid(terminal: terminal), let end = newestBlockEnd,
              let index = blocks.index(containing: grid.viewportTop + grid.cell(at: point).row) else { return nil }
        return blocks.outputRange(of: index, end: end)
    }

    /// The finished command whose prompt or output is at `point` (window coordinates), or else the
    /// most recent one that finished.
    func finishedEntry(at point: NSPoint?) -> TimelineEntry? {
        relocateBlocksIfNeeded()
        if let point, let grid = TerminalGrid(terminal: terminal),
           let index = blocks.index(containing: grid.viewportTop + grid.cell(at: point).row) {
            let block = blocks.blocks[index]
            return timeline.entries.last { $0.block == block && !$0.isRunning }
        }
        return timeline.entries.last { !$0.isRunning }
    }

    /// The output of the most recent command that has finished.
    var lastOutputRange: Range<Int>? {
        relocateBlocksIfNeeded()
        guard let last = blocks.blocks.indices.last, let end = newestBlockEnd else { return nil }
        let index = session.running == nil ? last : last - 1
        return blocks.outputRange(of: index, end: end)
    }

    /// The text of some rows, with soft-wrapped lines rejoined and trailing blank space removed.
    func text(of range: Range<Int>) -> String? {
        var lines = self.lines(of: range).lines
        while lines.last?.isEmpty == true { lines.removeLast() }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    /// The lines in some rows, soft-wrapped ones rejoined, and whether the first rows had already left
    /// the scrollback. Copies only as much of the scrollback as the rows need.
    func lines(of range: Range<Int>) -> (lines: [String], lostEarlier: Bool) {
        guard !range.isEmpty, let live = terminal.terminalContentSnapshot(region: .history(maximumScrollbackRows: 0)),
              let snapshot = terminal.terminalContentSnapshot(region: .history(maximumScrollbackRows: min(
                  max(live.liveTopRow - range.lowerBound, 0), CodecTerminalView.scrollback))) else { return ([], false) }
        var lines: [String] = []
        for row in snapshot.rows where range.contains(row.absoluteRow) {
            let text = row.text.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
            if row.isWrapped, !lines.isEmpty { lines[lines.count - 1] += text } else { lines.append(text) }
        }
        return (lines, snapshot.capturedRange.lowerBound > range.lowerBound)
    }

    func copyOutput(_ range: Range<Int>) {
        // A folded command's output isn't on its rows: one row stands in for it.
        let folded = timeline.entries.last { $0.fold != nil && $0.block?.output == range.lowerBound }?.fold?.text
        guard let text = folded ?? text(of: range) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// Selects some rows on screen, scrolling to bring them in when needed.
    func selectOutput(_ range: Range<Int>) {
        guard var grid = TerminalGrid(terminal: terminal), !range.isEmpty else { return }
        let visibleRows = grid.rows.count
        if !(grid.viewportTop..<(grid.viewportTop + visibleRows)).contains(range.lowerBound) {
            terminal.scrollTo(row: range.lowerBound - grid.bufferRowOffset)
            guard let scrolled = TerminalGrid(terminal: terminal) else { return }
            grid = scrolled
        }
        let first = range.lowerBound - grid.viewportTop, last = range.upperBound - 1
        let lastColumn = grid.columns - 1
        if last < grid.viewportTop + visibleRows {
            terminal.selectByDragging(from: grid.center(row: first, column: 0),
                                      to: grid.trailingEdge(row: last - grid.viewportTop, column: lastColumn))
            return
        }
        // Taller than the screen: start here, then scroll to the end and extend, as Shift-click does.
        terminal.selectByDragging(from: grid.center(row: first, column: 0), to: grid.trailingEdge(row: first, column: lastColumn))
        terminal.scrollTo(row: last - grid.bufferRowOffset - visibleRows + 1)
        guard let end = TerminalGrid(terminal: terminal) else { return }
        terminal.extendSelection(to: end.trailingEdge(row: last - end.viewportTop, column: lastColumn))
    }

    // MARK: - Going back to a command

    /// The command that finished, whose output is kept once the prompt after it is on screen.
    private var outputToCapture: Int?

    /// The prompt is drawn (zsh just printed its 133;B mark), so the finished command's output can be
    /// told from it: it ends where this prompt starts on `screen`, the screen as the prompt was drawn.
    /// Without one (something was typed ahead), it's kept once the next command starts, from where
    /// that command's prompt is found.
    private func promptWasDrawn(on screen: (rows: [ScreenRow], cursorRow: Int)?) {
        promptIsDrawn = true
        defer {
            refreshCommandSeparators()
            projectPromptWasDrawn()
        }
        guard let screen else { return }
        let start = CommandBlocks.promptStart(cursorRow: screen.cursorRow, in: screen.rows, promptLines: session.promptLines)
        waitingPromptRow = start
        if outputToCapture != nil {
            relocateBlocksIfNeeded()
            captureFinishedOutput(end: start)
        }
        // `clear` and ⌃L leave the commands that were on screen with nothing to show for themselves.
        if !rowsMayHaveMoved { blocks.forgetBlocksGone(from: screen.rows) }
    }

    /// Keeps what the command that just finished printed, up to `end`: the first row of the prompt after it.
    private func captureFinishedOutput(end: Int) {
        guard let id = outputToCapture else { return }
        outputToCapture = nil
        guard let block = timeline.value.entry(id: id)?.block, end > block.output else { return }
        let (lines, lostEarlier) = lines(of: block.output..<end)
        let output = CapturedOutput(lines: lines, lostEarlier: lostEarlier)
        if !output.isEmpty { timeline.setOutput(output, of: id) }
        recordPortConflict(of: id, output: output.text)
    }

    /// The rows a command's prompt, command line and output take up, while they're still in the scrollback
    /// as they were: nil once they've scrolled out of it, the buffer was cleared, or a full-screen program
    /// has the screen.
    func rows(of entry: TimelineEntry) -> Range<Int>? {
        // A pane in a tab that isn't selected has no window to measure its rows in: that says nothing
        // about whether the command is still there.
        guard terminal.window != nil else { return nil }
        relocateBlocksIfNeeded()
        guard let entry = timeline.value.entry(id: entry.id) else { return nil }
        if let rows = rowsAsRecorded(of: entry) { return rows }
        // The rows may have moved without word of a resize: look once more before giving up on it.
        rowsMayHaveMoved = true
        relocateBlocksIfNeeded()
        guard let moved = timeline.value.entry(id: entry.id), moved.block != entry.block,
              let rows = rowsAsRecorded(of: moved) else {
            timeline.forgetBlock(of: entry.id)
            return nil
        }
        return rows
    }

    private func rowsAsRecorded(of entry: TimelineEntry) -> Range<Int>? {
        guard let block = entry.block, session.exitStatus == nil,
              terminal.terminalInputStateSnapshot()?.isAlternateBuffer == false,
              let grid = TerminalGrid(terminal: terminal) else { return nil }
        // The scrollback's first row, past which rows have been dropped.
        guard block.prompt >= grid.bufferRowOffset else { return nil }
        let commandLine = block.output - 1
        guard let live = terminal.terminalContentSnapshot(region: .history(maximumScrollbackRows: 0)),
              let snapshot = terminal.terminalContentSnapshot(region: .history(maximumScrollbackRows: min(
                  max(live.liveTopRow - block.prompt, 0), CodecTerminalView.scrollback))) else { return nil }
        let screen = Pane.screenRows(snapshot)
        // Row numbers start over when the scrollback is cleared, so check the command is still on its line.
        guard CommandBlocks.locate(command: entry.screenCommand, line: block.commandLine, in: screen.rows,
                                   cursorRow: commandLine, promptLines: 1)?.output == block.output else { return nil }
        let end: Int
        if let index = blocks.blocks.firstIndex(of: block), let next = blocks.blocks.dropFirst(index + 1).first {
            end = next.prompt
        } else if entry.isRunning || !session.integrated {
            end = screen.cursorRow + 1
        } else {
            end = CommandBlocks.promptStart(cursorRow: screen.cursorRow, in: screen.rows, promptLines: session.promptLines)
        }
        return block.prompt..<max(end, block.output)
    }

    /// The terminal rewrapped its lines (it was resized), so commands may be on other rows now.
    private var rowsMayHaveMoved = false

    /// Finds every command's rows again from the screen's content, after the terminal rewrapped its lines.
    /// They're looked for above `row`, by default where the newest command ends.
    private func relocateBlocksIfNeeded(above row: Int? = nil) {
        guard rowsMayHaveMoved, session.exitStatus == nil,
              terminal.terminalInputStateSnapshot()?.isAlternateBuffer == false,
              let end = row ?? newestBlockEnd,
              let snapshot = terminal.terminalContentSnapshot(region: .history(maximumScrollbackRows: CodecTerminalView.scrollback))
        else { return }
        rowsMayHaveMoved = false
        let placed = timeline.entries.filter { $0.block != nil }
        let found = CommandBlocks.relocate(commands: placed.map { ($0.screenCommand, $0.block?.commandLine) },
                                           in: Pane.screenRows(snapshot).rows, lastRow: end - 1,
                                           promptLines: session.promptLines)
        timeline.setBlocks(Dictionary(uniqueKeysWithValues: zip(placed.map(\.id), found)))
        blocks.replace(with: found.compactMap { $0 }, dropped: found.prefix { $0 == nil }.count)
    }

    // MARK: - Telling commands apart

    /// The shell has drawn the prompt it's waiting at. Not so between a command finishing and its
    /// prompt, when what's on screen still ends with the command's output.
    var promptIsDrawn = false
    /// That prompt's first row, from where zsh marked its end. Nil when the mark came too late to say
    /// (something was typed ahead) or the terminal was resized since; the row is worked out from the
    /// cursor then.
    private var waitingPromptRow: Int?
    private var relocationToken = 0

    /// Draws what sets the commands on screen apart, as the settings say: a line above each one's
    /// prompt, with a bar in the margin beside one that failed or is running, and a shade behind every
    /// other one, from its line to the next. The prompt waiting for a command counts as one. Only with
    /// shell integration, which is what tells commands apart.
    func refreshCommandSeparators() {
        refreshFolds()
        let separators = view.commandSeparators
        let lines = preferences.commandSeparators, shading = preferences.shadeAlternateCommands
        guard lines || shading, session.integrated, !isShutDown, promptIsDrawn || !blocks.blocks.isEmpty,
              terminal.terminalInputStateSnapshot()?.isAlternateBuffer == false else {
            return separators.update()
        }
        // Finding the commands again takes the whole scrollback: once a resize is over, not at each step of it.
        if rowsMayHaveMoved, !blocks.blocks.isEmpty {
            separators.update()
            return relocateBlocksSoon()
        }
        // One copy of the screen where `TerminalGrid` takes two: this runs at every frame of a scroll.
        let caret = terminal.firstRect(forCharacterRange: NSRange(location: 0, length: 0), actualRange: nil)
        guard let window = terminal.window, caret.height > 0,
              let snapshot = terminal.terminalContentSnapshot(region: .viewport),
              let top = snapshot.rows.first?.absoluteRow else { return separators.update() }
        let shown = top..<(top + snapshot.rows.count)
        let cursorRow = snapshot.cursorRow
        func isBlank(_ row: Int) -> Bool { snapshot.rows[row - top].text.allSatisfy(\.isWhitespace) }
        var waiting: Range<Int>?
        if promptIsDrawn {
            let start: Int
            if let row = waitingPromptRow, row <= cursorRow {
                start = row
            } else {
                start = CommandBlocks.promptStart(cursorRow: cursorRow, in: Pane.screenRows(snapshot).rows,
                                                  promptLines: session.promptLines)
            }
            // And what the line editor shows under the cursor: the rest of a long command, a list of completions.
            var last = max(cursorRow, start)
            while shown.contains(last + 1), !isBlank(last + 1) { last += 1 }
            waiting = start..<(last + 1)
        }
        // While a command runs, or before its prompt is drawn, the newest one's output ends at the cursor.
        let spans = blocks.spans(overlapping: shown, end: waiting?.lowerBound ?? cursorRow + 1, waitingPrompt: waiting)

        let bounds = separators.bounds
        let text = separators.convert(terminal.bounds, from: terminal)
        // Rows are laid out from the terminal's top edge, each as tall as the caret: see `TerminalGrid`.
        let terminalFrame = terminal.convert(terminal.bounds, to: nil)
        let rowHeight = window.convertFromScreen(caret).height
        func frame(ofRow row: Int) -> NSRect {
            separators.convert(NSRect(x: terminalFrame.minX, y: terminalFrame.maxY - CGFloat(row - top + 1) * rowHeight,
                                      width: terminalFrame.width, height: rowHeight), from: nil)
        }
        // Where each command starts: the top of its prompt, or the middle of the blank line a prompt
        // begins with, as Codec's does, so the line has as much room above it as below.
        let tops = spans.map { span -> CGFloat in
            guard shown.contains(span.rows.lowerBound) else { return bounds.maxY }
            let first = frame(ofRow: span.rows.lowerBound)
            return isBlank(span.rows.lowerBound) && span.rows.count > 1 ? first.midY : first.maxY
        }
        var shades: [CommandSeparatorView.Shade] = [], rules: [NSRect] = [], marks: [CommandSeparatorView.Mark] = []
        for (index, span) in spans.enumerated() {
            let top = tops[index]
            // Where it ends: at the next one's line, past the screen's edge (so into the pane's padding),
            // or, for the newest, under its last row.
            let endsOnScreen = index + 1 == spans.count && span.rows.upperBound < shown.upperBound
            let bottom = index + 1 < spans.count ? tops[index + 1]
                : endsOnScreen ? frame(ofRow: span.rows.upperBound - 1).minY : bounds.minY
            guard top > bottom else { continue }
            // Nothing is above the very first row to set a command apart from.
            if lines, shown.contains(span.rows.lowerBound), span.rows.lowerBound > 0 {
                rules.append(NSRect(x: text.minX, y: top - 0.5, width: text.width, height: 1))
            }
            if lines, let kind = markKind(of: span) {
                // In the margin, where the mark over a command gone back to is, and short of the lines
                // at either end unless the command goes on past the screen's edge.
                let gap: CGFloat = top - bottom > 12 ? 3 : 0
                let upper = top < bounds.maxY ? top - gap : top, lower = bottom > bounds.minY ? bottom + gap : bottom
                marks.append(.init(frame: NSRect(x: max(text.minX - 9, 2), y: lower, width: 3, height: upper - lower), kind: kind))
            }
            guard shading, span.isAlternate else { continue }
            // The newest one isn't over: instead of an edge, its shade fades out over a row below its last.
            let fade = endsOnScreen && span.isNewest ? rowHeight : 0
            shades.append(.init(frame: NSRect(x: bounds.minX, y: bottom - fade, width: bounds.width, height: top - bottom + fade),
                                fade: fade))
        }
        separators.update(shades: shades, rules: rules, marks: marks)
    }

    /// What the bar beside a command says, when there's something to say: it's running, or it failed.
    /// Nothing for one that worked, nor for the prompt waiting for one.
    private func markKind(of span: CommandBlocks.Span) -> CommandSeparatorView.Mark.Kind? {
        guard let index = span.block, blocks.blocks.indices.contains(index) else { return nil }
        let block = blocks.blocks[index]
        guard let entry = timeline.entries.last(where: { $0.block == block }) else { return nil }
        return entry.isRunning ? .running : entry.failed ? .failed : nil
    }

    /// Finds the commands again a moment after the last resize, then draws what sets them apart.
    private func relocateBlocksSoon() {
        relocationToken += 1
        let token = relocationToken
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.relocationToken == token, !self.isShutDown else { return }
                self.relocateBlocksIfNeeded()
                if !self.rowsMayHaveMoved { self.refreshCommandSeparators() }
            }
        }
    }

    // MARK: - Folding output

    /// Commands whose output folds, if it's long, once the shell is back at a prompt: each was the
    /// newest when another command started.
    private var outputsToFold: [Int] = []
    /// A folded command's row was pressed: it unfolds when the press ends.
    private var pressedFold: Int?
    /// The command the Fold button folds.
    private var foldButtonEntry: Int?
    /// The pointer is on the Fold button or a folded row, and shows as a hand.
    private var isPointingAtFold = false

    /// Whether output can be folded or unfolded now. SwiftTerm has no way to take rows out of its
    /// scrollback, so folding prints the whole scrollback again without them, and anything a program
    /// printed meanwhile would be lost: the shell must be waiting at a prompt it has drawn.
    var canFoldNow: Bool {
        isAtCommandLine && promptIsDrawn && terminal.window != nil
    }

    /// Whether a command's output can be folded: it's over, still in the scrollback, and more than a row.
    func canFold(_ entry: TimelineEntry) -> Bool {
        guard let entry = timeline.value.entry(id: entry.id), entry.isFoldable else { return false }
        return (liveOutputRange(of: entry)?.count ?? 0) > 1
    }

    /// The finished command whose prompt, command line or output is at a window point.
    private func blockEntry(at point: NSPoint) -> TimelineEntry? {
        relocateBlocksIfNeeded()
        guard let grid = TerminalGrid(terminal: terminal), let end = newestBlockEnd else { return nil }
        let row = grid.viewportTop + grid.cell(at: point).row
        guard row < end, let index = blocks.index(containing: row) else { return nil }
        let block = blocks.blocks[index]
        return timeline.entries.last { $0.block == block && !$0.isRunning }
    }

    /// The folded command whose row, the one standing in for its output, is at a window point.
    func foldedEntry(at point: NSPoint) -> TimelineEntry? {
        guard timeline.entries.contains(where: { $0.fold != nil }), let grid = TerminalGrid(terminal: terminal) else { return nil }
        let row = grid.viewportTop + grid.cell(at: point).row
        return timeline.entries.last { entry in
            entry.fold != nil && entry.block?.output == row && entry.block.map(blocks.blocks.contains) == true
        }
    }

    /// The command a fold or an unfold without a click is about: the one under the pointer, or else the
    /// newest there is to fold or unfold.
    func foldTarget(folded: Bool, at point: NSPoint? = nil) -> TimelineEntry? {
        func applies(_ entry: TimelineEntry) -> Bool { folded ? entry.fold != nil && entry.block != nil : canFold(entry) }
        let pointer = point ?? pointerLocation().flatMap { terminal.bounds.contains(terminal.convert($0, from: nil)) ? $0 : nil }
        if let pointer, let entry = blockEntry(at: pointer), applies(entry) { return entry }
        return point == nil ? timeline.entries.last(where: applies) : nil
    }

    /// Folds a command's output: one row takes its place, saying how much there was and how it ended.
    /// False when it can't be folded, or not now.
    @discardableResult
    func fold(_ entry: TimelineEntry) -> Bool {
        refold(folding: [entry.id])
    }

    /// Puts a folded command's output back.
    @discardableResult
    func unfold(_ entry: TimelineEntry) -> Bool {
        refold(unfolding: [entry.id])
    }

    /// Folds the output under the pointer, or the newest that isn't folded.
    @discardableResult
    func foldOutput() -> Bool {
        foldTarget(folded: false).map(fold) ?? false
    }

    /// Unfolds the output under the pointer, or the one folded last.
    @discardableResult
    func unfoldOutput() -> Bool {
        foldTarget(folded: true).map(unfold) ?? false
    }

    /// Folds the output of every finished command but the last one, which is likely still being read.
    @discardableResult
    func foldAllOutput() -> Bool {
        let finished = timeline.entries.filter { !$0.isRunning }
        return refold(folding: finished.dropLast().filter(\.isFoldable).map(\.id))
    }

    /// Unfolds the commands whose folded output holds a match, so Find has it to show.
    func unfoldOutput(matching expression: NSRegularExpression) {
        let matching = timeline.entries.filter { $0.block != nil && $0.fold?.matches(expression) == true }
        if !matching.isEmpty { refold(unfolding: matching.map(\.id), tellingFinder: false) }
    }

    /// A plain click on a folded command's row unfolds it.
    func pressFold(_ event: NSEvent) -> Bool {
        guard event.type == .leftMouseDown, event.clickCount == 1,
              event.modifierFlags.intersection([.shift, .option, .command, .control]).isEmpty,
              terminal.currentMouseMode == .off, let entry = foldedEntry(at: event.locationInWindow) else { return false }
        pressedFold = entry.id
        return true
    }

    /// The Fold button was clicked.
    func foldAtButton() {
        guard let entry = foldButtonEntry.flatMap(timeline.value.entry(id:)), fold(entry) else { return NSSound.beep() }
    }

    /// The setting that folds long output: a command's turn comes once another has run after it and the
    /// shell is quiet at its prompt.
    private func foldLongOutputIfDue() {
        guard !outputsToFold.isEmpty, canFoldNow, outputToCapture == nil else { return }
        let due = outputsToFold
        outputsToFold = []
        guard preferences.foldLongOutput else { return }
        let limit = preferences.foldLongOutputLines
        refold(folding: due.filter { (timeline.value.entry(id: $0)?.output?.lineCount ?? 0) > limit })
    }

    /// Folds and unfolds commands' output by printing the scrollback again, the folded rows left out
    /// with one blank row in their place (`FoldView` draws the summary over it) and the unfolded ones
    /// put back. It ends with the cursor where it was on the prompt, so the shell, which only ever moves
    /// from where it thinks the cursor is, carries on none the wiser. Rows are renumbered, so the
    /// commands are found again from the text, as after a resize.
    @discardableResult
    private func refold(folding: [Int] = [], unfolding: [Int] = [], tellingFinder: Bool = true) -> Bool {
        guard canFoldNow, !(folding.isEmpty && unfolding.isEmpty) else { return false }
        relocateBlocksIfNeeded()
        struct Edit {
            var id: Int
            var rows: Range<Int>
            /// The output to put back; nil to fold.
            var unfolded: CommandFold?
        }
        var edits: [Edit] = []
        for id in folding {
            guard let entry = timeline.value.entry(id: id), entry.isFoldable,
                  let rows = liveOutputRange(of: entry), rows.count > 1 else { continue }
            edits.append(Edit(id: id, rows: rows))
        }
        for id in unfolding {
            guard let entry = timeline.value.entry(id: id), let fold = entry.fold, let rows = liveOutputRange(of: entry) else { continue }
            edits.append(Edit(id: id, rows: rows.lowerBound..<(rows.lowerBound + 1), unfolded: fold))
        }
        edits.sort { $0.rows.lowerBound < $1.rows.lowerBound }
        guard !edits.isEmpty, let grid = TerminalGrid(terminal: terminal), let promptStart = newestBlockEnd,
              let snapshot = terminal.terminalContentSnapshot(region: .history(maximumScrollbackRows: CodecTerminalView.scrollback)),
              let first = snapshot.rows.first?.absoluteRow, edits[0].rows.lowerBound >= first else { return false }
        func rows(_ range: Range<Int>) -> [TerminalContentRowSnapshot] {
            let range = range.clamped(to: first..<(first + snapshot.rows.count))
            return Array(snapshot.rows[(range.lowerBound - first)..<(range.upperBound - first)])
        }
        func isBlank(_ row: TerminalContentRowSnapshot) -> Bool { row.text.allSatisfy { $0.isWhitespace || $0 == "\0" } }
        let cursorRow = snapshot.cursorRow
        // Down to the cursor's row, or to what the line editor shows under it.
        let last = max(snapshot.rows.last { !isBlank($0) }?.absoluteRow ?? cursorRow, cursorRow)
        // Each prompt is marked again as the shell marked it, for jumping between commands.
        let prompts = Set(blocks.blocks.map(\.prompt) + [promptStart]).sorted()
        func kept(_ range: Range<Int>) -> String {
            var text = "", start = range.lowerBound
            for prompt in prompts where range.contains(prompt) {
                text += TerminalTranscript.text(of: rows(start..<prompt)) + "\u{1B}]133;A;cl=line\u{07}"
                start = prompt
            }
            return text + TerminalTranscript.text(of: rows(start..<range.upperBound))
        }

        var text = "\u{1B}[H\u{1B}[2J\u{1B}[3J"
        var next = first
        var folds: [(id: Int, fold: CommandFold?)] = []
        for edit in edits where edit.rows.lowerBound >= next {
            let replaced = rows(edit.rows)
            if let unfolded = edit.unfolded {
                // Only over the blank row left for it: anything else there isn't Codec's to replace.
                guard replaced.count == 1, isBlank(replaced[0]) else { continue }
                text += kept(next..<edit.rows.lowerBound) + unfolded.transcript
                folds.append((edit.id, nil))
            } else {
                text += kept(next..<edit.rows.lowerBound) + "\r\n"
                folds.append((edit.id, CommandFold(transcript: TerminalTranscript.text(of: replaced))))
            }
            next = edit.rows.upperBound
        }
        guard !folds.isEmpty else { return false }
        var tail = kept(next..<(last + 1))
        if tail.hasSuffix("\r\n") { tail.removeLast() }
        text += tail
        // The end of the prompt, marked where the shell marked it: on the command line's first row.
        var commandRow = cursorRow
        while commandRow > first, rows(commandRow..<(commandRow + 1)).first?.isWrapped == true { commandRow -= 1 }
        func move(from: Int, to: Int, column: Int) -> String {
            (from > to ? "\u{1B}[\(from - to)A" : from < to ? "\u{1B}[\(to - from)B" : "") + "\u{1B}[\(column + 1)G"
        }
        if let promptEndColumn {
            text += move(from: last, to: commandRow, column: promptEndColumn) + "\u{1B}]133;B\u{07}"
                + move(from: commandRow, to: cursorRow, column: snapshot.cursorColumn)
        } else {
            text += move(from: last, to: cursorRow, column: snapshot.cursorColumn)
        }

        // The command stays where it is on screen, if it was there.
        let anchor = edits[0].id
        let offset = timeline.value.entry(id: anchor)?.block.map { $0.output - 1 - grid.viewportTop }
        terminal.selectNone()
        terminal.feed(text: text)
        for (id, fold) in folds { timeline.setFold(fold, of: id) }
        rowsMayHaveMoved = true
        waitingPromptRow = nil
        relocateBlocksIfNeeded()
        if let offset, grid.rows.indices.contains(offset), let block = timeline.value.entry(id: anchor)?.block,
           let rebuilt = TerminalGrid(terminal: terminal) {
            terminal.scrollTo(row: max(block.output - 1 - offset, 0) - rebuilt.bufferRowOffset)
        }
        openableNames = nil
        if tellingFinder { view.finder.contentChanged() }
        refreshCommandSeparators()
        return true
    }

    /// Draws the row that stands in for each folded command's output, and the Fold button of the
    /// command under the pointer: at the right of its command line, or of the pane's first row once
    /// the command line has scrolled away, so it's at hand from anywhere in a long output.
    func refreshFolds() {
        let folds = view.folds
        let folded = timeline.entries.filter { $0.fold != nil && $0.block != nil }
        let pointer = pointerLocation().flatMap { view.bounds.contains(view.convert($0, from: nil)) ? $0 : nil }
        foldButtonEntry = nil
        guard !folded.isEmpty || pointer != nil, session.integrated, !isShutDown, !rowsMayHaveMoved,
              terminal.terminalInputStateSnapshot()?.isAlternateBuffer == false,
              let grid = TerminalGrid(terminal: terminal) else {
            pointAtFold(false, pointer: pointer)
            return folds.update()
        }
        let top = grid.viewportTop
        let shown = top..<(top + grid.rows.count)
        folds.font = terminal.font
        var button: FoldView.Button?
        var hoveredFold: Int?
        if let pointer, let end = newestBlockEnd {
            let row = top + grid.cell(at: pointer).row
            if shown.contains(row), row < end, let index = blocks.index(containing: row) {
                let block = blocks.blocks[index]
                let entry = timeline.entries.last { $0.block == block && !$0.isRunning }
                if let entry, entry.fold != nil {
                    if row == block.output { hoveredFold = entry.id }
                } else if let entry, entry.isFoldable, (blocks.outputRange(of: index, end: end)?.count ?? 0) > 1 {
                    let line = folds.convert(grid.frame(row: max(block.output - 1, top) - top, columns: 0..<grid.columns), from: nil)
                    let title = entry.output.map { "Fold \($0.lineCount.formatted(.number.locale(Locale(identifier: "en_US")))) lines" } ?? "Fold"
                    let size = folds.buttonSize(title: title, rowHeight: line.height)
                    let frame = NSRect(x: line.maxX - size.width - 4, y: (line.midY - size.height / 2).rounded(),
                                       width: size.width, height: size.height)
                    button = .init(frame: frame, title: title, isHovered: frame.contains(folds.convert(pointer, from: nil)))
                    foldButtonEntry = entry.id
                }
            }
        }
        var rows: [FoldView.Row] = []
        for entry in folded {
            guard let block = entry.block, shown.contains(block.output), blocks.blocks.contains(block) else { continue }
            rows.append(.init(frame: folds.convert(grid.frame(row: block.output - top, columns: 0..<grid.columns), from: nil),
                              summary: FoldSummary(entry: entry), isHovered: entry.id == hoveredFold))
        }
        folds.update(rows: rows, button: button)
        pointAtFold(button?.isHovered == true || hoveredFold != nil, pointer: pointer)
    }

    /// The pointing hand over what a click folds or unfolds, and the terminal's own pointer after it.
    private func pointAtFold(_ pointing: Bool, pointer: NSPoint?) {
        if pointing {
            NSCursor.pointingHand.set()
        } else if isPointingAtFold, let pointer, terminal.bounds.contains(terminal.convert(pointer, from: nil)) {
            NSCursor.iBeam.set()
        }
        isPointingAtFold = pointing
    }

    /// The output part of `rows(of:)`.
    func liveOutputRange(of entry: TimelineEntry) -> Range<Int>? {
        guard let rows = rows(of: entry), let block = timeline.value.entry(id: entry.id)?.block,
              block.output < rows.upperBound else { return nil }
        return block.output..<rows.upperBound
    }

    /// Scrolls the terminal back to a command and marks it. With an expression, goes to the first line of
    /// its output that it matches. Returns the row gone to: the match's, or the command line's; nil when
    /// the command isn't in the scrollback anymore.
    @discardableResult
    func reveal(_ entry: TimelineEntry, matching expression: NSRegularExpression? = nil) -> Int? {
        // A match in folded output shows once it's unfolded, which moves the rows below it.
        if let expression { unfoldOutput(matching: expression) }
        // Looked up again: the rows may have moved since the caller got its copy.
        guard let rows = rows(of: entry), var grid = TerminalGrid(terminal: terminal),
              let entry = timeline.value.entry(id: entry.id), let block = entry.block else { return nil }
        terminal.selectNone()
        var target = block.output - 1
        if let expression, block.output < rows.upperBound,
           let snapshot = terminal.terminalContentSnapshot(region: .history(maximumScrollbackRows: CodecTerminalView.scrollback)) {
            let output = snapshot.rows.filter { (block.output..<rows.upperBound).contains($0.absoluteRow) }
            if let match = output.first(where: { !TextSearch.matches(of: expression, in: Array($0.text)).isEmpty }) {
                target = match.absoluteRow
            }
        }
        let visible = grid.rows.count
        // The command from its prompt, if it fits; otherwise the target a third of the way down.
        let top = target - block.prompt < visible - 1 ? block.prompt - 1 : target - visible / 3
        terminal.scrollTo(row: max(top, 0) - grid.bufferRowOffset)
        guard let scrolled = TerminalGrid(terminal: terminal) else { return target }
        grid = scrolled
        let shown = grid.viewportTop..<(grid.viewportTop + grid.rows.count)
        let marked = rows.clamped(to: shown)
        guard !marked.isEmpty, shown.contains(target) else { return target }
        let first = grid.frame(row: marked.lowerBound - grid.viewportTop, columns: 0..<1)
        let last = grid.frame(row: marked.upperBound - 1 - grid.viewportTop, columns: 0..<1)
        let line = grid.frame(row: target - grid.viewportTop, columns: 0..<grid.columns)
        view.mark(block: view.convert(first.union(last), from: nil), line: view.convert(line, from: nil),
                  color: entry.failed ? theme.alert : theme.accent)
        return target
    }

    /// A command's output: all of it while it's still in the scrollback, otherwise what was kept.
    func output(of entry: TimelineEntry) -> String? {
        if let fold = timeline.value.entry(id: entry.id)?.fold { return fold.text }
        if let range = liveOutputRange(of: entry), let text = text(of: range) { return text }
        return timeline.value.entry(id: entry.id)?.output?.text ?? entry.output?.text
    }

    // MARK: - Switching branches

    /// Where the prompt ends on the command line's first row, from the 133;B mark zsh draws there.
    private var promptEndColumn: Int?
    private var pressedBranch = false
    private let branchHotspot = BranchHotspot()
    private var branchPopover: NSPopover?
    private var branchPopoverClosed: NSObjectProtocol?

    var isShowingBranchPicker: Bool { branchPopover?.isShown == true }

    /// The branch in the prompt on screen, in window coordinates. Only the prompt counts: not what's
    /// typed after it, nor older prompts, whose directory may be another repository.
    func promptBranchFrame() -> NSRect? {
        guard isAtCommandLine, let branch = session.gitBranch, let grid = TerminalGrid(terminal: terminal) else { return nil }
        let screen = grid.rows.map { ScreenRow(row: $0.absoluteRow, text: $0.text, isWrapped: $0.isWrapped) }
        let top = grid.viewportTop
        let start = CommandBlocks.promptStart(cursorRow: top + grid.cursorVisibleRow, in: screen,
                                              promptLines: session.promptLines) - top
        let commandRow = start + max(session.promptLines - 1, 0)
        guard grid.rows.indices.contains(commandRow) else { return nil }
        for row in max(start, 0)...commandRow {
            var cells = grid.cells(ofRow: row)
            if row == commandRow {
                guard let end = promptEndColumn else { continue }
                cells = cells.filter { $0.column < end }
            }
            guard let range = PromptBranch.range(of: branch, in: cells.map(\.character)) else { continue }
            let first = cells[range.lowerBound], last = cells[range.upperBound - 1]
            return grid.frame(row: row, columns: first.column..<(last.column + last.width))
        }
        return nil
    }

    /// A plain click on the prompt's branch opens the branch picker.
    func pressBranch(_ event: NSEvent) -> Bool {
        guard event.type == .leftMouseDown,
              event.modifierFlags.intersection([.shift, .option, .command, .control]).isEmpty,
              terminal.currentMouseMode == .off,
              let branch = promptBranchFrame(), branch.contains(event.locationInWindow) else { return false }
        pressedBranch = true
        // The first click opened it; the rest of a double-click shouldn't select anything.
        if event.clickCount == 1 { showBranchPicker(at: branch) }
        return true
    }

    /// Opens the branch picker under `anchor` (window coordinates): by default the prompt's branch, or
    /// the cursor when the prompt doesn't show it.
    func showBranchPicker(at anchor: NSRect? = nil) {
        guard session.gitBranch != nil, terminal.window != nil,
              let rect = anchor ?? promptBranchFrame() ?? TerminalGrid(terminal: terminal)?.caret else { return NSSound.beep() }
        branchPopover?.close()
        let popover = NSPopover()
        popover.behavior = .transient
        let picker = BranchPicker(
            repository: GitRepository(directory: URL(fileURLWithPath: session.directory)), theme: theme,
            onSwitched: { [weak self] in self?.gitBranchDidChange() },
            onDismiss: { [weak popover] in popover?.performClose(nil) })
        let controller = NSHostingController(rootView: picker)
        controller.sizingOptions = .preferredContentSize
        popover.contentViewController = controller
        branchPopoverClosed = NotificationCenter.default.addObserver(
            forName: NSPopover.didCloseNotification, object: popover, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.branchPickerDidClose() }
        }
        branchPopover = popover
        popover.show(relativeTo: terminal.convert(rect, from: nil), of: terminal, preferredEdge: .minY)
    }

    private func branchPickerDidClose() {
        if let branchPopoverClosed { NotificationCenter.default.removeObserver(branchPopoverClosed) }
        branchPopoverClosed = nil
        branchPopover = nil
        terminal.window?.makeFirstResponder(terminal)
    }

    /// Shows the pointing hand over the prompt's branch while the mouse is over the terminal.
    private func updateBranchHotspot() {
        guard let window = terminal.window, session.gitBranch != nil,
              terminal.bounds.contains(terminal.convert(window.mouseLocationOutsideOfEventStream, from: nil)) else {
            return branchHotspot.place(at: nil)
        }
        branchHotspot.place(at: promptBranchFrame().map { terminal.convert($0, from: nil) })
    }

    // MARK: - Paths and commands from elsewhere

    /// The running command's full text and where it started, for the history.
    private var runningCommandText: String?
    private var runningDirectory: String?

    /// Puts a command on the command line in place of what's typed, as a paste so nothing in it is
    /// taken as a key, and runs it if asked. Left there, it gets no suggestion after it until it's
    /// edited. False when the shell isn't at its prompt.
    @discardableResult
    func replaceCommandLine(with command: String, run: Bool) -> Bool {
        guard isAtCommandLine else { return false }
        terminal.send(CommandLineEditing.Action.selectAll.sequence)
        terminal.send(txt: "\u{1b}[200~" + command.replacingOccurrences(of: "\u{1b}", with: "") + "\u{1b}[201~")
        terminal.send(run ? [0x0d] : CommandLineEditing.Action.recalled.sequence)
        return true
    }

    /// Types paths for the shell, quoted and separated by spaces: relative to the shell's directory
    /// when they're under it.
    func insertPaths(_ urls: [URL]) {
        guard !urls.isEmpty, session.exitStatus == nil else { return }
        let base = URL(fileURLWithPath: session.directory).standardizedFileURL.path
        let words = urls.map { url -> String in
            let path = url.standardizedFileURL.path
            return ShellQuoting.quote(path.hasPrefix(base + "/") ? String(path.dropFirst(base.count + 1)) : path)
        }
        terminal.send(txt: words.joined(separator: " ") + " ")
    }

    /// Runs `command` at the prompt in place of whatever was typed. False when the shell is busy.
    @discardableResult
    func runAtPrompt(_ command: String) -> Bool {
        guard isAtCommandLine else { return false }
        terminal.send(CommandLineEditing.Action.moveToEnd.sequence + CommandLineEditing.Action.deleteToStart.sequence)
        terminal.send(txt: command + "\r")
        return true
    }

    /// The branch changed outside the shell: update the status bar, and the prompt if it's showing.
    func gitBranchDidChange() {
        refreshGitBranch()
        refreshPrompt()
    }

    /// Has the shell redraw its prompt, keeping what's typed, if it's waiting at one.
    func refreshPrompt() {
        if isAtCommandLine { terminal.send(CommandLineEditing.Action.refreshPrompt.sequence) }
    }

    // MARK: - Coding agents

    /// How long a permission an agent asked for waits before it's taken to need the user: a rule or
    /// another hook answers it sooner than that.
    static let permissionGrace: TimeInterval = 1.5

    /// Reads the agents' events as soon as their hooks leave them in the pane's folder.
    private func watchAgentEvents() {
        do {
            try agentEvents.create()
        } catch {
            return Log.pane.error("Couldn't make the folder for agent events: \(error.localizedDescription, privacy: .public)")
        }
        let descriptor = Darwin.open(agentEvents.url.path, O_EVTONLY)
        guard descriptor >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: .write, queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.readAgentEvents() }
        }
        source.setCancelHandler { Darwin.close(descriptor) }
        source.resume()
        agentEventSource = source
    }

    /// Takes in what the pane's agents reported since last time.
    func readAgentEvents() {
        let events = agentEvents.drain()
        guard preferences.showAgentStatus else { return }
        for event in events { handle(event) }
    }

    func handle(_ event: AgentEvent, at date: Date = Date()) {
        if case .sessionEnded = event.kind {
            session.agent = nil
            return
        }
        // What was guessed from its output gives way to what it says.
        var agent = session.agent.flatMap { $0.reported && $0.agent == event.agent ? $0 : nil } ?? AgentActivity(agent: event.agent, since: date)
        let change = agent.apply(event, at: date)
        if agent != session.agent { session.agent = agent }
        // Each tool call it makes goes under its command in the Commands sidebar.
        switch event.kind {
        case .toolStarted, .toolFinished: timeline.recordAgentStep(event.kind, at: date)
        default: break
        }
        if change == .needsYou { recordWaitingStep(of: agent) }
        guard let change else { return }
        if change == .permissionPending {
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.permissionGrace) { [weak self] in
                MainActor.assumeIsolated { self?.promotePendingPermission() }
            }
            return
        }
        alert(change, from: agent)
    }

    private func promotePendingPermission() {
        guard !isShutDown, var agent = session.agent, let change = agent.promotePendingPermission() else { return }
        session.agent = agent
        recordWaitingStep(of: agent)
        alert(change, from: agent)
    }

    /// The tool call it asks permission for waits, in the Commands sidebar.
    private func recordWaitingStep(of agent: AgentActivity) {
        guard case .permission(let tool) = agent.request else { return }
        timeline.recordAgentStep(.permissionRequested(tool))
    }

    private func alert(_ change: AgentActivity.Change, from agent: AgentActivity) {
        let reaction = preferences.attentionPolicy.reactionToAgent(change, paneInFront: host?.isInFront(self) ?? false)
        let message = agent.notification(for: change)
        perform(reaction, title: message.title, body: "\(message.body) · \(session.abbreviatedDirectory)")
    }

    /// An agent Codec hears nothing from (its hooks aren't installed, or it has none): working while it
    /// prints, quiet once it stops. Shown dimmer, and never alerted, since quiet can mean anything.
    private func guessAgentActivity() {
        if let agent = session.agent, agent.reported {
            // Without shell integration, nothing says the agent's command ended but the shell being back
            // in the foreground. Not just after it started, before the foreground was looked at again.
            if !session.integrated, CommandNames.isShell(session.processName), Date().timeIntervalSince(agent.since) > 3 {
                session.agent = nil
            }
            return
        }
        let program = session.running.map { CommandNames.program(of: $0.command) } ?? session.processName
        guard preferences.showAgentStatus, session.exitStatus == nil, preferences.isAgent(program) else {
            if session.agent != nil { session.agent = nil }
            return
        }
        let busy = Date().timeIntervalSince(lastOutput) < 2
        let status: AgentActivity.Status = busy ? .working : .ready
        guard session.agent?.status != status || session.agent?.agent != program else { return }
        session.agent = AgentActivity(agent: program, status: status, reported: false)
    }

    // MARK: - Bell & attention

    func handleBell() {
        let reaction = preferences.attentionPolicy.reactionToBell(paneInFront: host?.isInFront(self) ?? false)
        perform(reaction, title: "Bell in \(session.title)", body: session.abbreviatedDirectory)
    }

    private func perform(_ reaction: AttentionPolicy.Reaction, title: String, body: String) {
        if reaction.indicator { showBellIndicator() }
        if reaction.markForAttention {
            // Already waiting for the user: one notification and one ring is enough.
            guard !session.needsAttention else { return }
            session.needsAttention = true
            environment.coordinator?.attentionDidChange()
            if reaction.notify {
                environment.notifier.post(id: session.id.uuidString, title: title, body: body)
                if !NSApp.isActive { NSApp.requestUserAttention(.informationalRequest) }
            }
        }
        if let sound = reaction.sound { environment.sounds.play(sound) }
    }

    /// The pane came to the front: clear anything that was waiting for the user.
    func didComeToFront() {
        if session.unseenOutput { session.unseenOutput = false }
        if session.agent?.status == .finished { session.agent?.acknowledge() }
        guard session.needsAttention else { return }
        session.needsAttention = false
        environment.notifier.clear(id: session.id.uuidString)
        environment.coordinator?.attentionDidChange()
    }

    private func showBellIndicator() {
        let caret = terminal.firstRect(forCharacterRange: NSRange(location: 0, length: 0), actualRange: nil)
        let overlay = view.overlay
        if let window = view.window, caret != .zero {
            let local = overlay.convert(window.convertFromScreen(caret), from: nil)
            let y = overlay.isFlipped ? local.minY : overlay.bounds.height - local.maxY
            session.alertAnchor = CGPoint(x: local.midX, y: max(16, y - 4))
        } else {
            session.alertAnchor = CGPoint(x: overlay.bounds.width - 24, y: 24)
        }
        let token = UUID()
        session.alertToken = token
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.session.alertToken == token else { return }
                self.session.alertToken = nil
            }
        }
    }

    // MARK: - Context menu

    /// The pane's context menu, for a right-click at `point` (window coordinates) when there is one.
    func contextMenu(at point: NSPoint? = nil) -> NSMenu {
        let menu = NSMenu(title: "Pane")
        let selection = terminal.getSelection() ?? ""
        let canPaste = NSPasteboard.general.string(forType: .string) != nil
        let directory = session.directory

        menu.addItem(ClosureMenuItem("Cut", key: "x", image: "scissors", enabled: hasCommandLineSelection) { [weak self] in
            self?.cutCommandLineSelection()
        })
        menu.addItem(ClosureMenuItem("Copy", key: "c", image: "doc.on.doc", enabled: !selection.isEmpty) { [weak self] in
            self?.terminal.copy(self as Any)
        })
        menu.addItem(ClosureMenuItem("Paste", key: "v", image: "doc.on.clipboard", enabled: canPaste) { [weak self] in
            self?.terminal.paste(self as Any)
        })
        menu.addItem(ClosureMenuItem("Select All", key: "a") { [weak self] in
            self?.terminal.selectAll()
        })
        let output = point.flatMap(outputRange(at:)) ?? lastOutputRange
        menu.addItem(ClosureMenuItem("Copy Output", image: "doc.on.doc.fill", enabled: output != nil) { [weak self] in
            if let output { self?.copyOutput(output) }
        })
        menu.addItem(ClosureMenuItem("Select Output", image: "text.line.first.and.arrowtriangle.forward", enabled: output != nil) { [weak self] in
            if let output { self?.selectOutput(output) }
        })
        // The command right-clicked, or else the newest with output to fold.
        if let unfoldable = point.flatMap({ foldTarget(folded: true, at: $0) }) {
            menu.addItem(ClosureMenuItem("Unfold Output", key: "]", modifiers: [.command, .option], image: "chevron.down",
                                         enabled: canFoldNow) { [weak self] in
                self?.unfold(unfoldable)
            })
        } else {
            let foldable = point.map { foldTarget(folded: false, at: $0) } ?? foldTarget(folded: false)
            menu.addItem(ClosureMenuItem("Fold Output", key: "[", modifiers: [.command, .option], image: "chevron.right",
                                         enabled: foldable != nil && canFoldNow) { [weak self] in
                if let foldable { self?.fold(foldable) }
            })
        }
        if preferences.explainFailures, let explainer = environment.explainer,
           let entry = finishedEntry(at: point), FailureReport(entry: entry, output: nil) != nil {
            menu.addItem(ClosureMenuItem("Explain Failure", image: "sparkles", enabled: explainer.availability == .available) { [weak self] in
                guard let self else { return }
                self.host?.explainFailure(of: entry, in: self)
            })
        }
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem("Split Left", key: String(Character(UnicodeScalar(NSLeftArrowFunctionKey)!)),
                                     modifiers: [.command, .control], image: "rectangle.lefthalf.inset.filled") { [weak self] in
            guard let self else { return }
            self.host?.split(self, axis: .horizontal, before: true)
        })
        menu.addItem(ClosureMenuItem("Split Right", key: "d", image: "rectangle.righthalf.inset.filled") { [weak self] in
            guard let self else { return }
            self.host?.split(self, axis: .horizontal, before: false)
        })
        menu.addItem(ClosureMenuItem("Split Up", key: String(Character(UnicodeScalar(NSUpArrowFunctionKey)!)),
                                     modifiers: [.command, .control], image: "rectangle.tophalf.inset.filled") { [weak self] in
            guard let self else { return }
            self.host?.split(self, axis: .vertical, before: true)
        })
        menu.addItem(ClosureMenuItem("Split Down", key: "d", modifiers: [.command, .shift], image: "rectangle.bottomhalf.inset.filled") { [weak self] in
            guard let self else { return }
            self.host?.split(self, axis: .vertical, before: false)
        })
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem("Find…", key: "f", image: "magnifyingglass") { [weak self] in
            let item = NSMenuItem()
            item.tag = Int(NSFindPanelAction.showFindPanel.rawValue)
            self?.terminal.performFindPanelAction(item)
        })
        menu.addItem(ClosureMenuItem("Find in All Panes…", key: "f", modifiers: [.command, .shift],
                                     image: "rectangle.and.text.magnifyingglass") { [weak self] in
            guard let self else { return }
            self.host?.findInAllPanes(from: self)
        })
        menu.addItem(ClosureMenuItem("Clear Buffer", key: "k", image: "eraser") { [weak self] in
            self?.clearBuffer()
        })
        menu.addItem(ClosureMenuItem("Restart Shell", image: "arrow.clockwise") { [weak self] in
            self?.restart()
        })
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem("Open in Finder", image: "folder", enabled: !directory.isEmpty) {
            NSWorkspace.shared.open(URL(fileURLWithPath: directory))
        })
        menu.addItem(ClosureMenuItem("Copy Path", image: "link", enabled: !directory.isEmpty) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(directory, forType: .string)
        })
        let clicked = point.map { NSRect(x: $0.x, y: $0.y, width: 1, height: 1) }
        menu.addItem(ClosureMenuItem("Switch Branch…", key: "b", modifiers: [.command, .shift], image: "arrow.triangle.branch",
                                     enabled: session.gitBranch != nil) { [weak self] in
            guard let self else { return }
            self.showBranchPicker(at: self.promptBranchFrame() ?? clicked)
        })
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem("Close Pane", key: "w", image: "xmark") { [weak self] in
            guard let self else { return }
            self.host?.requestClose(self)
        })
        return menu
    }

    // MARK: - Preferences & view actions

    func applyPreferences() {
        if session.theme != theme { session.theme = theme }
        if CGFloat(preferences.fontSize) != baseFontSize {
            fontSize = max(7, fontSize + CGFloat(preferences.fontSize) - baseFontSize)
            baseFontSize = CGFloat(preferences.fontSize)
        }
        let font = preferences.font(size: fontSize)
        if terminal.font != font { terminal.font = font }
        terminal.nativeForegroundColor = theme.foreground
        terminal.nativeBackgroundColor = theme.background
        terminal.backgroundOpacity = 0
        terminal.caretColor = theme.accent
        terminal.caretTextColor = theme.background
        terminal.selectedTextBackgroundColor = theme.selection
        terminal.installColors(theme.terminalPalette)
        terminal.optionAsMetaKey = preferences.optionAsMeta
        terminal.scrollSensitivity = CGFloat(preferences.scrollSpeed)
        view.apply(theme: theme, scanlines: preferences.scanlines)
        refreshCommandSeparators()
    }

    func changeFontSize(by delta: CGFloat) {
        fontSize = min(72, max(7, fontSize + delta))
        applyPreferences()
    }

    func resetFontSize() {
        fontSize = CGFloat(preferences.fontSize)
        applyPreferences()
    }

    func clearBuffer() {
        if let end = newestBlockEnd { captureFinishedOutput(end: end) }
        timeline.forgetBlocks()
        terminal.feed(text: "\u{1b}[H\u{1b}[2J\u{1b}[3J")
        terminal.send(txt: "\u{0c}")
    }

    // MARK: - LocalProcessTerminalViewDelegate

    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {
        rowsMayHaveMoved = true
        waitingPromptRow = nil
        view.finder.contentChanged()
        refreshCommandSeparators()
    }

    func setTerminalTitle(source: LocalProcessTerminalView, title: String) {}

    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        guard let directory, let url = URL(string: directory), url.isFileURL else { return }
        let path = url.path(percentEncoded: false)
        guard path != session.directory else { return }
        session.directory = path
        refreshGitBranch()
        refreshProject()
    }

    func processTerminated(source: TerminalView, exitCode: Int32?) {
        guard !isShutDown else { return }
        timer?.invalidate()
        session.running = nil
        timeline.abandonRunning()
        setListeningPorts([])
        if preferences.exitBehavior.closesPane(exitCode: exitCode) {
            host?.paneDidFinish(self)
            return
        }
        session.exitStatus = .init(code: exitCode)
        view.setExitBannerVisible(true)
        if !ExitBehavior.closeIfClean.closesPane(exitCode: exitCode) { environment.sounds.play(.exit) }
    }

    func processFailedToStart(source: TerminalView, error: LocalProcessError) {
        Log.pane.error("Shell failed to start: \(String(describing: error), privacy: .public)")
        timer?.invalidate()
        session.exitStatus = .init(code: nil)
        view.setExitBannerVisible(true)
    }
}

extension Sequence where Element == Pane {
    /// What closing these panes would terminate, with what's listening looked at afresh.
    @MainActor var running: Pane.Running {
        var running = Pane.Running()
        for pane in self {
            let programs = pane.runningPrograms
            for program in programs where !running.programs.contains(program) { running.programs.append(program) }
            guard !programs.isEmpty else { continue }
            pane.refreshListeningPorts()
            for port in pane.session.listeningPorts where !running.ports.contains(where: { $0.port == port.port }) {
                running.ports.append(port)
            }
        }
        return running
    }
}
