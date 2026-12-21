import AppKit
import SwiftUI
import Combine
import CodecCore

/// A Codec window: a tab bar, the selected tab's panes, a status bar and the command palette.
final class TerminalWindowController: NSWindowController, NSWindowDelegate, NSMenuItemValidation, PaneHost {
    let model = WindowModel()
    var onClose: ((TerminalWindowController) -> Void)?
    /// Called when something worth saving changed: tabs, splits, directories, the window's frame.
    var onStateChange: (() -> Void)?

    let environment: AppEnvironment
    private var preferences: Preferences { environment.preferences }
    private let backdrop = NSVisualEffectView()
    private let tint = NSView()
    let paneContainer = NSView()
    private(set) var tabBar: PassthroughHostingView<TabBar>!
    private(set) var statusBar: PassthroughHostingView<StatusBar>!
    private(set) var palette: PassthroughHostingView<AnyView>!
    private var installedTab: TerminalTab?
    private var installedLayout: SplitLayout<Pane>?
    private var tabObservers: [UUID: AnyCancellable] = [:]
    private var cancellables: Set<AnyCancellable> = []
    private var firstResponderObservation: NSKeyValueObservation?
    let fileTree: FileTreeModel
    private(set) var sidebar: FileTreeSidebar!
    private var sidebarWidth: NSLayoutConstraint!
    private var focusedDirectory: AnyCancellable?
    private weak var followedPane: Pane?
    let editor = EditorModel()
    private(set) var editorPanel: EditorPanel!
    private var editorWidth: NSLayoutConstraint!
    private static let editorWidthKey = "EditorWidth"
    private static let fileTreeVisibleKey = "FileTreeVisible"
    private static let fileTreeWidthKey = "FileTreeWidth"
    private(set) var timelineSidebar: CommandTimelineSidebar!
    private var timelineWidthConstraint: NSLayoutConstraint!
    private static let timelineVisibleKey = "CommandsVisible"
    /// The right sidebar: the Commands and Ports tabs above the pane's commands or what's listening.
    private let inspector = NSView()
    private var inspectorBar: NSHostingView<InspectorBar>!
    private(set) var portsSidebar: PortsSidebar!
    let ports: PortsModel
    private static let inspectorTabKey = "InspectorTab"
    let intel: IntelLibrary
    private(set) var intelSidebar: IntelSidebar!
    /// The left sidebar: the Files and Intel tabs above the file tree or the Intel list.
    private let navigator = NSView()
    private var navigatorBar: NSHostingView<NavigatorBar>!
    private static let navigatorTabKey = "NavigatorTab"
    private static let timelineWidthKey = "CommandsWidth"

    /// A window with one tab in `directory`, or, given `saved`, the tabs and splits it describes, with
    /// the panes' kept contents `contents` finds by name.
    init(directory: String?, environment: AppEnvironment, restoring saved: SavedWindow? = nil,
         contents: @escaping (String) -> SavedPaneContents? = { _ in nil }) {
        self.environment = environment
        fileTree = FileTreeModel(defaults: environment.preferences.stateDefaults)
        intel = IntelLibrary(personalFolder: environment.intelFolder)
        ports = PortsModel(directory: environment.panes)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: Self.defaultSize(font: environment.preferences.font())),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isOpaque = false
        window.backgroundColor = .clear
        window.tabbingMode = .disallowed
        window.minSize = NSSize(width: 520, height: 280)
        window.isReleasedWhenClosed = false
        window.collectionBehavior.insert(.fullScreenPrimary)
        // An empty compact toolbar gives the title bar the tab bar's height, so the system keeps the
        // traffic lights centered on it.
        window.toolbar = NSToolbar(identifier: "codec.titlebar")
        window.toolbarStyle = .unifiedCompact
        window.titlebarSeparatorStyle = .none
        super.init(window: window)
        window.delegate = self

        buildContent()
        applyPreferences()
        observeEnvironment()
        if saved.map({ restore($0, contents: contents) }) != true { addTab(directory: directory) }
        observeState()
        model.navigatorTab = preferences.stateDefaults.string(forKey: Self.navigatorTabKey).flatMap(NavigatorTab.init) ?? .files
        setNavigatorVisible(preferences.stateDefaults.bool(forKey: Self.fileTreeVisibleKey))
        model.inspectorTab = preferences.stateDefaults.string(forKey: Self.inspectorTabKey).flatMap(InspectorTab.init) ?? .commands
        setInspectorVisible(preferences.stateDefaults.bool(forKey: Self.timelineVisibleKey))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// Roughly 110 × 32 cells.
    private static func defaultSize(font: NSFont) -> NSSize {
        let cell = ("W" as NSString).size(withAttributes: [.font: font])
        let lineHeight = ceil(font.ascender - font.descender + font.leading)
        return NSSize(width: ceil(cell.width * 110) + 40,
                      height: lineHeight * 32 + TabBar.height + StatusBar.height + 20)
    }

    // MARK: - Layout

    private func buildContent() {
        let content = NSView()
        backdrop.material = .underWindowBackground
        backdrop.blendingMode = .behindWindow
        backdrop.state = .active
        tint.wantsLayer = true

        tabBar = PassthroughHostingView(rootView: TabBar(
            model: model,
            preferences: preferences,
            actions: TabBarActions(
                select: { [weak self] in self?.select($0) },
                close: { [weak self] in self?.requestClose(tab: $0) },
                move: { [weak self] in self?.move($0, to: $1) },
                newTab: { [weak self] in self?.newTab(nil) },
                showPalette: { [weak self] in self?.showCommandPalette(nil) },
                toggleFileTree: { [weak self] in
                    guard let self else { return }
                    self.setNavigatorVisible(!self.model.fileTreeVisible)
                },
                toggleTimeline: { [weak self] in
                    guard let self else { return }
                    self.setInspectorVisible(!self.model.timelineVisible)
                },
                beginRenaming: { [weak self] in self?.beginRenaming($0) },
                finishRenaming: { [weak self] in self?.finishRenaming($0, to: $1) },
                saveAsLayout: { [weak self] in self?.showLayoutSaver(for: $0) })))
        tabBar.movesWindow = false
        statusBar = PassthroughHostingView(rootView: StatusBar(
            model: model, preferences: preferences, monitor: environment.systemMonitor, explainer: environment.explainer,
            explain: { [weak self] pane in self?.explainLastFailure(in: pane) }))
        palette = PassthroughHostingView(rootView: AnyView(EmptyView()))
        palette.capturesMouse = false
        sidebar = FileTreeSidebar(model: fileTree, theme: theme)
        sidebar.actions = fileTreeActions()
        sidebar.onResize = { [weak self] width in self?.resizeFileTree(to: width) }
        intelSidebar = IntelSidebar(library: intel, theme: theme, defaults: preferences.stateDefaults)
        intelSidebar.actions = intelActions()
        intelSidebar.onResize = { [weak self] width in self?.resizeFileTree(to: width) }
        navigatorBar = NSHostingView(rootView: NavigatorBar(model: model, theme: theme, select: { _ in }))
        navigatorBar.rootView = makeNavigatorBar()
        for view in [navigatorBar!, sidebar!, intelSidebar!] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            navigator.addSubview(view)
        }
        let below: [NSLayoutConstraint] = [sidebar!, intelSidebar!].flatMap { view -> [NSLayoutConstraint] in [
            view.topAnchor.constraint(equalTo: navigatorBar.bottomAnchor),
            view.leadingAnchor.constraint(equalTo: navigator.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: navigator.trailingAnchor),
            view.bottomAnchor.constraint(equalTo: navigator.bottomAnchor),
        ] }
        NSLayoutConstraint.activate(below + [
            navigatorBar.topAnchor.constraint(equalTo: navigator.topAnchor),
            navigatorBar.leadingAnchor.constraint(equalTo: navigator.leadingAnchor),
            navigatorBar.trailingAnchor.constraint(equalTo: navigator.trailingAnchor),
            navigatorBar.heightAnchor.constraint(equalToConstant: 30),
        ])
        navigator.isHidden = true
        sidebar.isHidden = true
        intelSidebar.isHidden = true
        let storedWidth = preferences.stateDefaults.double(forKey: Self.fileTreeWidthKey)
        sidebarWidth = navigator.widthAnchor.constraint(equalToConstant: 0)
        fileTreeWidth = storedWidth > 0 ? min(max(CGFloat(storedWidth), FileTreeSidebar.widthRange.lowerBound), FileTreeSidebar.widthRange.upperBound) : FileTreeSidebar.defaultWidth

        timelineSidebar = CommandTimelineSidebar(theme: theme, codeFont: preferences.font())
        timelineSidebar.onResize = { [weak self] width in self?.resizeTimeline(to: width) }
        timelineSidebar.onSaveToIntel = { [weak self] entry, pane in self?.saveToIntel(entry, from: pane) }
        timelineSidebar.places = { [weak self] in self?.panePlaces() ?? [] }
        timelineSidebar.onGoToCommand = { [weak self] entry, pane, filter in
            self?.goToCommand(entry, in: pane, filter: filter) ?? false
        }
        timelineSidebar.explainer = { [weak self] in
            guard let self, self.preferences.explainFailures else { return nil }
            return self.environment.explainer
        }
        timelineSidebar.isHidden = true
        ports.host = self
        portsSidebar = PortsSidebar(model: ports, theme: theme)
        portsSidebar.onResize = { [weak self] width in self?.resizeTimeline(to: width) }
        portsSidebar.isHidden = true
        inspectorBar = NSHostingView(rootView: InspectorBar(model: model, theme: theme, select: { _ in }))
        inspectorBar.rootView = makeInspectorBar()
        for view in [inspectorBar!, timelineSidebar!, portsSidebar!] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            inspector.addSubview(view)
        }
        let underTheBar: [NSLayoutConstraint] = [timelineSidebar!, portsSidebar!].flatMap { view -> [NSLayoutConstraint] in [
            view.topAnchor.constraint(equalTo: inspectorBar.bottomAnchor),
            view.leadingAnchor.constraint(equalTo: inspector.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: inspector.trailingAnchor),
            view.bottomAnchor.constraint(equalTo: inspector.bottomAnchor),
        ] }
        NSLayoutConstraint.activate(underTheBar + [
            inspectorBar.topAnchor.constraint(equalTo: inspector.topAnchor),
            inspectorBar.leadingAnchor.constraint(equalTo: inspector.leadingAnchor),
            inspectorBar.trailingAnchor.constraint(equalTo: inspector.trailingAnchor),
            inspectorBar.heightAnchor.constraint(equalToConstant: 30),
        ])
        inspector.isHidden = true
        timelineWidthConstraint = inspector.widthAnchor.constraint(equalToConstant: 0)
        let storedTimelineWidth = preferences.stateDefaults.double(forKey: Self.timelineWidthKey)
        timelineWidth = storedTimelineWidth > 0
            ? min(max(CGFloat(storedTimelineWidth), CommandTimelineSidebar.widthRange.lowerBound), CommandTimelineSidebar.widthRange.upperBound)
            : CommandTimelineSidebar.defaultWidth

        editorPanel = EditorPanel(model: editor, theme: theme, font: preferences.font())
        editorPanel.openFile = { [weak self] url in self?.openFile(url, pin: true, focus: false) }
        editorPanel.runCode = { [weak self] code, run in self?.runFromDocument(code, run: run) }
        editorPanel.onResize = { [weak self] width in self?.resizeEditor(to: width) }
        editorPanel.isHidden = true
        editorWidth = editorPanel.widthAnchor.constraint(equalToConstant: 0)
        editor.confirmClose = { [weak self] document, done in self?.confirmClosing(document, then: done) ?? done(true) }

        for view in [backdrop, tint, tabBar!, navigator, editorPanel!, paneContainer, inspector, statusBar!, palette!] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        // Built in parts with explicit types: as one expression, it takes the type checker too long.
        let filling: [NSLayoutConstraint] = backdrop.constraintsFilling(content) + tint.constraintsFilling(content)
            + palette.constraintsFilling(content)
        let commands: [NSLayoutConstraint] = [
            inspector.topAnchor.constraint(equalTo: tabBar.bottomAnchor),
            inspector.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            inspector.bottomAnchor.constraint(equalTo: statusBar.topAnchor),
            timelineWidthConstraint,
        ]
        NSLayoutConstraint.activate(filling + commands)
        NSLayoutConstraint.activate([
            tabBar.topAnchor.constraint(equalTo: content.topAnchor),
            tabBar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            tabBar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            tabBar.heightAnchor.constraint(equalToConstant: TabBar.height),
            navigator.topAnchor.constraint(equalTo: tabBar.bottomAnchor),
            navigator.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            navigator.bottomAnchor.constraint(equalTo: statusBar.topAnchor),
            sidebarWidth,
            paneContainer.topAnchor.constraint(equalTo: tabBar.bottomAnchor),
            editorPanel.topAnchor.constraint(equalTo: tabBar.bottomAnchor),
            editorPanel.leadingAnchor.constraint(equalTo: navigator.trailingAnchor),
            editorPanel.bottomAnchor.constraint(equalTo: statusBar.topAnchor),
            editorWidth,
            paneContainer.leadingAnchor.constraint(equalTo: editorPanel.trailingAnchor),
            paneContainer.trailingAnchor.constraint(equalTo: inspector.leadingAnchor),
            paneContainer.bottomAnchor.constraint(equalTo: statusBar.topAnchor),
            statusBar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            statusBar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            statusBar.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            statusBar.heightAnchor.constraint(equalToConstant: StatusBar.height),
        ])
        window?.contentView = content
    }

    private func observeEnvironment() {
        NotificationCenter.default.publisher(for: Preferences.didChange, object: preferences)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.applyPreferences() } }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.focusedPaneCameToFront() } }
            .store(in: &cancellables)
        editor.$documents
            .map(\.isEmpty)
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.updateEditorVisibility() } }
            .store(in: &cancellables)
        firstResponderObservation = window?.observe(\.firstResponder, options: [.new]) { [weak self] window, _ in
            MainActor.assumeIsolated { self?.firstResponderChanged(window.firstResponder) }
        }
    }

    /// The window's theme: the one the focused pane's project asks for, or else the one in Settings.
    var theme: CodecTheme { focusedPane?.project.theme ?? preferences.theme }

    private func applyPreferences() {
        // Projects' settings may have been turned on or off.
        allPanes.forEach { $0.refreshProject() }
        applyTheme()
        installSelectedTab(force: true)
    }

    /// Follows the focused pane's project, as focus moves or its settings change.
    private func followProjectTheme() {
        if model.theme != theme { applyTheme() }
    }

    func projectThemeDidChange(_ pane: Pane) {
        if pane === focusedPane { followProjectTheme() }
    }

    private func applyTheme() {
        let theme = theme
        model.theme = theme
        window?.appearance = theme.appearance
        backdrop.isHidden = !preferences.blur
        tint.layer?.backgroundColor = theme.background.withAlphaComponent(preferences.blur ? preferences.opacity : 1).cgColor
        sidebar?.applyTheme(theme)
        intelSidebar?.applyTheme(theme)
        if navigatorBar != nil { navigatorBar.rootView = makeNavigatorBar() }
        timelineSidebar?.apply(theme: theme, codeFont: preferences.font())
        portsSidebar?.apply(theme: theme)
        if inspectorBar != nil { inspectorBar.rootView = makeInspectorBar() }
        editorPanel?.apply(theme: theme, font: preferences.font())
        for pane in allPanes {
            pane.setWindowTheme(theme)
            pane.applyPreferences()
        }
        // The splits stay as they are: this may be on the way to a click in one of their panes.
        func recolor(_ view: NSView) {
            guard let split = view as? PaneSplitView else { return }
            split.divider = theme.divider
            split.needsDisplay = true
            split.arrangedSubviews.forEach(recolor)
        }
        paneContainer.subviews.forEach(recolor)
    }

    /// Puts the selected tab's panes in the window, rebuilding the view tree if the layout changed.
    private func installSelectedTab(force: Bool = false) {
        guard let tab = model.selected else { return }
        let layoutChanged = tab !== installedTab || installedLayout.map { !$0.isSameShape(as: tab.layout) } ?? true
        if force || layoutChanged {
            paneContainer.subviews.forEach { $0.removeFromSuperview() }
            let root = tab.makeView(divider: theme.divider)
            root.translatesAutoresizingMaskIntoConstraints = false
            paneContainer.addSubview(root)
            NSLayoutConstraint.activate(root.constraintsFilling(paneContainer))
            installedTab = tab
            installedLayout = tab.layout
            NotificationCenter.default.post(name: CommandTimelineSidebar.panesDidChange, object: self)
        }
        updatePaneFocus()
    }

    /// Dims inactive panes and gives the focused one the keyboard.
    private func updatePaneFocus() {
        guard let tab = model.selected else { return }
        followProjectTheme()
        let dim = preferences.dimInactivePanes && tab.panes.count > 1
        for pane in tab.panes {
            pane.view.setDimmed(dim && pane !== tab.focused)
        }
        if !model.paletteOpen, model.renamingTabID == nil,
           let window, window.firstResponder !== tab.focused.view.preferredResponder {
            window.makeFirstResponder(tab.focused.view.preferredResponder)
        }
        focusedPaneCameToFront()
        updateWindowTitle()
        followFocusedDirectory()
        if model.timelineVisible, model.inspectorTab == .commands { timelineSidebar.follow(focusedPane) }
    }

    private func updateWindowTitle() {
        guard let window, let title = model.selected?.title, window.title != title else { return }
        window.title = title
    }

    private func focusedPaneCameToFront() {
        guard let pane = focusedPane, isInFront(pane) else { return }
        pane.didComeToFront()
    }

    private func firstResponderChanged(_ responder: NSResponder?) {
        guard let view = responder as? NSView, let tab = model.selected,
              let pane = tab.panes.first(where: { view.isDescendant(of: $0.view) }),
              pane !== tab.focused else { return }
        tab.focus(pane)
    }

    // MARK: - File tree

    private var fileTreeWidth: CGFloat = FileTreeSidebar.defaultWidth

    /// Shows the file tree, or hides the left sidebar.
    func setFileTreeVisible(_ visible: Bool) {
        setNavigatorVisible(visible, tab: visible ? .files : nil)
    }

    /// Shows or hides the left sidebar, on `tab` when given or the tab it was on.
    func setNavigatorVisible(_ visible: Bool, tab: NavigatorTab? = nil) {
        let previous = model.navigatorTab
        if let tab {
            model.navigatorTab = tab
            preferences.stateDefaults.set(tab.rawValue, forKey: Self.navigatorTabKey)
        }
        let shown = visible ? model.navigatorTab : nil
        // Before hiding it: AppKit would leave the keyboard with the window, not the terminal.
        if !visible || shown != previous { giveTerminalTheKeyboard(ifIn: previous == .files ? sidebar : intelSidebar) }
        model.fileTreeVisible = visible
        preferences.stateDefaults.set(visible, forKey: Self.fileTreeVisibleKey)
        navigator.isHidden = !visible
        sidebar.isHidden = shown != .files
        intelSidebar.isHidden = shown != .intel
        sidebarWidth.constant = visible ? fileTreeWidth : 0
        if shown == .files, let pane = focusedPane { fileTree.follow(pane.session.directory) }
        fileTree.isActive = shown == .files
        if shown == .files, let directory = fileTree.currentDirectory { sidebar.reveal(directory) }
        if shown == .intel, let pane = focusedPane { intel.follow(pane.session.directory) }
        intel.isActive = shown == .intel
        // Now, rather than when the library's change reaches it, so it never shows empty.
        if shown == .intel { intelSidebar.reload() }
    }

    private func makeNavigatorBar() -> NavigatorBar {
        NavigatorBar(model: model, theme: theme) { [weak self] tab in
            guard let self else { return }
            self.setNavigatorVisible(true, tab: tab)
            self.focusNavigator()
        }
    }

    /// Puts the keyboard on the left sidebar's tab.
    private func focusNavigator() {
        window?.layoutIfNeeded()
        switch model.navigatorTab {
        case .files: window?.makeFirstResponder(sidebar.outline)
        case .intel: intelSidebar.focusList()
        }
    }

    /// Gives the terminal the keyboard if `view` has it.
    private func giveTerminalTheKeyboard(ifIn view: NSView) {
        guard let window, let responder = window.firstResponder as? NSView, responder.isDescendant(of: view) else { return }
        focusTerminal()
    }

    private func resizeFileTree(to width: CGFloat) {
        // Leave the terminal room for a usable number of columns.
        let maximum = min(FileTreeSidebar.widthRange.upperBound, (window?.frame.width ?? 1000) - 320)
        fileTreeWidth = min(max(width, FileTreeSidebar.widthRange.lowerBound), max(maximum, FileTreeSidebar.widthRange.lowerBound))
        sidebarWidth.constant = fileTreeWidth
        preferences.stateDefaults.set(Double(fileTreeWidth), forKey: Self.fileTreeWidthKey)
    }

    // MARK: - Intel

    private func intelActions() -> IntelActions {
        IntelActions(
            run: { [weak self] entry in self?.showIntelRun(entry) },
            open: { [weak self] entry in self?.openFile(entry.url, pin: true, focus: false) },
            edit: { [weak self] entry in self?.showIntelEditor(entry.item, source: entry.source, replacing: entry) },
            openFile: { [weak self] entry in
                guard let self else { return }
                self.openFile(entry.url, pin: true, focus: true)
                self.editor.selected?.mode = .source
            },
            create: { [weak self] kind, source, folder in self?.newIntel(kind, source: source, folder: folder) },
            openLayout: { [weak self] layout in self?.openLayout(layout) },
            openURL: { [weak self] url in self?.openFile(url, pin: true, focus: true) },
            focusTerminal: { [weak self] in self?.focusTerminal() })
    }

    /// Starts a new script or document, in the user's own Intel or, given, a folder of either library.
    func newIntel(_ kind: IntelItem.Kind, source: IntelLibrary.Source = .personal, folder: String = "") {
        if let pane = focusedPane { intel.follow(pane.session.directory) }
        showIntelEditor(IntelItem(kind: kind, title: ""), source: source, folder: folder, replacing: nil)
    }

    /// Saves a command from the Commands sidebar as a script.
    func saveToIntel(_ entry: TimelineEntry, from pane: Pane?) {
        intel.follow(entry.directory)
        showIntelEditor(.script(title: "", command: entry.command), source: .personal, replacing: nil,
                        branch: pane?.session.gitBranch)
    }

    private(set) var isShowingOverlayForm = false

    /// Shows a form over the window, as the history search is.
    func showOverlayForm(_ form: some View) {
        if model.paletteOpen { hideCommandPalette() }
        model.paletteOpen = true
        isShowingOverlayForm = true
        palette.rootView = AnyView(
            ZStack(alignment: .top) {
                Color.black.opacity(0.001)
                    .onTapGesture { [weak self] in self?.hideCommandPalette() }
                form
                    .glassEffect(.regular, in: .rect(cornerRadius: 18))
                    .shadow(color: .black.opacity(0.3), radius: 30, y: 12)
                    .padding(.top, TabBar.height + 36)
            })
        palette.capturesMouse = true
        watchOverlayKeys()
        focusSearchField(in: palette)
    }

    /// A script's form: fill in its variables, then run or insert it in the focused pane.
    func showIntelRun(_ entry: IntelLibrary.Entry) {
        let pane = focusedPane
        showOverlayForm(IntelRunView(
            item: entry.item, theme: theme, codeFont: preferences.font(), canInsert: pane?.isAtCommandLine ?? false,
            insert: { [weak self, weak pane] command in
                self?.hideCommandPalette()
                pane?.replaceCommandLine(with: command, run: false)
            },
            run: { [weak self, weak pane] command in
                self?.hideCommandPalette()
                pane?.replaceCommandLine(with: command, run: true)
            },
            edit: { [weak self] in self?.showIntelEditor(entry.item, source: entry.source, replacing: entry) },
            dismiss: { [weak self] in self?.hideCommandPalette() }))
    }

    /// The form to save, create or edit an item.
    func showIntelEditor(_ item: IntelItem, source: IntelLibrary.Source, folder: String? = nil,
                         replacing existing: IntelLibrary.Entry?, branch: String? = nil) {
        intel.reload()
        let folders = { (source: IntelLibrary.Source) in self.intel.folders(in: source).map(\.path) }
        showOverlayForm(IntelEditView(
            item: item, source: source, folder: folder ?? existing?.folder ?? "", isNew: existing == nil, theme: theme,
            projectName: intel.projectName, folders: [.personal: folders(.personal), .project: folders(.project)],
            branch: branch ?? focusedPane?.session.gitBranch,
            save: { [weak self] item, source, folder in
                guard let self else { return nil }
                do {
                    let url = try self.intel.save(item, to: source, folder: folder, replacing: existing)
                    self.hideCommandPalette()
                    if item.kind == .doc, existing == nil {
                        self.openFile(url, pin: true, focus: true)
                        self.editor.selected?.mode = .split
                    }
                    return nil
                } catch {
                    return "Couldn’t save: \(error.localizedDescription)"
                }
            },
            cancel: { [weak self] in self?.hideCommandPalette() }))
    }

    /// Puts `command` on the focused pane's command line, for you to run, and brings the window to the
    /// front. False when that pane's shell isn't at its prompt.
    func typeCommand(_ command: String) -> Bool {
        guard let pane = focusedPane, pane.replaceCommandLine(with: command, run: false) else { return false }
        window?.makeKeyAndOrderFront(nil)
        focusTerminal()
        return true
    }

    /// Runs `command` in a new tab, or in the focused pane of a window that's just opened, as soon as
    /// its shell starts; brings the window to the front.
    func run(_ command: String, inNewTab: Bool = true) {
        if inNewTab { newTab(nil) }
        focusedPane?.terminal.send(txt: command + "\r")
        window?.makeKeyAndOrderFront(nil)
        focusTerminal()
    }

    /// Run or Insert on a code block in a Markdown document.
    private func runFromDocument(_ code: String, run: Bool) {
        guard let pane = focusedPane, pane.replaceCommandLine(with: code, run: run) else { return NSSound.beep() }
        focusTerminal()
    }

    // MARK: - Commands sidebar

    private var timelineWidth: CGFloat = CommandTimelineSidebar.defaultWidth

    /// Shows the Commands sidebar, or hides the right sidebar.
    func setTimelineVisible(_ visible: Bool) {
        setInspectorVisible(visible, tab: visible ? .commands : nil)
    }

    /// Shows or hides the right sidebar, on `tab` when given or the tab it was on.
    func setInspectorVisible(_ visible: Bool, tab: InspectorTab? = nil) {
        if let tab, tab != model.inspectorTab {
            model.inspectorTab = tab
            preferences.stateDefaults.set(tab.rawValue, forKey: Self.inspectorTabKey)
        }
        let shown = visible ? model.inspectorTab : nil
        // Before hiding it: AppKit would leave the keyboard with the window, not the terminal.
        if shown != .commands { giveTerminalTheKeyboard(ifIn: timelineSidebar) }
        if shown != .ports { giveTerminalTheKeyboard(ifIn: portsSidebar) }
        model.timelineVisible = visible
        preferences.stateDefaults.set(visible, forKey: Self.timelineVisibleKey)
        inspector.isHidden = !visible
        timelineSidebar.isHidden = shown != .commands
        portsSidebar.isHidden = shown != .ports
        timelineWidthConstraint.constant = visible ? fittingTimelineWidth : 0
        timelineSidebar.follow(shown == .commands ? focusedPane : nil)
        ports.isActive = shown == .ports
    }

    private func makeInspectorBar() -> InspectorBar {
        InspectorBar(model: model, theme: theme) { [weak self] tab in
            guard let self else { return }
            self.setInspectorVisible(true, tab: tab)
            if tab == .commands {
                self.window?.layoutIfNeeded()
                self.timelineSidebar.focusList()
            }
        }
    }

    /// The sidebar's width, narrower than the user made it when the window can't leave the terminal room
    /// beside it.
    private var fittingTimelineWidth: CGFloat {
        let available = (window?.contentView?.bounds.width ?? 1000) - sidebarWidth.constant - editorWidth.constant - 320
        return max(min(timelineWidth, available), CommandTimelineSidebar.widthRange.lowerBound)
    }

    private func resizeTimeline(to width: CGFloat) {
        let maximum = min(CommandTimelineSidebar.widthRange.upperBound, (window?.frame.width ?? 1000) - sidebarWidth.constant - 320)
        timelineWidth = min(max(width, CommandTimelineSidebar.widthRange.lowerBound), max(maximum, CommandTimelineSidebar.widthRange.lowerBound))
        timelineWidthConstraint.constant = timelineWidth
        preferences.stateDefaults.set(Double(timelineWidth), forKey: Self.timelineWidthKey)
    }

    /// ⇧⌘L: shows the Commands sidebar with the keyboard on it, or hides it.
    @objc func toggleCommandTimeline(_ sender: Any?) {
        if model.timelineVisible, model.inspectorTab == .commands { return setInspectorVisible(false) }
        setInspectorVisible(true, tab: .commands)
        window?.layoutIfNeeded()
        timelineSidebar.focusList()
    }

    /// ⇧⌘O: shows what's listening in every pane, or hides it when it's showing.
    @objc func togglePorts(_ sender: Any?) {
        if model.timelineVisible, model.inspectorTab == .ports { return setInspectorVisible(false) }
        setInspectorVisible(true, tab: .ports)
    }

    func findInAllPanes(from pane: Pane) {
        findInAllPanes(nil)
    }

    /// ⇧⌘F: the Commands sidebar, listing every pane's commands, with the keyboard in its filter.
    @objc func findInAllPanes(_ sender: Any?) {
        if !model.timelineVisible { setTimelineVisible(true) }
        window?.layoutIfNeeded()
        timelineSidebar.findInAllPanes()
    }

    /// Every window's panes, in order, with where each one is: the window when there are several, the
    /// tab, and the pane's place in it when it's split.
    func panePlaces() -> [CommandTimelineSidebar.PanePlace] {
        let windows = allWindows
        return windows.enumerated().flatMap { index, controller in
            controller.model.tabs.flatMap { tab in
                zip(tab.layout.leaves, tab.layout.placeNames).map { pane, place in
                    let window = windows.count > 1 ? "Window \(index + 1)" : nil
                    return CommandTimelineSidebar.PanePlace(
                        pane: pane, title: [window, tab.title, place].compactMap { $0 }.joined(separator: " › "))
                }
            }
        }
    }

    /// Every open window, this one included.
    private var allWindows: [TerminalWindowController] {
        let windows = environment.coordinator?.terminalWindows ?? []
        return windows.contains { $0 === self } ? windows : [self] + windows
    }

    /// Goes to a command found in All Panes: brings its window to the front, selects its tab and pane,
    /// scrolls to the line that matched and opens Find there with the same query, so ⌘G goes on to the
    /// next match. False when the command can't be gone to, as it's no longer in the scrollback.
    func goToCommand(_ entry: TimelineEntry, in pane: Pane, filter: TimelineFilter) -> Bool {
        guard entry.block != nil, !entry.fullScreen, !pane.isShutDown,
              let controller = allWindows.first(where: { $0.model.tabs.contains { $0.layout.contains(pane) } })
        else { return false }
        return controller.show(entry, in: pane, filter: filter)
    }

    private func show(_ entry: TimelineEntry, in pane: Pane, filter: TimelineFilter) -> Bool {
        guard let tab = model.tabs.first(where: { $0.layout.contains(pane) }) else { return false }
        if tab !== model.selected { select(tab) }
        tab.focus(pane)
        window?.makeKeyAndOrderFront(nil)
        window?.layoutIfNeeded()
        guard let row = pane.reveal(entry, matching: filter.expression) else { return false }
        if !filter.text.isEmpty { pane.view.finder.open(query: filter.text, options: filter.options, from: row) }
        return true
    }

    /// Keeps the tree on the focused pane's directory.
    private func followFocusedDirectory() {
        guard let pane = focusedPane, pane !== followedPane else { return }
        followedPane = pane
        focusedDirectory = pane.session.$directory
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] directory in
                MainActor.assumeIsolated {
                    self?.fileTree.follow(directory)
                    self?.intel.follow(directory)
                }
            }
    }

    private func focusTerminal() {
        guard let pane = focusedPane else { return }
        window?.makeFirstResponder(pane.view.preferredResponder)
    }

    private func fileTreeActions() -> FileTreeActions {
        FileTreeActions(
            preview: { [weak self] url in self?.openFile(url, pin: false, focus: false) },
            open: { [weak self] url in self?.openFile(url, pin: true, focus: true) },
            openInEditor: { [weak self] url in self?.openInEditor(url) },
            changeDirectory: { [weak self] url in
                guard let self else { return }
                if self.focusedPane?.runAtPrompt("cd " + ShellQuoting.quote(url.path)) == true {
                    self.focusTerminal()
                } else {
                    self.addTab(directory: url.path)
                }
            },
            openInNewTab: { [weak self] url in self?.addTab(directory: url.path) },
            insertPaths: { [weak self] urls in
                self?.focusedPane?.insertPaths(urls)
                self?.focusTerminal()
            },
            focusTerminal: { [weak self] in self?.focusTerminal() })
    }

    // MARK: - Editor

    /// Shows a file in the editor. Unpinned, it replaces the preview tab; focused, typing goes to it.
    func openFile(_ url: URL, pin: Bool, focus: Bool) {
        editor.open(url, pin: pin)
        updateEditorVisibility()
        editorPanel.update()
        if focus {
            window?.layoutIfNeeded()
            editorPanel.focus()
        }
    }

    private func updateEditorVisibility() {
        let visible = !editor.documents.isEmpty
        guard visible == editorPanel.isHidden else { return }
        if !visible, editorPanel.hasFocus { focusTerminal() }
        editorPanel.isHidden = !visible
        if visible {
            let stored = CGFloat(preferences.stateDefaults.double(forKey: Self.editorWidthKey))
            let available = (window?.contentView?.bounds.width ?? 1000) - sidebarWidth.constant - timelineWidthConstraint.constant
            editorWidth.constant = clampedEditorWidth(stored > 0 ? stored : available * 0.5)
        } else {
            editorWidth.constant = 0
        }
    }

    private func clampedEditorWidth(_ width: CGFloat) -> CGFloat {
        let available = (window?.contentView?.bounds.width ?? 1000) - sidebarWidth.constant - timelineWidthConstraint.constant
        return max(280, min(width, available - 320))
    }

    private func resizeEditor(to width: CGFloat) {
        editorWidth.constant = clampedEditorWidth(width)
        preferences.stateDefaults.set(Double(editorWidth.constant), forKey: Self.editorWidthKey)
    }

    /// Asks whether to save a file's changes before closing it.
    private func confirmClosing(_ document: EditorDocument, then done: @escaping (Bool) -> Void) {
        guard let window else { return done(true) }
        let alert = NSAlert()
        alert.messageText = "Save changes to “\(document.name)”?"
        alert.informativeText = "Your changes will be lost if you don’t save them."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Don’t Save")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            switch response {
            case .alertFirstButtonReturn: done(self?.save(document) ?? false)
            case .alertSecondButtonReturn: done(true)
            default: done(false)
            }
        }
    }

    /// Saves, telling the user when it fails. True when it worked.
    @discardableResult
    private func save(_ document: EditorDocument) -> Bool {
        do {
            try document.save()
            return true
        } catch {
            let alert = NSAlert(error: error)
            alert.messageText = "“\(document.name)” couldn’t be saved."
            if let window { alert.beginSheetModal(for: window) } else { alert.runModal() }
            return false
        }
    }

    var hasUnsavedFiles: Bool { editor.hasUnsavedChanges }

    @objc func saveDocument(_ sender: Any?) {
        guard let document = editor.selected, document.isEditable, document.kind != .otherEncoding else { return NSSound.beep() }
        save(document)
    }

    @objc func closeFile(_ sender: Any?) {
        guard let document = editor.selected else { return NSSound.beep() }
        let hadFocus = editorPanel.hasFocus
        editor.close(document) { [weak self] in
            guard let self else { return }
            self.updateEditorVisibility()
            self.editorPanel.update()
            guard hadFocus else { return }
            if self.editor.documents.isEmpty { self.focusTerminal() } else { self.editorPanel.focus() }
        }
    }

    @objc func toggleMarkdownPreview(_ sender: Any?) {
        guard let document = editor.selected, document.kind == .markdown else { return NSSound.beep() }
        document.mode = document.mode == .preview ? .source : .preview
        editorPanel.update()
    }

    private func showMarkdown(_ mode: EditorDocument.Mode) {
        guard let document = editor.selected, document.kind == .markdown else { return NSSound.beep() }
        document.mode = mode
        editorPanel.update()
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(saveDocument(_:)): return editor.selected.map { $0.isEditable && $0.kind != .otherEncoding } ?? false
        case #selector(closeFile(_:)): return editor.selected != nil
        case #selector(toggleMarkdownPreview(_:)): return editor.selected?.kind == .markdown
        case #selector(reopenClosedTab(_:)): return !environment.closedTabs.isEmpty
        default: return true
        }
    }

    /// Opens a file in `$EDITOR` (vi without one) in a new pane to the right.
    func openInEditor(_ url: URL) {
        guard let pane = focusedPane, let tab = model.tabs.first(where: { $0.layout.contains(pane) }) else { return }
        let editor = makePane(directory: url.deletingLastPathComponent().path)
        tab.split(pane, with: editor, axis: .horizontal)
        editor.terminal.send(txt: "${EDITOR:-vi} " + ShellQuoting.quote("./" + url.lastPathComponent) + "\r")
    }

    // MARK: - Tabs & panes

    private func makePane(directory: String?, sound: Bool = true, contents: SavedPaneContents? = nil) -> Pane {
        let pane = Pane(directory: directory, environment: environment, restoring: contents)
        pane.host = self
        pane.setWindowTheme(theme)
        pane.applyPreferences()
        if sound, preferences.paneSounds { environment.sounds.play(.lock) }
        return pane
    }

    private var focusedPane: Pane? { model.selected?.focused }
    var allPanes: [Pane] { model.tabs.flatMap(\.panes) }

    /// Opens a tab after the last one, as browsers and Terminal do, wherever the current tab is.
    func addTab(directory: String?) {
        let tab = TerminalTab(pane: makePane(directory: directory))
        insert(tab, at: model.tabs.count)
        select(tab)
    }

    private func insert(_ tab: TerminalTab, at position: Int) {
        tab.onLayoutChange = { [weak self, weak tab] in
            guard let self, let tab, tab === self.model.selected else { return }
            self.installSelectedTab()
        }
        // Session changes arrive as "will change"; read the new title once they've landed.
        tabObservers[tab.id] = tab.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self, weak tab] _ in
                MainActor.assumeIsolated {
                    guard let self, let tab else { return }
                    // Its splits, its name or a pane's directory may have changed.
                    self.onStateChange?()
                    self.environment.panes.placesDidChange()
                    guard tab === self.model.selected else { return }
                    self.updateWindowTitle()
                }
            }
        model.tabs.insert(tab, at: position)
    }

    // MARK: Saving and reopening

    /// What to save of the window, to open it again: its frame, and its tabs with their splits,
    /// names and directories.
    var savedState: SavedWindow { savedState(naming: { _ in nil }) }

    /// `savedState`, with each pane whose contents are being kept named by `naming`.
    func savedState(naming: (Pane) -> String?) -> SavedWindow {
        SavedWindow(frame: model.fullScreen ? nil : window?.frame, tabs: model.tabs.map { $0.saved(contents: naming) },
                    selectedTab: model.tabs.firstIndex { $0.id == model.selectedID } ?? 0)
    }

    /// Opens the tabs `saved` describes. Returns false when there was nothing to open.
    private func restore(_ saved: SavedWindow, contents: (String) -> SavedPaneContents?) -> Bool {
        for savedTab in saved.tabs {
            guard let tab = makeTab(from: savedTab, contents: contents) else { continue }
            insert(tab, at: model.tabs.count)
        }
        guard !model.tabs.isEmpty else { return false }
        select(model.tabs[min(max(saved.selectedTab, 0), model.tabs.count - 1)])
        return true
    }

    /// A tab as `saved` describes it: its splits at their sizes, each pane in its directory (or the
    /// nearest one that's left) showing its kept contents, its name, its focused pane.
    private func makeTab(from saved: SavedTab, contents: (String) -> SavedPaneContents?) -> TerminalTab? {
        var shares: [TerminalTab.SplitKey: [Double]] = [:]
        guard let layout = saved.layout.build({ directory, name in
            self.makePane(directory: SavedWorkspace.existingDirectory(directory), sound: false, contents: name.flatMap(contents))
        }, sizes: { node, sizes in
            if let key = TerminalTab.SplitKey(node) { shares[key] = sizes }
        }) else { return nil }
        let panes = layout.leaves
        let tab = TerminalTab(layout: layout, focused: panes[min(max(saved.focusedPane, 0), panes.count - 1)], shares: shares)
        tab.rename(to: saved.title)
        return tab
    }

    /// Opens a tab as `saved` describes it, after the last one, and selects it.
    func openTab(_ saved: SavedTab) -> TerminalTab? {
        guard let tab = makeTab(from: saved, contents: { _ in nil }) else { return nil }
        insert(tab, at: model.tabs.count)
        select(tab)
        return tab
    }

    // MARK: Reopening closed tabs

    /// Keeps a tab that's closing, with what its panes show, to reopen it with ⇧⌘T.
    private func rememberClosed(_ tab: TerminalTab) {
        var contents: [String: SavedPaneContents] = [:]
        let saved = tab.saved { pane in
            guard let kept = pane.savedContents() else { return nil }
            let name = pane.session.id.uuidString
            contents[name] = kept
            return name
        }
        environment.closedTabs.push(.init(tab: saved, contents: contents))
    }

    /// ⇧⌘T: opens the tab closed last, after the current one.
    @objc func reopenClosedTab(_ sender: Any?) {
        guard let closed = environment.closedTabs.pop(),
              let tab = makeTab(from: closed.tab, contents: { closed.contents[$0] }) else { return NSSound.beep() }
        let position = model.selected.flatMap { selected in model.tabs.firstIndex { $0 === selected } }.map { $0 + 1 }
        insert(tab, at: position ?? model.tabs.count)
        select(tab)
    }

    private func observeState() {
        model.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.onStateChange?()
                    // Tabs came, went or moved: "Tab 2" may be another tab now.
                    self?.environment.panes.placesDidChange()
                }
            }
            .store(in: &cancellables)
        for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification] {
            NotificationCenter.default.publisher(for: name, object: window)
                .sink { [weak self] _ in MainActor.assumeIsolated { self?.onStateChange?() } }
                .store(in: &cancellables)
        }
    }

    func select(_ tab: TerminalTab) {
        model.selectedID = tab.id
        installSelectedTab()
    }

    /// Puts `tab` at `index` among the tabs; the others keep their order.
    func move(_ tab: TerminalTab, to index: Int) {
        guard let from = model.tabs.firstIndex(where: { $0 === tab }) else { return }
        let to = min(max(index, 0), model.tabs.count - 1)
        guard to != from else { return }
        model.tabs.remove(at: from)
        model.tabs.insert(tab, at: to)
    }

    /// Shows the pane with this session ID. Returns false if it isn't in this window.
    func reveal(sessionID: String) -> Bool {
        guard let pane = allPanes.first(where: { $0.session.id.uuidString == sessionID }) else { return false }
        reveal(pane)
        return true
    }

    func reveal(_ pane: Pane) {
        guard let tab = model.tabs.first(where: { $0.layout.contains(pane) }) else { return }
        if tab !== model.selected { select(tab) }
        tab.focus(pane)
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(pane.view.preferredResponder)
    }

    var windowTitle: String? { window?.title }

    func place(of pane: Pane) -> String? {
        guard let index = model.tabs.firstIndex(where: { $0.layout.contains(pane) }) else { return nil }
        let tab = "Tab \(index + 1)"
        return model.tabs[index].layout.position(of: pane).map { "\(tab) › \($0) pane" } ?? tab
    }

    private func remove(_ pane: Pane) {
        guard let tab = model.tabs.first(where: { $0.layout.contains(pane) }) else { return }
        pane.shutDown()
        if preferences.paneSounds { environment.sounds.play(.exit) }
        if tab.remove(pane) {
            removeTab(tab)
        } else if tab === model.selected {
            installSelectedTab()
        }
        environment.coordinator?.attentionDidChange()
        NotificationCenter.default.post(name: CommandTimelineSidebar.panesDidChange, object: self)
    }

    private func removeTab(_ tab: TerminalTab) {
        guard let index = model.tabs.firstIndex(where: { $0 === tab }) else { return }
        rememberClosed(tab)
        tab.panes.forEach { $0.shutDown() }
        tabObservers[tab.id] = nil
        if model.renamingTabID == tab.id { model.renamingTabID = nil }
        model.tabs.remove(at: index)
        if model.tabs.isEmpty {
            window?.close()
            return
        }
        if model.selectedID == tab.id {
            select(model.tabs[min(index, model.tabs.count - 1)])
        }
    }

    // MARK: Renaming

    /// Shows the name editor on `tab`'s button.
    func beginRenaming(_ tab: TerminalTab) {
        guard model.tabs.contains(where: { $0 === tab }) else { return }
        if model.paletteOpen { hideCommandPalette() }
        select(tab)
        model.renamingTabID = tab.id
    }

    /// Ends editing `tab`'s name: `name` renames it (blank resets it), nil cancels.
    func finishRenaming(_ tab: TerminalTab, to name: String?) {
        if let name { tab.rename(to: name) }
        guard model.renamingTabID != nil else {
            updateWindowTitle()
            return
        }
        model.renamingTabID = nil
        updateWindowTitle()
        if tab === model.selected, let pane = focusedPane {
            window?.makeFirstResponder(pane.view.preferredResponder)
        }
    }

    func requestClose(tab: TerminalTab) {
        confirmClosing(tab.panes, what: "this tab") { [weak self] in self?.removeTab(tab) }
    }

    /// Asks before closing panes that have programs running in them.
    private func confirmClosing(_ panes: [Pane], what: String, then close: @escaping () -> Void) {
        let running = panes.running
        guard !running.programs.isEmpty, let window else {
            close()
            return
        }
        let alert = NSAlert()
        alert.messageText = "Close \(what)?"
        alert.informativeText = "\(running.list) \(running.count == 1 ? "is" : "are") still running and will be terminated."
        alert.addButton(withTitle: "Close")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn { close() }
        }
    }

    var hasRunningJobs: Bool {
        allPanes.contains(where: \.hasRunningJob)
    }

    // MARK: - PaneHost

    func isInFront(_ pane: Pane) -> Bool {
        NSApp.isActive && window?.isKeyWindow == true && model.selected?.focused === pane
    }

    func split(_ pane: Pane, axis: SplitAxis, before: Bool) {
        guard let tab = model.tabs.first(where: { $0.layout.contains(pane) }) else { return }
        tab.split(pane, with: makePane(directory: pane.session.directory), axis: axis, before: before)
    }

    func requestClose(_ pane: Pane) {
        confirmClosing([pane], what: "this pane") { [weak self] in self?.remove(pane) }
    }

    func paneDidFinish(_ pane: Pane) {
        remove(pane)
    }

    func openFile(_ url: URL, from pane: Pane) {
        if FileReference.isDirectory(url.path) {
            NSWorkspace.shared.open(url)
        } else {
            openFile(url, pin: true, focus: false)
        }
    }

    // MARK: - History

    private var historyPopover: NSPopover?
    private var historyPopoverClosed: NSObjectProtocol?
    /// While the ↑ menu is open: where it has got to, and the pane whose command line shows it.
    private var historyMenu: HistoryMenuModel?
    private weak var historyMenuPane: Pane?
    var isShowingHistoryMenu: Bool { historyMenu != nil }
    private(set) var isShowingHistoryPanel = false

    func showHistory(for pane: Pane, request: IntegrationEvent.HistoryRequest, typed: String) {
        guard let tab = model.tabs.first(where: { $0.layout.contains(pane) }) else { return }
        if tab !== model.selected { select(tab) }
        tab.focus(pane)
        switch request {
        case .menu: showHistoryMenu(for: pane, typed: typed)
        case .search: showHistoryPanel(for: pane, typed: typed)
        }
    }

    /// Explain, in the status bar: the pane's most recent command, which failed.
    func explainLastFailure(in pane: Pane) {
        guard let entry = pane.finishedEntry(at: nil), entry.failed else { return NSSound.beep() }
        explainFailure(of: entry, in: pane)
    }

    func explainFailure(of entry: TimelineEntry, in pane: Pane) {
        guard let tab = model.tabs.first(where: { $0.layout.contains(pane) }) else { return }
        if tab !== model.selected { select(tab) }
        tab.focus(pane)
        if !model.timelineVisible || model.inspectorTab != .commands { setTimelineVisible(true) }
        window?.layoutIfNeeded()
        let row = timelineSidebar.row(of: entry, in: pane)
        if let row {
            timelineSidebar.table.selectRowIndexes([row], byExtendingSelection: false)
            timelineSidebar.table.scrollRowToVisible(row)
        }
        timelineSidebar.showOutput(of: entry, in: pane, row: row ?? -1, explain: true)
    }

    /// ⌘Y: the history search, for the focused pane.
    @objc func showCommandHistory(_ sender: Any?) {
        if isShowingHistoryPanel { return hideCommandPalette() }
        guard let pane = focusedPane else { return NSSound.beep() }
        showHistoryPanel(for: pane, typed: "")
    }

    private func historyView(for pane: Pane, typed: String, dismiss: @escaping () -> Void) -> HistoryView {
        // Picks up commands other terminals added to the shell's history file.
        environment.history.load()
        return HistoryView(store: environment.history, theme: theme, codeFont: preferences.font(),
                           directory: pane.session.directory, canInsert: pane.isAtCommandLine, query: typed,
                           onChoose: { [weak self, weak pane] choice in
                               dismiss()
                               self?.apply(choice, to: pane)
                           },
                           onDismiss: dismiss)
    }

    private func apply(_ choice: HistoryChoice, to pane: Pane?) {
        switch choice {
        case .insert(let command): pane?.replaceCommandLine(with: command, run: false)
        case .run(let command): pane?.replaceCommandLine(with: command, run: true)
        case .copy(let command):
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(command, forType: .string)
        }
        if let pane { window?.makeFirstResponder(pane.view.preferredResponder) }
    }

    /// ↑ at the prompt, as in any shell: the newest command matching what's typed goes on the line,
    /// with a menu of the others just above it. The keyboard stays on the command line: ↑ and ↓ step
    /// through the menu and Esc puts back what was typed, and any other key closes the menu and does
    /// what it always does there, so Return runs the command and ⌫ edits it.
    private func showHistoryMenu(for pane: Pane, typed: String) {
        // An ↑ that reached the shell just before the menu opened.
        if isShowingHistoryMenu, historyMenuPane === pane { return stepHistoryMenu(older: true) }
        closeHistoryMenu()
        guard let grid = TerminalGrid(terminal: pane.terminal) else { return showHistoryPanel(for: pane, typed: typed) }
        // Commands other terminals added to the shell's history file show up from the next ↑ on.
        environment.history.load()
        guard let menu = HistoryMenuModel(typed: typed, items: environment.history.history.recall(typed, limit: 60)) else {
            return NSSound.beep()
        }
        let popover = NSPopover()
        popover.behavior = .transient
        let controller = NSHostingController(rootView: HistoryMenuView(
            model: menu, theme: theme, codeFont: preferences.font(),
            onPick: { [weak self] index in self?.pickFromHistoryMenu(index) },
            onForget: { [weak self] command in self?.forgetFromHistoryMenu(command) }))
        controller.sizingOptions = .preferredContentSize
        popover.contentViewController = controller
        historyPopoverClosed = NotificationCenter.default.addObserver(
            forName: NSPopover.didCloseNotification, object: popover, queue: .main) { [weak self, weak pane, weak popover] _ in
            MainActor.assumeIsolated {
                // A menu that closed after the next one opened leaves the next one be.
                guard let self, self.historyPopover === popover else { return }
                if let observer = self.historyPopoverClosed { NotificationCenter.default.removeObserver(observer) }
                self.historyPopoverClosed = nil
                self.historyPopover = nil
                self.historyMenu = nil
                self.historyMenuPane = nil
                self.stopWatchingOverlayKeys()
                if let pane, !self.model.paletteOpen { self.window?.makeFirstResponder(pane.view.preferredResponder) }
            }
        }
        historyPopover = popover
        historyMenu = menu
        historyMenuPane = pane
        popover.show(relativeTo: pane.terminal.convert(grid.caret, from: nil), of: pane.terminal, preferredEdge: .maxY)
        window?.makeKey()
        window?.makeFirstResponder(pane.view.preferredResponder)
        watchOverlayKeys()
        pane.replaceCommandLine(with: menu.command, run: false)
    }

    /// A key pressed while the ↑ menu is open. True when the menu used it up; any other key closes
    /// the menu and goes on to the command line.
    private func handleHistoryMenuKey(_ event: NSEvent) -> Bool {
        let plain = event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
        switch event.keyCode {
        case 126 where plain: stepHistoryMenu(older: true)
        case 125 where plain: stepHistoryMenu(older: false)
        case 53: cancelHistoryMenu()
        default:
            closeHistoryMenu()
            // Clicking the menu can leave it the key window; the key belongs to the command line.
            guard let window, event.window !== window else { return false }
            window.makeKey()
            window.sendEvent(event)
        }
        return true
    }

    /// ↑ or ↓ in the menu: the next command on the line. ↓ past the newest goes back to what was typed.
    private func stepHistoryMenu(older: Bool) {
        guard let menu = historyMenu, let pane = historyMenuPane else { return }
        if older {
            guard menu.older() else { return NSSound.beep() }
        } else if !menu.newer() {
            return cancelHistoryMenu()
        }
        pane.replaceCommandLine(with: menu.command, run: false)
    }

    /// A click on a command: on the line to edit.
    private func pickFromHistoryMenu(_ index: Int) {
        guard let menu = historyMenu, let pane = historyMenuPane else { return }
        menu.select(index)
        pane.replaceCommandLine(with: menu.command, run: false)
        closeHistoryMenu()
    }

    private func forgetFromHistoryMenu(_ command: String) {
        guard let menu = historyMenu, let pane = historyMenuPane else { return }
        environment.history.forget(command)
        guard menu.remove(command) else { return cancelHistoryMenu() }
        pane.replaceCommandLine(with: menu.command, run: false)
    }

    /// Esc: the menu goes, and what was typed comes back.
    private func cancelHistoryMenu() {
        if let menu = historyMenu { historyMenuPane?.replaceCommandLine(with: menu.typed, run: false) }
        closeHistoryMenu()
    }

    /// Closes the menu at once, leaving the command line as it is.
    private func closeHistoryMenu() {
        historyMenu = nil
        historyMenuPane = nil
        historyPopover?.close()
    }

    /// ⌃R at the prompt, or ⌘Y: the full search, over the window like the command palette.
    private func showHistoryPanel(for pane: Pane, typed: String) {
        closeHistoryMenu()
        if model.paletteOpen { hideCommandPalette() }
        model.paletteOpen = true
        isShowingHistoryPanel = true
        let view = historyView(for: pane, typed: typed) { [weak self] in self?.hideCommandPalette() }
        palette.rootView = AnyView(
            ZStack(alignment: .top) {
                Color.black.opacity(0.001)
                    .onTapGesture { [weak self] in self?.hideCommandPalette() }
                view
                    .glassEffect(.regular, in: .rect(cornerRadius: 18))
                    .shadow(color: .black.opacity(0.3), radius: 30, y: 12)
                    .padding(.top, TabBar.height + 36)
            })
        palette.capturesMouse = true
        watchOverlayKeys()
        focusSearchField(in: palette)
    }

    // MARK: Overlay keyboard

    private var overlayKeyMonitor: Any?

    /// Puts the keyboard in an overlay's search field. Opened from the shell (⌃R), the overlay
    /// appears outside a key event, and SwiftUI's own focus request doesn't always land.
    /// SwiftUI builds the field a little later the first time, and its own focus handling can let go
    /// of it again while it settles. So for up to a second this keeps putting the keyboard back in the
    /// field, until it has stayed there for a few checks in a row.
    private func focusSearchField(in view: NSView, attempt: Int = 0, held: Int = 0) {
        DispatchQueue.main.asyncAfter(deadline: .now() + (attempt == 0 ? 0 : 0.02)) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, view.window != nil else { return }
                view.layoutSubtreeIfNeeded()
                var holding = 0
                if let field = Self.firstTextField(in: view), let window = field.window {
                    if Self.isEditing(field, in: window) {
                        holding = held + 1
                    } else {
                        if !window.isKeyWindow { window.makeKey() }
                        window.makeFirstResponder(field)
                    }
                }
                if holding < 3, attempt < 50 { self.focusSearchField(in: view, attempt: attempt + 1, held: holding) }
            }
        }
    }

    private static func firstTextField(in view: NSView) -> NSTextField? {
        if let field = view as? NSTextField, field.isEditable { return field }
        for subview in view.subviews {
            if let field = firstTextField(in: subview) { return field }
        }
        return nil
    }

    private static func isEditing(_ field: NSTextField, in window: NSWindow) -> Bool {
        guard let responder = window.firstResponder as? NSView else { return false }
        return responder === field || responder.isDescendant(of: field) || (responder as? NSText)?.delegate === field
    }

    /// While the palette or the history panel is open: Esc closes it, and typing goes to its search
    /// field, wherever the keyboard ended up. While the ↑ menu is open, ↑, ↓ and Esc go to the menu.
    private func watchOverlayKeys() {
        guard overlayKeyMonitor == nil else { return }
        overlayKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let consumed = MainActor.assumeIsolated { self?.handleOverlayKey(event) ?? false }
            return consumed ? nil : event
        }
    }

    private func stopWatchingOverlayKeys() {
        guard !model.paletteOpen, !isShowingHistoryMenu, let monitor = overlayKeyMonitor else { return }
        NSEvent.removeMonitor(monitor)
        overlayKeyMonitor = nil
    }

    /// Handles a key pressed while an overlay is open. True when it was used up here.
    func handleOverlayKey(_ event: NSEvent) -> Bool {
        let menuWindow = historyPopover?.contentViewController?.view.window
        guard event.window === window || (menuWindow != nil && event.window === menuWindow) else { return false }
        if isShowingHistoryMenu { return handleHistoryMenuKey(event) }
        guard model.paletteOpen else {
            stopWatchingOverlayKeys()
            return false
        }
        if event.keyCode == 53 {
            hideCommandPalette()
            return true
        }
        // A form has several fields; the keyboard stays in whichever the user chose.
        if isShowingOverlayForm { return false }
        if let window, let field = Self.firstTextField(in: palette), !Self.isEditing(field, in: window) {
            window.makeFirstResponder(field)
        }
        return false
    }

    // MARK: - Actions (menus, shortcuts and the palette)

    @objc func newTab(_ sender: Any?) {
        addTab(directory: focusedPane?.session.directory)
    }

    @objc func splitRight(_ sender: Any?) {
        if let pane = focusedPane { split(pane, axis: .horizontal, before: false) }
    }

    @objc func splitDown(_ sender: Any?) {
        if let pane = focusedPane { split(pane, axis: .vertical, before: false) }
    }

    @objc func splitLeft(_ sender: Any?) {
        if let pane = focusedPane { split(pane, axis: .horizontal, before: true) }
    }

    @objc func splitUp(_ sender: Any?) {
        if let pane = focusedPane { split(pane, axis: .vertical, before: true) }
    }

    @objc func closePane(_ sender: Any?) {
        // ⌘W closes the file when the editor has the keyboard.
        if editorPanel.hasFocus, editor.selected != nil { return closeFile(sender) }
        if let pane = focusedPane { requestClose(pane) }
    }

    @objc func restartShell(_ sender: Any?) {
        focusedPane?.restart()
    }

    @objc func renameTab(_ sender: Any?) {
        if let tab = model.selected { beginRenaming(tab) }
    }

    @objc func nextTab(_ sender: Any?) { cycleTab(by: 1) }

    @objc func previousTab(_ sender: Any?) { cycleTab(by: -1) }

    private func cycleTab(by delta: Int) {
        guard let selected = model.selected, let index = model.tabs.firstIndex(where: { $0 === selected }) else { return }
        select(model.tabs[(index + delta + model.tabs.count) % model.tabs.count])
    }

    @objc func selectTabByNumber(_ sender: NSMenuItem) {
        let index = sender.tag == 9 ? model.tabs.count - 1 : sender.tag - 1
        guard model.tabs.indices.contains(index) else { return }
        select(model.tabs[index])
    }

    @objc func nextPane(_ sender: Any?) { model.selected?.cyclePane(forward: true) }
    @objc func previousPane(_ sender: Any?) { model.selected?.cyclePane(forward: false) }
    @objc func focusPaneLeft(_ sender: Any?) { model.selected?.focusNeighbor(.left) }
    @objc func focusPaneRight(_ sender: Any?) { model.selected?.focusNeighbor(.right) }
    @objc func focusPaneUp(_ sender: Any?) { model.selected?.focusNeighbor(.up) }
    @objc func focusPaneDown(_ sender: Any?) { model.selected?.focusNeighbor(.down) }

    @objc func biggerFont(_ sender: Any?) { allPanes.forEach { $0.changeFontSize(by: 1) } }
    @objc func smallerFont(_ sender: Any?) { allPanes.forEach { $0.changeFontSize(by: -1) } }
    @objc func resetFontSize(_ sender: Any?) { allPanes.forEach { $0.resetFontSize() } }

    @objc func clearBuffer(_ sender: Any?) { focusedPane?.clearBuffer() }

    /// ⇧⌘E: shows the file tree, or hides it when it's showing.
    @objc func toggleFileTree(_ sender: Any?) {
        toggleNavigator(.files)
    }

    /// ⇧⌘I: shows Intel, or hides it when it's showing.
    @objc func toggleIntel(_ sender: Any?) {
        toggleNavigator(.intel)
    }

    private func toggleNavigator(_ tab: NavigatorTab) {
        if model.fileTreeVisible, model.navigatorTab == tab { return setNavigatorVisible(false) }
        setNavigatorVisible(true, tab: tab)
        focusNavigator()
    }

    @objc func switchBranch(_ sender: Any?) {
        guard let pane = focusedPane else { return NSSound.beep() }
        pane.showBranchPicker()
    }

    @objc func copyLastOutput(_ sender: Any?) {
        guard let pane = focusedPane, let output = pane.lastOutputRange else { return NSSound.beep() }
        pane.copyOutput(output)
    }

    @objc func selectLastOutput(_ sender: Any?) {
        guard let pane = focusedPane, let output = pane.lastOutputRange else { return NSSound.beep() }
        pane.selectOutput(output)
    }

    @objc func moveToStartOfCommandLine(_ sender: Any?) { focusedPane?.editCommandLine(.moveToStart) }
    @objc func moveToEndOfCommandLine(_ sender: Any?) { focusedPane?.editCommandLine(.moveToEnd) }
    @objc func selectToStartOfCommandLine(_ sender: Any?) { focusedPane?.editCommandLine(.selectToStart) }
    @objc func selectToEndOfCommandLine(_ sender: Any?) { focusedPane?.editCommandLine(.selectToEnd) }
    @objc func deleteToStartOfCommandLine(_ sender: Any?) { focusedPane?.editCommandLine(.deleteToStart) }
    @objc func selectCommandLine(_ sender: Any?) { focusedPane?.editCommandLine(.selectAll) }
    @objc func previousCommand(_ sender: Any?) { focusedPane?.jumpToCommand(previous: true) }
    @objc func nextCommand(_ sender: Any?) { focusedPane?.jumpToCommand(previous: false) }

    @objc func foldOutput(_ sender: Any?) {
        if focusedPane?.foldOutput() != true { NSSound.beep() }
    }

    @objc func unfoldOutput(_ sender: Any?) {
        if focusedPane?.unfoldOutput() != true { NSSound.beep() }
    }

    @objc func foldAllOutput(_ sender: Any?) {
        if focusedPane?.foldAllOutput() != true { NSSound.beep() }
    }

    @objc func showCommandPalette(_ sender: Any?) {
        if model.paletteOpen {
            hideCommandPalette()
            return
        }
        model.paletteOpen = true
        palette.rootView = AnyView(
            ZStack(alignment: .top) {
                Color.black.opacity(0.001)
                    .onTapGesture { [weak self] in self?.hideCommandPalette() }
                CommandPalette(commands: paletteCommands(), onDismiss: { [weak self] in self?.hideCommandPalette() })
                    .padding(.top, TabBar.height + 36)
            })
        palette.capturesMouse = true
        watchOverlayKeys()
        focusSearchField(in: palette)
    }

    func hideCommandPalette() {
        guard model.paletteOpen else { return }
        model.paletteOpen = false
        isShowingHistoryPanel = false
        isShowingOverlayForm = false
        palette.capturesMouse = false
        palette.rootView = AnyView(EmptyView())
        stopWatchingOverlayKeys()
        if let pane = focusedPane { window?.makeFirstResponder(pane.view.preferredResponder) }
    }

    func paletteCommands() -> [PaletteCommand] {
        var commands: [PaletteCommand] = [
            .init(id: "new-tab", title: "New Tab", shortcut: "⌘T", systemImage: "plus.square") { [weak self] in self?.newTab(nil) },
            .init(id: "reopen-tab", title: "Reopen Closed Tab", shortcut: "⇧⌘T", systemImage: "arrow.uturn.backward.square") { [weak self] in
                self?.reopenClosedTab(nil)
            },
            .init(id: "new-window", title: "New Window", shortcut: "⌘N", systemImage: "macwindow.badge.plus") { [weak self] in
                self?.environment.coordinator?.newWindow()
            },
            .init(id: "split-right", title: "Split Pane Right", shortcut: "⌘D", systemImage: "rectangle.righthalf.inset.filled") { [weak self] in self?.splitRight(nil) },
            .init(id: "split-down", title: "Split Pane Down", shortcut: "⇧⌘D", systemImage: "rectangle.bottomhalf.inset.filled") { [weak self] in self?.splitDown(nil) },
            .init(id: "split-left", title: "Split Pane Left", shortcut: "⌃⌘←", systemImage: "rectangle.lefthalf.inset.filled") { [weak self] in self?.splitLeft(nil) },
            .init(id: "split-up", title: "Split Pane Up", shortcut: "⌃⌘↑", systemImage: "rectangle.tophalf.inset.filled") { [weak self] in self?.splitUp(nil) },
            .init(id: "close-pane", title: "Close Pane", shortcut: "⌘W", systemImage: "xmark.square") { [weak self] in self?.closePane(nil) },
            .init(id: "next-pane", title: "Focus Next Pane", shortcut: "⌘]", systemImage: "arrow.right.square") { [weak self] in self?.nextPane(nil) },
            .init(id: "previous-pane", title: "Focus Previous Pane", shortcut: "⌘[", systemImage: "arrow.left.square") { [weak self] in self?.previousPane(nil) },
            .init(id: "next-tab", title: "Next Tab", shortcut: "⇧⌘]", systemImage: "chevron.right") { [weak self] in self?.nextTab(nil) },
            .init(id: "previous-tab", title: "Previous Tab", shortcut: "⇧⌘[", systemImage: "chevron.left") { [weak self] in self?.previousTab(nil) },
            .init(id: "previous-command", title: "Jump to Previous Command", shortcut: "⌘↑", systemImage: "arrow.up.to.line") { [weak self] in self?.previousCommand(nil) },
            .init(id: "next-command", title: "Jump to Next Command", shortcut: "⌘↓", systemImage: "arrow.down.to.line") { [weak self] in self?.nextCommand(nil) },
            .init(id: "fold-output", title: "Fold Output", shortcut: "⌥⌘[", systemImage: "chevron.right") { [weak self] in self?.foldOutput(nil) },
            .init(id: "unfold-output", title: "Unfold Output", shortcut: "⌥⌘]", systemImage: "chevron.down") { [weak self] in self?.unfoldOutput(nil) },
            .init(id: "fold-all-output", title: "Fold All Output", shortcut: "⌥⇧⌘[", systemImage: "chevron.right.2") { [weak self] in self?.foldAllOutput(nil) },
            .init(id: "clear", title: "Clear Buffer", shortcut: "⌘K", systemImage: "eraser") { [weak self] in self?.clearBuffer(nil) },
            .init(id: "copy-output", title: "Copy Output of Last Command", shortcut: "⇧⌘C", systemImage: "doc.on.doc.fill") { [weak self] in
                self?.copyLastOutput(nil)
            },
            .init(id: "select-output", title: "Select Output of Last Command", shortcut: "⇧⌘A", systemImage: "text.line.first.and.arrowtriangle.forward") { [weak self] in
                self?.selectLastOutput(nil)
            },
            .init(id: "file-tree", title: model.fileTreeVisible && model.navigatorTab == .files ? "Hide File Tree" : "Show File Tree", shortcut: "⇧⌘E",
                  systemImage: "sidebar.left") { [weak self] in self?.toggleFileTree(nil) },
            .init(id: "intel", title: model.fileTreeVisible && model.navigatorTab == .intel ? "Hide Intel" : "Show Intel", shortcut: "⇧⌘I",
                  systemImage: "antenna.radiowaves.left.and.right") { [weak self] in self?.toggleIntel(nil) },
            .init(id: "new-intel-script", title: "New Intel Script…", systemImage: "apple.terminal") { [weak self] in
                self?.newIntel(.script)
            },
            .init(id: "new-intel-doc", title: "New Intel Document…", systemImage: "doc.text") { [weak self] in
                self?.newIntel(.doc)
            },
            .init(id: "commands", title: model.timelineVisible && model.inspectorTab == .commands ? "Hide Commands Sidebar" : "Show Commands Sidebar",
                  shortcut: "⇧⌘L", systemImage: "sidebar.right") { [weak self] in self?.toggleCommandTimeline(nil) },
            .init(id: "ports", title: model.timelineVisible && model.inspectorTab == .ports ? "Hide Listening Ports" : "Show Listening Ports",
                  shortcut: "⇧⌘O", systemImage: "network") { [weak self] in self?.togglePorts(nil) },
            .init(id: "command-history", title: "Search Command History", shortcut: "⌘Y", systemImage: "clock.arrow.circlepath") { [weak self] in
                self?.showCommandHistory(nil)
            },
            .init(id: "save-file", title: "Save File", shortcut: "⌘S", systemImage: "square.and.arrow.down") { [weak self] in
                self?.saveDocument(nil)
            },
            .init(id: "close-file", title: "Close File", systemImage: "xmark.square") { [weak self] in self?.closeFile(nil) },
            .init(id: "markdown-source", title: "Markdown: Show Source", systemImage: "doc.plaintext") { [weak self] in
                self?.showMarkdown(.source)
            },
            .init(id: "markdown-split", title: "Markdown: Show Source and Preview", systemImage: "rectangle.split.2x1") { [weak self] in
                self?.showMarkdown(.split)
            },
            .init(id: "markdown-preview", title: "Markdown: Show Preview", shortcut: "⇧⌘V", systemImage: "doc.richtext") { [weak self] in
                self?.showMarkdown(.preview)
            },
            .init(id: "switch-branch", title: "Switch Branch…", shortcut: "⇧⌘B", systemImage: "arrow.triangle.branch") { [weak self] in
                self?.switchBranch(nil)
            },
            .init(id: "restart", title: "Restart Shell", systemImage: "arrow.clockwise") { [weak self] in self?.restartShell(nil) },
            .init(id: "rename-tab", title: "Rename Tab…", shortcut: "⇧⌘R", systemImage: "pencil") { [weak self] in self?.renameTab(nil) },
            .init(id: "find", title: "Find…", shortcut: "⌘F", systemImage: "magnifyingglass") { [weak self] in
                let item = NSMenuItem()
                item.tag = Int(NSFindPanelAction.showFindPanel.rawValue)
                self?.focusedPane?.terminal.performFindPanelAction(item)
            },
            .init(id: "find-all-panes", title: "Find in All Panes…", shortcut: "⇧⌘F", systemImage: "rectangle.and.text.magnifyingglass") { [weak self] in
                self?.findInAllPanes(nil)
            },
            .init(id: "bigger", title: "Increase Font Size", shortcut: "⌘+", systemImage: "textformat.size.larger") { [weak self] in self?.biggerFont(nil) },
            .init(id: "smaller", title: "Decrease Font Size", shortcut: "⌘−", systemImage: "textformat.size.smaller") { [weak self] in self?.smallerFont(nil) },
            .init(id: "reset-font", title: "Reset Font Size", shortcut: "⌘0", systemImage: "textformat.size") { [weak self] in self?.resetFontSize(nil) },
            .init(id: "reveal", title: "Open Current Directory in Finder", systemImage: "folder") { [weak self] in
                guard let directory = self?.focusedPane?.session.directory, !directory.isEmpty else { return }
                NSWorkspace.shared.open(URL(fileURLWithPath: directory))
            },
            .init(id: "fullscreen", title: "Toggle Full Screen", shortcut: "⌃⌘F", systemImage: "arrow.up.left.and.arrow.down.right") { [weak self] in
                self?.window?.toggleFullScreen(nil)
            },
            .init(id: "settings", title: "Settings…", shortcut: "⌘,", systemImage: "gearshape") { [weak self] in
                self?.environment.coordinator?.showSettings()
            },
        ]
        // What's listening, in any window: type a port to go to its pane, or to open it.
        for location in environment.panes.listening().flatMap(\.ports) {
            let id = "\(location.port.port)-\(location.pane.session.id.uuidString)"
            let elsewhere = location.pane.host !== self
            let place = (elsewhere ? "another window, " : "") + location.place
            commands.append(.init(id: "port-\(id)", title: "Go to \(location.port.label) — \(location.port.program), \(place)",
                                  systemImage: "network") {
                location.goToPane()
            })
            commands.append(.init(id: "open-port-\(id)", title: "Open \(location.port.url.absoluteString) in the Browser",
                                  systemImage: "safari") {
                location.openInBrowser()
            })
        }
        let preferences = self.preferences
        for theme in CodecTheme.all {
            commands.append(.init(id: "theme-\(theme.id)", title: "Theme: \(theme.name)", systemImage: "paintpalette") {
                preferences.themeID = theme.id
            })
        }
        commands.append(.init(id: "system-stats", title: preferences.showSystemStats ? "Hide System Meters" : "Show System Meters",
                              systemImage: "gauge.with.dots.needle.33percent") {
            preferences.showSystemStats.toggle()
        })
        commands.append(.init(id: "scanlines", title: preferences.scanlines ? "Turn Off Scanlines" : "Turn On Scanlines",
                              systemImage: "line.3.horizontal") {
            preferences.scanlines.toggle()
        })
        if let tab = model.selected, tab.customTitle != nil {
            commands.append(.init(id: "reset-tab-name", title: "Reset Tab Name", systemImage: "arrow.uturn.backward") { [weak self] in
                self?.finishRenaming(tab, to: "")
            })
        }
        if !intel.isActive {
            if let pane = focusedPane { intel.follow(pane.session.directory) }
            intel.reload()
        }
        for entry in intel.entries {
            let script = entry.item.kind == .script
            commands.append(.init(id: "intel-\(entry.id)", title: "Intel: \(entry.item.title)",
                                  systemImage: script ? "apple.terminal" : "doc.text") { [weak self] in
                guard let self else { return }
                if script { self.showIntelRun(entry) } else { self.openFile(entry.url, pin: true, focus: false) }
            })
        }
        for layout in intel.layouts where layout.layout != nil {
            commands.append(.init(id: "layout-\(layout.id)", title: "Layout: \(layout.title)", systemImage: "rectangle.split.2x1") { [weak self] in
                self?.openLayout(layout)
            })
        }
        if let tab = model.selected {
            commands.append(.init(id: "save-layout", title: "Save Current Tab as Layout…", systemImage: "rectangle.split.2x1") { [weak self] in
                self?.showLayoutSaver(for: tab)
            })
        }
        for (index, tab) in model.tabs.enumerated() {
            commands.append(.init(id: "tab-\(tab.id)", title: "Go to Tab \(index + 1): \(tab.title)",
                                  shortcut: index < 9 ? "⌘\(index + 1)" : nil, systemImage: "square.on.square") { [weak self] in
                self?.select(tab)
            })
        }
        return commands
    }

    // MARK: - NSWindowDelegate

    func windowDidBecomeKey(_ notification: Notification) { focusedPaneCameToFront() }

    func windowWillEnterFullScreen(_ notification: Notification) { model.fullScreen = true }

    func windowDidExitFullScreen(_ notification: Notification) { model.fullScreen = false }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if hasUnsavedFiles {
            confirmDiscardingUnsavedFiles { [weak self] in
                guard let self else { return }
                if self.hasRunningJobs {
                    self.confirmClosing(self.allPanes, what: "this window") { sender.close() }
                } else {
                    sender.close()
                }
            }
            return false
        }
        guard hasRunningJobs else { return true }
        confirmClosing(allPanes, what: "this window") { sender.close() }
        return false
    }

    /// Offers to save every file with unsaved changes, then goes ahead unless cancelled.
    func confirmDiscardingUnsavedFiles(then proceed: @escaping () -> Void) {
        let dirty = editor.documents.filter(\.isDirty)
        guard !dirty.isEmpty, let window else { return proceed() }
        let alert = NSAlert()
        alert.messageText = dirty.count == 1 ? "Save changes to “\(dirty[0].name)”?" : "Save changes to \(dirty.count) files?"
        alert.informativeText = "Your changes will be lost if you don’t save them."
        alert.addButton(withTitle: dirty.count == 1 ? "Save" : "Save All")
        alert.addButton(withTitle: "Don’t Save")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            switch response {
            case .alertFirstButtonReturn:
                if dirty.allSatisfy({ self?.save($0) ?? false }) { proceed() }
            case .alertSecondButtonReturn: proceed()
            default: break
            }
        }
    }

    func windowWillClose(_ notification: Notification) {
        if let monitor = overlayKeyMonitor { NSEvent.removeMonitor(monitor) }
        overlayKeyMonitor = nil
        // Its tabs can come back with ⇧⌘T, the one that was in front last.
        let selected = model.selected
        for tab in model.tabs where tab !== selected { rememberClosed(tab) }
        if let selected { rememberClosed(selected) }
        allPanes.forEach { $0.shutDown() }
        cancellables.removeAll()
        tabObservers.removeAll()
        onClose?(self)
        NotificationCenter.default.post(name: CommandTimelineSidebar.panesDidChange, object: self)
    }
}
