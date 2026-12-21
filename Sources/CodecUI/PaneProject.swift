import AppKit
import SwiftUI
import CodecCore

/// What the user is asked before a project sets variables and runs commands in a pane.
struct ProjectQuestion: Equatable {
    var root: String
    var fingerprint: String
    /// The variables it sets.
    var variables: [ProjectConfig.Variable]
    var commands: [String]
    /// It was allowed before, and has changed since.
    var changed: Bool

    var name: String { (root as NSString).lastPathComponent }

    /// "Runs nvm use" and "Sets DATABASE_URL and RAILS_ENV", each on a line of its own, so a long one
    /// never hides the other; the commands first, as they can do the most.
    var summary: [String] {
        var lines: [String] = []
        if !commands.isEmpty { lines.append("Runs " + Self.phrase(commands)) }
        if !variables.isEmpty { lines.append("Sets " + Self.phrase(variables.map(\.name))) }
        return lines
    }

    /// Every command and every variable with its value, for the tooltip.
    var details: String {
        (commands + variables.map { "\($0.name)=\($0.value)" }).joined(separator: "\n")
    }

    /// The first few of `items`, and how many more there are.
    static func phrase(_ items: [String], limit: Int = 3) -> String {
        if items.count <= limit { return items.formatted(.list(type: .and)) }
        return items.prefix(limit - 1).joined(separator: ", ") + " and \(items.count - limit + 1) more"
    }
}

/// What a pane knows about the project its shell is in.
struct PaneProjectState {
    var current: ResolvedProject?
    /// Its variables and commands, as they apply here.
    var settings = ProjectConfig.empty
    /// The theme it asks for, when Codec has it.
    var theme: CodecTheme?
    /// The theme of the pane's window, which follows its focused pane's project.
    var windowTheme: CodecTheme?
    /// Projects allowed this time only, until the shell leaves them, by what was allowed.
    var allowedOnce: [String: String] = [:]
    /// Projects not decided about here: not asked about again in this pane.
    var putOff: Set<String> = []
    /// Projects whose startup commands this pane has run, or had none to.
    var started: Set<String> = []
    /// Commands to run, one per prompt: the project's startup ones, then a layout's.
    var queue: [String] = []
    /// What was last written for the shell.
    var written = ""
    /// The shell should take up what was written at the prompt it's about to draw.
    var redrawsPrompt = false
}

extension Pane {
    /// Posted when the user allowed or refused a project's variables and commands, its folder the
    /// object: every pane in that project takes the answer.
    static let projectDecided = Notification.Name("CodecPaneProjectDecided")

    var projectFile: URL { environment.projectFilesFolder.appendingPathComponent("\(session.id.uuidString).zsh") }
    private var projectPromptFile: URL { environment.projectFilesFolder.appendingPathComponent("\(session.id.uuidString)-prompt.zsh") }

    /// The theme it's drawn in: its window's once it's in one.
    var theme: CodecTheme { project.windowTheme ?? project.theme ?? preferences.theme }

    /// Variables and startup commands go through the zsh integration.
    private var runsProjectSettings: Bool {
        preferences.shellIntegration && environment.shellIntegration != nil
            && ShellIntegration.supports(shell: preferences.resolvedShell())
    }

    /// The window's theme changed.
    func setWindowTheme(_ theme: CodecTheme) {
        guard project.windowTheme != theme else { return }
        project.windowTheme = theme
        // The prompt's colors come from the theme.
        writeProjectFiles(redraw: true)
    }

    /// Looks up the project the shell is in and applies its settings: its theme, prompt and tab title
    /// straight away, its variables and commands once they're allowed.
    func refreshProject(redraw: Bool = true) {
        guard !isShutDown else { return }
        let resolved = preferences.projectSettings ? environment.projects.project(containing: session.directory) : nil
        // "This time" lasts until the shell leaves.
        if let left = project.current?.root, left != resolved?.root { project.allowedOnce[left] = nil }
        project.current = resolved

        var allowed = false
        var question: ProjectQuestion?
        if let resolved, resolved.needsPermission, let own = resolved.project, runsProjectSettings {
            let fingerprint = own.fingerprint
            if project.allowedOnce[resolved.root] == fingerprint {
                allowed = true
            } else {
                let answer = environment.projectTrust.answer(root: resolved.root, subject: .settings, fingerprint: fingerprint)
                allowed = answer == .allowed
                if answer == .unknown || answer == .changed, !project.putOff.contains(resolved.root) {
                    question = ProjectQuestion(root: resolved.root, fingerprint: fingerprint,
                                               variables: own.environment, commands: own.startup,
                                               changed: answer == .changed)
                }
            }
        }
        if session.pendingProject != question { session.pendingProject = question }

        let settings = resolved?.settings(allowingProject: allowed) ?? .empty
        project.settings = settings
        if session.projectTitle != settings.tabTitle { session.projectTitle = settings.tabTitle }
        let theme = settings.theme.flatMap(CodecTheme.matching)
        if theme != project.theme {
            project.theme = theme
            host?.projectThemeDidChange(self)
        }
        writeProjectFiles(redraw: redraw)

        // Its startup commands run once in each pane, as soon as there's an answer about them.
        if let resolved, question == nil, runsProjectSettings, project.started.insert(resolved.root).inserted {
            project.queue.insert(contentsOf: settings.startup, at: 0)
        }
        if redraw { runQueuedCommands() }
    }

    /// Writes what the zsh integration applies: the variables, and a prompt of this pane's own when the
    /// project picks its segments or the window's theme isn't the one in Settings.
    private func writeProjectFiles(redraw: Bool) {
        guard runsProjectSettings else { return }
        let settings = project.settings
        let theme = theme
        var promptFile: String?
        if settings.prompt != nil || theme.id != preferences.theme.id {
            let prompt = settings.prompt.map { preferences.prompt.showing($0) } ?? preferences.prompt
            let script = prompt.zshScript(chipFills: theme.promptChipFills, tagColors: theme.promptTagColors, frameColor: theme.promptFrameColor)
            if write(script, to: projectPromptFile) { promptFile = projectPromptFile.path }
        }
        let text = ProjectShellFile.text(root: project.current?.root, promptFile: promptFile, environment: settings.environment)
        // The prompt's file changes under the same name: the text alone doesn't tell.
        let state = text + (promptFile == nil ? "" : theme.id + "\(preferences.prompt)\(settings.prompt ?? [])")
        guard state != project.written, write(text, to: projectFile) else { return }
        project.written = state
        // A shell still starting up reads the files before its first prompt: nothing to redraw, and
        // whatever is typed ahead would meet the keys.
        guard redraw, session.integrated else { return }
        // Sent before the shell reads its command line, the keys would show up as text.
        if promptIsDrawn { refreshPrompt() } else { project.redrawsPrompt = true }
    }

    /// The prompt is on screen and the shell is reading: what was waiting for that happens now.
    func projectPromptWasDrawn() {
        if project.redrawsPrompt {
            project.redrawsPrompt = false
            refreshPrompt()
        }
        runQueuedCommands()
    }

    private func write(_ text: String, to file: URL) -> Bool {
        do {
            // Only for the user's eyes: the variables may hold secrets.
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try Data(text.utf8).write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            return true
        } catch {
            Log.pane.error("Couldn't write the project's settings for the shell: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    func removeProjectFiles() {
        try? FileManager.default.removeItem(at: projectFile)
        try? FileManager.default.removeItem(at: projectPromptFile)
    }

    /// The user's answer about a project's variables and commands: remembered for every pane when they
    /// allowed or refused them; only in this one when they put it off or took it this time only.
    func decide(_ question: ProjectQuestion, _ answer: VenvAnswer) {
        switch answer {
        case .once:
            project.allowedOnce[question.root] = question.fingerprint
            refreshProject()
        case .notNow:
            project.putOff.insert(question.root)
            refreshProject()
        case .always, .never:
            do {
                try environment.projectTrust.set(answer == .always ? .allow : .deny, root: question.root, subject: .settings,
                                                 fingerprint: question.fingerprint)
            } catch {
                Log.pane.error("Couldn't record the answer about \(question.root, privacy: .public): \(error.localizedDescription, privacy: .public)")
                return NSSound.beep()
            }
            NotificationCenter.default.post(name: Self.projectDecided, object: question.root)
            // This pane too, wherever its shell has got to since.
            refreshProject()
        }
    }

    /// Runs `command` once the shell is ready for it, after the project's startup commands.
    func queue(_ command: String) {
        guard runsProjectSettings else {
            // Without the integration there's no telling when: the terminal holds it until the shell reads.
            terminal.send(txt: command + "\r")
            return
        }
        project.queue.append(command)
        runQueuedCommands()
    }

    /// Runs the next queued command if the shell is waiting at its prompt; the one after it follows at
    /// the prompt after that. Not before the project's question is answered: they may need what it sets.
    func runQueuedCommands() {
        guard !project.queue.isEmpty, session.pendingProject == nil, promptIsDrawn, isAtCommandLine else { return }
        let command = project.queue.removeFirst()
        // Until the next prompt.
        promptIsDrawn = false
        replaceCommandLine(with: command, run: true)
    }
}

extension CodecTheme {
    /// The theme a config file names, by its id or its name.
    static func matching(_ name: String) -> CodecTheme? {
        all.first { $0.id.caseInsensitiveCompare(name) == .orderedSame || $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }
}

/// Asks, at the top of a pane, whether the project its shell is in may set variables and run commands.
struct ProjectBanner: View {
    @ObservedObject var session: Session
    var decide: (ProjectQuestion, VenvAnswer) -> Void

    var body: some View {
        let theme = session.theme
        ZStack {
            if let question = session.pendingProject {
                HStack(spacing: 10) {
                    Image(systemName: "folder.badge.gearshape")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(theme.accentColor)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(question.changed ? "\(question.name)’s project settings changed. Use them?" : "Use \(question.name)’s project settings?")
                            .font(.system(size: 12, weight: .semibold))
                            .lineLimit(1)
                        ForEach(question.summary, id: \.self) { line in
                            Text(line)
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                    .help(question.details)
                    Spacer(minLength: 8)
                    Button("Never") { decide(question, .never) }
                        .buttonStyle(.glass)
                        .help("Don’t set its variables or run its commands, and don’t ask again")
                    Button("This Time") { decide(question, .once) }
                        .buttonStyle(.glass)
                        .help("Use them in this pane until you leave the project, and ask again next time")
                    Button("Always") { decide(question, .always) }
                        .buttonStyle(.glassProminent)
                        .tint(theme.accentColor.opacity(0.8))
                        .help("Use them now, and whenever you’re in this project, in every pane, until they change")
                    Button { decide(question, .notNow) } label: {
                        Image(systemName: "xmark").font(.system(size: 10, weight: .semibold))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Not now: ask again next time")
                    .accessibilityLabel("Not now")
                }
                .controlSize(.small)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .frame(maxWidth: 600)
                .glassEffect(.regular, in: .rect(cornerRadius: 12))
                .padding(10)
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.snappy(duration: 0.25), value: session.pendingProject)
    }
}

// MARK: - Settings

/// The answers about projects' settings and layouts, for Settings: each can be changed or forgotten,
/// and says what it's about as the project's files are now. Follows answers given in panes.
@MainActor
final class ProjectDecisionsModel: ObservableObject {
    struct Row: Identifiable, Equatable {
        var entry: ProjectTrust.Entry
        /// What the project's file runs and sets, or a layout's commands.
        var summary: String
        /// What those come to now; nil when the file is gone or says nothing to allow.
        var fingerprint: String?
        var problem: String?
        var id: String { entry.id }

        var title: String {
            switch entry.subject {
            case .settings: entry.projectName
            case .layout(let file): "\(entry.projectName) · layout \((file as NSString).deletingPathExtension)"
            }
        }
    }

    @Published private(set) var rows: [Row] = []
    let trust: ProjectTrust?
    private var observer: NSObjectProtocol?

    init(trust: ProjectTrust?) {
        self.trust = trust
        reload()
        observer = NotificationCenter.default.addObserver(forName: Pane.projectDecided, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reload() }
        }
    }

    isolated deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    func reload() {
        let rows = (trust?.entries ?? []).map(Self.row).sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        if rows != self.rows { self.rows = rows }
    }

    private static func row(for entry: ProjectTrust.Entry) -> Row {
        var row = Row(entry: entry, summary: "")
        guard entry.projectExists() else {
            row.problem = "Not found: moved, deleted, or on a disk that isn’t connected"
            return row
        }
        let folder = URL(fileURLWithPath: entry.root)
        func text(_ path: String) -> String? { try? String(contentsOf: folder.appendingPathComponent(path), encoding: .utf8) }
        switch entry.subject {
        case .settings:
            if let config = text(ProjectSettingsReader.projectFile).map(ProjectConfig.parse), config.needsPermission {
                row.fingerprint = config.fingerprint
                row.summary = ProjectQuestion(root: entry.root, fingerprint: "", variables: config.environment,
                                              commands: config.startup, changed: false).summary.joined(separator: "\n")
            }
        case .layout(let file):
            if let text = text(ProjectSettingsReader.projectLayouts + "/" + file),
               let layout = try? ProjectLayout.parse(text, fallbackTitle: file), !layout.commands.isEmpty {
                row.fingerprint = layout.fingerprint
                row.summary = "Runs " + ProjectQuestion.phrase(layout.commands)
            }
        }
        if row.fingerprint == nil {
            row.problem = "Its file isn’t there anymore, or has nothing to allow"
        } else if entry.decision == .allow, entry.fingerprint != row.fingerprint {
            row.problem = "Changed since you allowed it: Codec asks again"
        }
        return row
    }

    var missingCount: Int { rows.filter { $0.fingerprint == nil }.count }

    /// Changes an answer; allowing covers what the file says now, as the row shows it.
    func set(_ decision: ProjectTrust.Decision, for row: Row) {
        change([row]) { try $0.set(decision, root: row.entry.root, subject: row.entry.subject, fingerprint: row.fingerprint ?? "-") }
    }

    /// Forgets an answer: Codec asks again next time.
    func forget(_ row: Row) { change([row]) { try $0.remove(row.entry) } }

    func removeMissing() {
        let missing = rows.filter { $0.fingerprint == nil }
        change(missing) { trust in try missing.forEach { try trust.remove($0.entry) } }
    }

    private func change(_ rows: [Row], _ body: (ProjectTrust) throws -> Void) {
        guard let trust else { return }
        do {
            try body(trust)
        } catch {
            Log.app.error("Couldn't change an answer about a project: \(error.localizedDescription, privacy: .public)")
            return NSSound.beep()
        }
        reload()
        rows.forEach { NotificationCenter.default.post(name: Pane.projectDecided, object: $0.entry.root) }
    }
}

/// The remembered answers about projects in Settings › Shell.
struct ProjectDecisionsList: View {
    @ObservedObject var model: ProjectDecisionsModel

    var body: some View {
        if model.rows.isEmpty {
            Text("No answers yet. Codec asks when a project sets variables or runs commands.")
                .foregroundStyle(.secondary)
        }
        ForEach(model.rows) { row in
            HStack(spacing: 10) {
                Image(systemName: row.problem == nil ? "folder.badge.gearshape" : "exclamationmark.triangle.fill")
                    .foregroundStyle(row.problem == nil ? Color.secondary : Color.orange)
                    .frame(width: 16)
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.title).fontWeight(.medium)
                    Text((row.entry.root as NSString).abbreviatingWithTildeInPath)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                        .textSelection(.enabled)
                    if !row.summary.isEmpty {
                        Text(row.summary).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                    if let problem = row.problem {
                        Text(problem).font(.caption).foregroundStyle(.orange)
                    }
                }
                Spacer(minLength: 8)
                Picker("Answer for \(row.title)", selection: Binding(
                    get: { row.entry.decision }, set: { model.set($0, for: row) })) {
                    Text("Allow").tag(ProjectTrust.Decision.allow)
                    Text("Never").tag(ProjectTrust.Decision.deny)
                }
                .labelsHidden()
                .fixedSize()
                .disabled(row.fingerprint == nil)
                Button { model.forget(row) } label: { Image(systemName: "minus.circle") }
                    .buttonStyle(.borderless)
                    .help("Forget this answer: Codec asks again next time")
                    .accessibilityLabel("Forget the answer for \(row.title)")
            }
        }
        if model.missingCount > 0 {
            Button("Remove Missing (\(model.missingCount))") { model.removeMissing() }
                .help("Forget the answers about projects or files that can’t be found")
        }
    }
}
