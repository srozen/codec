import AppKit
import SwiftUI
import CodecCore

extension IntelLibrary {
    /// A tab to open, from a `.yml` file in `.codec/layouts` or `~/.codec/layouts`.
    struct Layout: Identifiable, Equatable {
        let url: URL
        let source: Source
        /// The repository it's in, for a project's.
        let root: String?
        /// Nil when the file can't be read as one; `problem` says why.
        var layout: ProjectLayout?
        var problem: String?

        var id: String { url.path }
        var title: String { layout?.title ?? url.deletingPathExtension().lastPathComponent }
        /// What the user's answer about its commands is kept under.
        var subject: ProjectTrust.Subject { .layout(url.lastPathComponent) }

        /// "Project · 3 panes".
        var summary: String {
            let place = source == .project ? "Project" : "Personal"
            guard let layout else { return "\(place) · can’t be read" }
            let count = layout.root.paneCount
            return "\(place) · \(count) pane\(count == 1 ? "" : "s")"
        }

        var toolTip: String {
            if let problem { return problem }
            let commands = layout?.commands ?? []
            return commands.isEmpty ? "Opens a tab with its panes" : commands.joined(separator: "\n")
        }
    }

    /// The `.yml` files in a folder, by title.
    static func readLayouts(_ folder: URL, source: Source, root: String?) -> [Layout] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        return files.filter { ["yml", "yaml"].contains($0.pathExtension.lowercased()) }.compactMap { url -> Layout? in
            guard let data = try? Data(contentsOf: url), data.count < 1 << 20 else { return nil }
            var entry = Layout(url: url.standardizedFileURL, source: source, root: root)
            do {
                entry.layout = try ProjectLayout.parse(String(decoding: data, as: UTF8.self),
                                                       fallbackTitle: url.deletingPathExtension().lastPathComponent)
            } catch {
                entry.problem = error.localizedDescription
            }
            return entry
        }
        .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    func layouts(matching query: String) -> [Layout] {
        let query = query.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return layouts }
        return layouts.filter { layout in
            ([layout.title] + (layout.layout?.commands ?? []))
                .contains { $0.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
        }
    }

    /// Where a layout with this title is kept.
    func layoutURL(title: String, in source: Source) -> URL? {
        layoutsFolder(for: source)?.appendingPathComponent(ProjectLayout.fileName(for: title))
    }

    /// Writes a layout, in place of the one with the same file name.
    @discardableResult
    func save(_ layout: ProjectLayout, to source: Source) throws -> Layout {
        guard let url = layoutURL(title: layout.title, in: source) else { throw CocoaError(.fileNoSuchFile) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(layout.fileText.utf8).write(to: url, options: .atomic)
        layoutsChanged()
        return Layout(url: url.standardizedFileURL, source: source, root: source == .project ? projectRealPath : nil, layout: layout)
    }

    func trash(_ layout: Layout) throws {
        try FileManager.default.trashItem(at: layout.url, resultingItemURL: nil)
        layoutsChanged()
    }
}

/// The form that saves a tab as a layout: its name, where to keep it, and the file it makes.
struct LayoutSaveView: View {
    let theme: CodecTheme
    let projectName: String?
    /// The tab as a layout of that name, with folders written the way that library's are.
    var layout: (String, IntelLibrary.Source) -> ProjectLayout
    /// Whether saving under that name replaces a layout.
    var replaces: (String, IntelLibrary.Source) -> Bool
    /// Saves it, and says what went wrong if it couldn't.
    var save: (ProjectLayout, IntelLibrary.Source) -> String?
    var cancel: () -> Void

    @State var title: String
    @State var source: IntelLibrary.Source
    @State private var error: String?
    @FocusState private var titleFocused: Bool

    private var name: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        let replacing = !name.isEmpty && replaces(name, source)
        VStack(alignment: .leading, spacing: 12) {
            Text("Save Tab as Layout").font(.system(size: 15, weight: .semibold))
            VStack(alignment: .leading, spacing: 4) {
                Text("Name").font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                TextField("dev", text: $title)
                    .textFieldStyle(.roundedBorder)
                    .focused($titleFocused)
                    .onSubmit(submit)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("What it opens, with the commands running now").font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                ScrollView {
                    Text(layout(name.isEmpty ? "dev" : name, source).fileText)
                        .font(.system(size: 11.5, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                }
                .frame(height: 170)
                .background(RoundedRectangle(cornerRadius: 6).fill(theme.backgroundColor.opacity(0.6)))
            }
            HStack {
                Picker("Save to", selection: $source) {
                    Text("Personal").tag(IntelLibrary.Source.personal)
                    Text(projectName.map { "Project · \($0)" } ?? "Project").tag(IntelLibrary.Source.project)
                }
                .pickerStyle(.segmented)
                .fixedSize()
                .disabled(projectName == nil)
                .help(projectName == nil ? "Not in a git repository: there’s no project to save to." : "Project layouts are kept in .codec/layouts, to commit and share.")
                Spacer()
                if let error {
                    Text(error).font(.system(size: 11)).foregroundStyle(theme.alertColor).lineLimit(2)
                } else if replacing {
                    Text("Replaces “\(name)”").font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction).fixedSize()
                Button(replacing ? "Replace" : "Save", action: submit)
                    .fixedSize()
                    .keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(.glassProminent)
                    .tint(theme.accentColor.opacity(0.8))
                    .disabled(name.isEmpty)
            }
        }
        .padding(16)
        .frame(width: 560)
        .onExitCommand(perform: cancel)
        .onAppear { titleFocused = true }
    }

    private func submit() {
        guard !name.isEmpty else { return }
        error = save(layout(name, source), source)
    }
}

// MARK: - Opening and saving, in a window

extension TerminalWindowController {
    /// Opens a layout in a new tab. Commands from a repository, which someone else may have written,
    /// are asked about first.
    func openLayout(_ entry: IntelLibrary.Layout) {
        guard let layout = entry.layout else {
            return showLayoutAlert("“\(entry.title)” can’t be opened", entry.problem ?? "")
        }
        guard let root = entry.root, !layout.commands.isEmpty else { return openLayout(entry, running: true) }
        switch environment.projectTrust.answer(root: root, subject: entry.subject, fingerprint: layout.fingerprint) {
        case .allowed: openLayout(entry, running: true)
        case .denied: openLayout(entry, running: false)
        case .unknown, .changed: askAboutLayout(entry, layout, root: root)
        }
    }

    private func askAboutLayout(_ entry: IntelLibrary.Layout, _ layout: ProjectLayout, root: String) {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = "Run the commands in \((root as NSString).lastPathComponent)’s layout “\(layout.title)”?"
        alert.informativeText = "They come from the repository:\n\n" + layout.commands.joined(separator: "\n")
            + "\n\nNever opens it without running them."
        alert.addButton(withTitle: "Always")
        alert.addButton(withTitle: "This Time")
        alert.addButton(withTitle: "Never")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            switch response {
            case .alertFirstButtonReturn: self?.decide(entry, .always)
            case .alertSecondButtonReturn: self?.decide(entry, .once)
            case .alertThirdButtonReturn: self?.decide(entry, .never)
            default: break
            }
        }
    }

    /// The user's answer about a layout's commands; "not now" doesn't open it.
    func decide(_ entry: IntelLibrary.Layout, _ answer: VenvAnswer) {
        guard let layout = entry.layout, let root = entry.root, answer != .notNow else { return }
        if answer != .once {
            do {
                try environment.projectTrust.set(answer == .always ? .allow : .deny, root: root, subject: entry.subject,
                                                 fingerprint: layout.fingerprint)
                NotificationCenter.default.post(name: Pane.projectDecided, object: root)
            } catch {
                Log.pane.error("Couldn't record the answer about \(entry.url.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
        openLayout(entry, running: answer != .never)
    }

    private func openLayout(_ entry: IntelLibrary.Layout, running: Bool) {
        guard let layout = entry.layout else { return }
        // A personal layout's folders are relative to the project you're in, or the folder.
        let here = model.selected?.focused
        let base = entry.root ?? here?.project.current?.root ?? here?.session.directory ?? NSHomeDirectory()
        let (saved, commands) = layout.resolved(base: base)
        guard let tab = openTab(SavedTab(title: layout.title, layout: saved, focusedPane: 0)) else { return }
        guard running else { return }
        for (pane, (directory, command)) in zip(tab.panes, zip(saved.directories, commands)) {
            guard let command else { continue }
            // Not in some other folder than the one it was written for.
            if FileManager.default.fileExists(atPath: directory) {
                pane.queue(command)
            } else {
                pane.terminal.feed(text: "\u{1B}[2m── \((directory as NSString).abbreviatingWithTildeInPath) isn’t there: “\(command)” wasn’t run ──\u{1B}[0m\r\n")
            }
        }
    }

    /// The form to save `tab` as a layout.
    func showLayoutSaver(for tab: TerminalTab) {
        intel.follow(tab.focused.session.directory)
        intel.reload()
        showOverlayForm(LayoutSaveView(
            theme: theme, projectName: intel.projectName,
            layout: { [intel] title, source in Self.layout(of: tab, title: title, base: source == .project ? intel.projectRealPath : nil) },
            replaces: { [intel] title, source in
                intel.layoutURL(title: title, in: source).map { FileManager.default.fileExists(atPath: $0.path) } ?? false
            },
            save: { [weak self] layout, source in self?.saveLayout(layout, to: source) },
            cancel: { [weak self] in self?.hideCommandPalette() },
            title: tab.customTitle ?? "", source: intel.projectName == nil ? .personal : .project))
    }

    /// Saves a layout and closes the form; what went wrong, if it couldn't.
    func saveLayout(_ layout: ProjectLayout, to source: IntelLibrary.Source) -> String? {
        do {
            let entry = try intel.save(layout, to: source)
            // The user's own commands: no need to ask about them.
            if let root = entry.root, !layout.commands.isEmpty {
                try environment.projectTrust.set(.allow, root: root, subject: entry.subject, fingerprint: layout.fingerprint)
            }
            hideCommandPalette()
            return nil
        } catch {
            return "Couldn’t save: \(error.localizedDescription)"
        }
    }

    /// A tab as it is: its splits and sizes, each pane's folder, and the command running in it.
    static func layout(of tab: TerminalTab, title: String, base: String?) -> ProjectLayout {
        ProjectLayout(title: title, saved: tab.saved().layout, commands: tab.panes.map { $0.timeline.running?.command }, base: base)
    }

    private func showLayoutAlert(_ title: String, _ text: String) {
        guard let window else { return NSSound.beep() }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.beginSheetModal(for: window)
    }
}
