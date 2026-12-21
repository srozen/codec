import Foundation
import CryptoKit

/// A project's own settings, from `.codec/config.yml` in its repository, or the user's defaults for
/// every project, from `~/.codec/config.yml`:
///
/// ```yaml
/// theme: Amber
/// prompt: [directory, branch, kubernetes, duration, status]
/// env:
///   DATABASE_URL: postgres://localhost/app_dev
/// startup:
///   - nvm use
/// tab_title: api
/// ```
///
/// The theme, prompt and tab title can't do harm and apply as soon as the shell is in the project. The
/// environment and startup commands can, coming from a repository someone else wrote, so the user is
/// asked first (`ProjectTrust`).
public struct ProjectConfig: Equatable, Sendable {
    public struct Variable: Equatable, Sendable {
        public var name: String
        public var value: String

        public init(_ name: String, _ value: String) {
            self.name = name
            self.value = value
        }
    }

    /// A theme's id or name, as the file spells it.
    public var theme: String?
    /// The prompt's segments, in order: these show, the others don't.
    public var prompt: [PromptConfiguration.Kind]?
    public var environment: [Variable]
    /// Run at the pane's first prompt in the project, one after the other.
    public var startup: [String]
    /// The tab's name while its shell is in the project and idle.
    public var tabTitle: String?
    /// What in the file couldn't be used, for the user to fix.
    public var problems: [String]

    public init(theme: String? = nil, prompt: [PromptConfiguration.Kind]? = nil, environment: [Variable] = [],
                startup: [String] = [], tabTitle: String? = nil, problems: [String] = []) {
        self.theme = theme
        self.prompt = prompt
        self.environment = environment
        self.startup = startup
        self.tabTitle = tabTitle
        self.problems = problems
    }

    public static let empty = ProjectConfig()

    /// Whether it sets variables or runs commands: what the user is asked about.
    public var needsPermission: Bool { !environment.isEmpty || !startup.isEmpty }

    /// Stands for its variables and commands: when they change, an earlier yes no longer counts.
    public var fingerprint: String {
        let text = environment.map { "\($0.name)=\($0.value)" }.joined(separator: "\n") + "\n--\n" + startup.joined(separator: "\n")
        return Fingerprint.of(text)
    }

    /// Reads a config file's text. What can't be read is left out and listed in `problems`.
    public static func parse(_ text: String) -> ProjectConfig {
        var config = ProjectConfig()
        let document: YAMLValue
        do {
            document = try YAML.parse(text)
        } catch {
            config.problems.append(error.localizedDescription)
            return config
        }
        guard let entries = document.entries else {
            config.problems.append("The file should be a list of settings, “name: value” on each line.")
            return config
        }
        for entry in entries {
            switch entry.key {
            case "theme":
                config.theme = entry.value.string.flatMap { $0.isEmpty ? nil : $0 }
            case "prompt":
                guard let names = entry.value.strings else {
                    config.problems.append("prompt: a list of segments, like [directory, branch, status].")
                    continue
                }
                var kinds: [PromptConfiguration.Kind] = []
                for name in names {
                    if let kind = PromptConfiguration.Kind(projectName: name) {
                        if !kinds.contains(kind) { kinds.append(kind) }
                    } else {
                        config.problems.append("prompt: no segment is called “\(name)”.")
                    }
                }
                config.prompt = kinds
            case "env", "environment":
                guard let variables = entry.value.entries else {
                    if entry.value != .scalar("") { config.problems.append("env: one “NAME: value” per line, indented under it.") }
                    continue
                }
                for variable in variables {
                    guard Self.isVariableName(variable.key) else {
                        config.problems.append("env: “\(variable.key)” can’t be a variable’s name.")
                        continue
                    }
                    guard let value = variable.value.string else {
                        config.problems.append("env: \(variable.key) should have one value.")
                        continue
                    }
                    config.environment.removeAll { $0.name == variable.key }
                    config.environment.append(Variable(variable.key, value))
                }
            case "startup":
                guard let commands = entry.value.strings else {
                    config.problems.append("startup: a list of commands, one per “- ” line.")
                    continue
                }
                config.startup = commands.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            case "tab_title", "tabTitle", "title":
                config.tabTitle = entry.value.string.flatMap { $0.isEmpty ? nil : $0 }
            default:
                config.problems.append("“\(entry.key)” isn’t a setting Codec knows.")
            }
        }
        return config
    }

    /// This config, with `base`'s settings where it has none of its own. Variables are merged, this
    /// one's winning; startup commands run `base`'s first.
    public func over(_ base: ProjectConfig) -> ProjectConfig {
        var merged = base.environment.filter { variable in !environment.contains { $0.name == variable.name } }
        merged += environment
        return ProjectConfig(theme: theme ?? base.theme, prompt: prompt ?? base.prompt, environment: merged,
                             startup: base.startup + startup, tabTitle: tabTitle ?? base.tabTitle,
                             problems: base.problems + problems)
    }

    /// What a shell variable may be called.
    public static func isVariableName(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first, first == "_" || CharacterSet.letters.contains(first), first.isASCII else { return false }
        return name.unicodeScalars.allSatisfy { $0.isASCII && ($0 == "_" || CharacterSet.alphanumerics.contains($0)) }
    }
}

extension PromptConfiguration.Kind {
    /// A segment by the name a config file gives it: its own name, or a shorter one.
    public init?(projectName name: String) {
        let key = name.lowercased().filter { $0.isLetter || $0.isNumber }
        let kind: PromptConfiguration.Kind? = switch key {
        case "directory", "dir", "folder", "path", "location", "loc": .directory
        case "branch", "gitbranch", "git", "br": .gitBranch
        case "changes", "gitchanges", "diff", "gitdiffstats", "diffstats": .gitDiffStats
        case "user", "host", "userhost", "id": .userHost
        case "time", "clock": .time
        case "date": .date
        case "python", "pythonenvironment", "venv", "py": .pythonEnvironment
        case "kubernetes", "kubernetescontext", "k8s", "kube": .kubernetesContext
        case "duration", "took": .duration
        case "status", "exitstatus", "exit": .exitStatus
        case "jobs", "backgroundjobs": .jobs
        default: nil
        }
        guard let kind else { return nil }
        self = kind
    }

    /// The name config files use for it.
    public var projectName: String {
        switch self {
        case .directory: "directory"
        case .gitBranch: "branch"
        case .gitDiffStats: "changes"
        case .userHost: "user"
        case .time: "time"
        case .date: "date"
        case .pythonEnvironment: "python"
        case .kubernetesContext: "kubernetes"
        case .duration: "duration"
        case .exitStatus: "status"
        case .jobs: "jobs"
        }
    }
}

extension PromptConfiguration {
    /// The same prompt, showing `kinds` in that order and nothing else; each keeps its color.
    public func showing(_ kinds: [Kind]) -> PromptConfiguration {
        var copy = self
        let shown = kinds.compactMap { kind in segments.first { $0.kind == kind } }
            .map { Segment($0.kind, enabled: true, color: $0.color) }
        let rest = segments.filter { !kinds.contains($0.kind) }.map { Segment($0.kind, enabled: false, color: $0.color) }
        copy.segments = shown + rest
        return copy
    }
}

enum Fingerprint {
    static func of(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Layouts

/// A tab to open again and again, from a `.yml` file in `.codec/layouts` (the project's) or
/// `~/.codec/layouts` (the user's): its splits, and each pane's folder and the command it starts with.
///
/// ```yaml
/// title: dev
/// split: horizontal          # left | right
/// shares: [0.6, 0.4]
/// panes:
///   - directory: .
///     command: npm run dev
///   - split: vertical        # top | bottom
///     panes:
///       - command: npm test -- --watch
///       - directory: packages/api
/// ```
public struct ProjectLayout: Equatable, Sendable {
    public indirect enum Node: Equatable, Sendable {
        /// A folder relative to the layout's base (or absolute, or from `~`), and what to run there.
        case pane(directory: String, command: String?)
        case split(SplitAxis, [Node], shares: [Double]?)

        public var paneCount: Int {
            switch self {
            case .pane: 1
            case .split(_, let children, _): children.reduce(0) { $0 + $1.paneCount }
            }
        }

        /// Each pane's command, in reading order, nil for one without.
        public var commands: [String?] {
            switch self {
            case .pane(_, let command): [command]
            case .split(_, let children, _): children.flatMap(\.commands)
            }
        }
    }

    /// What's wrong with a layout file, beyond its YAML.
    public struct Failure: Error, Equatable, LocalizedError, Sendable {
        public var message: String
        public init(_ message: String) { self.message = message }
        public var errorDescription: String? { message }
    }

    public var title: String
    public var root: Node

    public init(title: String, root: Node) {
        self.title = title
        self.root = root
    }

    /// The commands it runs, in reading order.
    public var commands: [String] { root.commands.compactMap { $0 } }

    public var fingerprint: String { Fingerprint.of(commands.joined(separator: "\n")) }

    // MARK: Reading

    public static func parse(_ text: String, fallbackTitle: String) throws -> ProjectLayout {
        let document = try YAML.parse(text)
        guard case .map = document else {
            throw Failure("A layout is “name: value” lines: title, split, panes.")
        }
        let title = document["title"]?.string.flatMap { $0.isEmpty ? nil : $0 } ?? fallbackTitle
        return ProjectLayout(title: title, root: try node(document, path: "the layout"))
    }

    private static func node(_ value: YAMLValue, path: String) throws -> Node {
        guard case .map = value else {
            // `- npm test`: a pane in the base folder running that.
            if let command = value.string, !command.isEmpty { return .pane(directory: ".", command: command) }
            throw Failure("Each pane in \(path) needs a directory or a command.")
        }
        if let panes = value["panes"] {
            guard let list = panes.list, !list.isEmpty else {
                throw Failure("panes in \(path): a list, one “- ” per pane.")
            }
            let axisName = value["split"]?.string?.lowercased() ?? "horizontal"
            let axis: SplitAxis
            switch axisName {
            case "horizontal", "columns", "side by side", "left-right", "": axis = .horizontal
            case "vertical", "rows", "stacked", "top-bottom": axis = .vertical
            default: throw Failure("split in \(path) is horizontal (left | right) or vertical (top | bottom), not “\(axisName)”.")
            }
            let children = try list.enumerated().map { try node($1, path: "pane \($0 + 1) of \(path)") }
            if children.count == 1 { return children[0] }
            var shares: [Double]?
            if let values = value["shares"]?.strings {
                let numbers = values.compactMap { Double($0.replacingOccurrences(of: "%", with: "")) }
                if numbers.count == children.count, numbers.allSatisfy({ $0 > 0 }) { shares = SplitShares.normalized(numbers) }
            }
            return .split(axis, children, shares: shares)
        }
        let directory = value["directory"]?.string ?? value["dir"]?.string ?? value["cwd"]?.string
        let command = value["command"]?.string ?? value["run"]?.string
        return .pane(directory: directory.flatMap { $0.isEmpty ? nil : $0 } ?? ".",
                     command: command.flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 })
    }

    // MARK: Opening

    /// The layout as a tab to build, with folders resolved from `base` (and `~` from `home`), and each
    /// pane's command in reading order.
    public func resolved(base: String, home: String = NSHomeDirectory()) -> (layout: SavedLayout, commands: [String?]) {
        func build(_ node: Node) -> SavedLayout {
            switch node {
            case .pane(let directory, _): .pane(directory: Self.resolve(directory, base: base, home: home))
            case .split(let axis, let children, let shares): .split(axis, children.map(build), sizes: shares)
            }
        }
        return (build(root), root.commands)
    }

    static func resolve(_ directory: String, base: String, home: String) -> String {
        let path: String
        if directory == "~" {
            path = home
        } else if directory.hasPrefix("~/") {
            path = home + directory.dropFirst()
        } else if directory.hasPrefix("/") {
            path = directory
        } else {
            path = (base as NSString).appendingPathComponent(directory)
        }
        return URL(fileURLWithPath: path).standardizedFileURL.path
    }

    // MARK: Writing

    /// A layout of a tab as it is: folders inside `base` relative to it, others from `~` when they can be.
    public init(title: String, saved: SavedLayout, commands: [String?], base: String?, home: String = NSHomeDirectory()) {
        var commands = commands[...]
        func node(_ layout: SavedLayout) -> Node {
            switch layout {
            case .pane(let directory, _):
                let command = commands.popFirst() ?? nil
                return .pane(directory: Self.relative(directory, base: base, home: home), command: command)
            case .split(let axis, let children, let sizes):
                return .split(axis, children.map(node), shares: sizes.map { $0.map { ($0 * 100).rounded() / 100 } })
            }
        }
        self.init(title: title, root: node(saved))
    }

    static func relative(_ directory: String, base: String?, home: String) -> String {
        if let base = base.map(ProjectSettingsReader.realPath) {
            let real = ProjectSettingsReader.realPath(directory)
            if real == base { return "." }
            if real.hasPrefix(base + "/") { return String(real.dropFirst(base.count + 1)) }
        }
        if directory == home { return "~" }
        if directory.hasPrefix(home + "/") { return "~" + directory.dropFirst(home.count) }
        return directory
    }

    /// The file's text.
    public var fileText: String {
        var lines = ["title: " + FrontMatter.quote(title)]
        Self.write(root, into: &lines, indent: "", first: nil)
        return lines.joined(separator: "\n") + "\n"
    }

    /// `first` is the `- ` that starts a list item: it takes the place of the indent on the first line.
    private static func write(_ node: Node, into lines: inout [String], indent: String, first: String?) {
        var pending = first
        func line(_ text: String) {
            if let start = pending {
                lines.append(start + text)
                pending = nil
            } else {
                lines.append(indent + text)
            }
        }
        switch node {
        case .pane(let directory, let command):
            line("directory: " + FrontMatter.quote(directory))
            if let command { line("command: " + FrontMatter.quote(command)) }
        case .split(let axis, let children, let shares):
            line("split: " + axis.rawValue + (axis == .horizontal ? "          # left | right" : "            # top | bottom"))
            if let shares {
                line("shares: [" + shares.map { String(format: "%g", $0) }.joined(separator: ", ") + "]")
            }
            line("panes:")
            for child in children {
                write(child, into: &lines, indent: indent + "    ", first: indent + "  - ")
            }
        }
    }

    /// A file name for a title: lowercase words joined by dashes, `.yml`.
    public static func fileName(for title: String) -> String {
        (IntelItem.fileName(for: title) as NSString).deletingPathExtension + ".yml"
    }
}

// MARK: - Permission

/// Which projects the user let set variables and run commands, and which not. One line per answer:
/// `allow` or `deny`, what it's about (`settings`, or `layout:<file>`), the fingerprint of what was
/// allowed, and the project's folder, separated by tabs; the last answer for a project and subject
/// wins. A yes counts only while what it was given for stays the same.
public struct ProjectTrust: Sendable {
    public enum Decision: String, Sendable, CaseIterable {
        case allow, deny
    }

    /// What an answer is about.
    public enum Subject: Hashable, Sendable {
        /// The project's `.codec/config.yml`: its variables and startup commands.
        case settings
        /// A layout's commands, by its file's name.
        case layout(String)

        var rawValue: String {
            switch self {
            case .settings: "settings"
            case .layout(let name): "layout:" + name
            }
        }

        init?(rawValue: String) {
            if rawValue == "settings" {
                self = .settings
            } else if rawValue.hasPrefix("layout:") {
                self = .layout(String(rawValue.dropFirst(7)))
            } else {
                return nil
            }
        }
    }

    /// What's known about a project's settings or layout.
    public enum Answer: Equatable, Sendable {
        case allowed
        case denied
        /// Allowed once, but what it sets or runs has changed since.
        case changed
        case unknown
    }

    public struct Entry: Equatable, Sendable, Identifiable {
        public var root: String
        public var subject: Subject
        public var decision: Decision
        public var fingerprint: String

        public init(root: String, subject: Subject, decision: Decision, fingerprint: String) {
            self.root = root
            self.subject = subject
            self.decision = decision
            self.fingerprint = fingerprint
        }

        public var id: String { root + "\t" + subject.rawValue }
        public var projectName: String { (root as NSString).lastPathComponent }

        /// Whether the project's folder is still there.
        public func projectExists(fileManager: FileManager = .default) -> Bool {
            var isFolder: ObjCBool = false
            return fileManager.fileExists(atPath: root, isDirectory: &isFolder) && isFolder.boolValue
        }
    }

    public let file: URL

    public init(file: URL) {
        self.file = file
    }

    public func answer(root: String, subject: Subject, fingerprint: String) -> Answer {
        guard let entry = entries.last(where: { $0.root == root && $0.subject == subject }) else { return .unknown }
        switch entry.decision {
        case .deny: return .denied
        case .allow: return entry.fingerprint == fingerprint ? .allowed : .changed
        }
    }

    /// Records an answer, replacing any earlier one about the same thing.
    public func set(_ decision: Decision, root: String, subject: Subject, fingerprint: String) throws {
        var entries = entries.filter { !($0.root == root && $0.subject == subject) }
        entries.append(Entry(root: root, subject: subject, decision: decision, fingerprint: decision == .deny ? "-" : fingerprint))
        try write(entries)
    }

    /// Every answer, oldest first.
    public var entries: [Entry] {
        let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        var entries: [Entry] = []
        for line in text.split(separator: "\n") {
            let fields = line.split(separator: "\t", maxSplits: 3, omittingEmptySubsequences: false).map(String.init)
            guard fields.count == 4, let decision = Decision(rawValue: fields[0]), let subject = Subject(rawValue: fields[1]),
                  !fields[3].isEmpty else { continue }
            let entry = Entry(root: fields[3], subject: subject, decision: decision, fingerprint: fields[2])
            entries.removeAll { $0.id == entry.id }
            entries.append(entry)
        }
        return entries
    }

    /// Forgets an answer: Codec asks again next time.
    public func remove(_ entry: Entry) throws {
        try write(entries.filter { $0.id != entry.id })
    }

    /// Forgets the answers about projects that can't be found anymore, and says how many.
    @discardableResult
    public func removeMissing(fileManager: FileManager = .default) throws -> Int {
        let all = entries
        let kept = all.filter { $0.projectExists(fileManager: fileManager) }
        if kept.count != all.count { try write(kept) }
        return all.count - kept.count
    }

    private func write(_ entries: [Entry]) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let text = entries.map { "\($0.decision.rawValue)\t\($0.subject.rawValue)\t\($0.fingerprint)\t\($0.root)" }.joined(separator: "\n")
        try (text.isEmpty ? "" : text + "\n").write(to: file, atomically: true, encoding: .utf8)
    }
}

// MARK: - Finding them

/// A project as a pane sees it: the repository it's in, with the user's defaults and the project's
/// own settings, read from disk.
public struct ResolvedProject: Equatable, Sendable {
    /// The repository's folder.
    public var root: String
    /// From `~/.codec/config.yml`: the user's own, applied without asking.
    public var personal: ProjectConfig
    /// From the repository's `.codec/config.yml`, when it has one.
    public var project: ProjectConfig?

    public init(root: String, personal: ProjectConfig, project: ProjectConfig?) {
        self.root = root
        self.personal = personal
        self.project = project
    }

    public var name: String { (root as NSString).lastPathComponent }

    /// What applies: everything when the project's variables and commands are allowed, or else only
    /// what can't do harm from it.
    public func settings(allowingProject allowed: Bool) -> ProjectConfig {
        guard var project else { return personal }
        if !allowed {
            project.environment = []
            project.startup = []
        }
        return project.over(personal)
    }

    /// Whether the user has to be asked before the project's variables and commands apply.
    public var needsPermission: Bool { project?.needsPermission ?? false }
}

/// Reads projects' settings, rereading a file only when it changed.
public final class ProjectSettingsReader: @unchecked Sendable {
    public static let projectFile = ".codec/config.yml"
    public static let projectLayouts = ".codec/layouts"

    /// The user's `config.yml`, usually `~/.codec/config.yml`.
    public let personalFile: URL
    private let lock = NSLock()
    private var cache: [String: (modified: Date, config: ProjectConfig)] = [:]

    public init(personalFile: URL) {
        self.personalFile = personalFile
    }

    /// `~/.codec`, beside the Intel folder.
    public static let standardFolder = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".codec", isDirectory: true)

    /// The project `directory` is in, with its settings; nil outside a repository.
    public func project(containing directory: String) -> ResolvedProject? {
        Self.root(containing: directory).map(project(at:))
    }

    /// The repository `directory` is in, by its real path: the same project whichever way the shell
    /// got there, through a symlink or not. The shell compares it with its own real path.
    static func root(containing directory: String, fileManager: FileManager = .default) -> String? {
        guard directory.hasPrefix("/") else { return nil }
        var path = realPath(directory)
        while path != "/" {
            if fileManager.fileExists(atPath: path + "/.git") { return path }
            path = (path as NSString).deletingLastPathComponent
        }
        return nil
    }

    /// `path` with its symlinks followed.
    public static func realPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    public func project(at root: String) -> ResolvedProject {
        let file = URL(fileURLWithPath: root).appendingPathComponent(Self.projectFile)
        return ResolvedProject(root: root, personal: config(at: personalFile) ?? .empty, project: config(at: file))
    }

    /// A config file, nil when there's none.
    public func config(at url: URL) -> ProjectConfig? {
        guard let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate else {
            lock.withLock { cache[url.path] = nil }
            return nil
        }
        if let cached = lock.withLock({ cache[url.path] }), cached.modified == modified { return cached.config }
        guard let data = try? Data(contentsOf: url), data.count < 1 << 20 else { return nil }
        let config = ProjectConfig.parse(String(decoding: data, as: UTF8.self))
        lock.withLock { cache[url.path] = (modified, config) }
        return config
    }
}

// MARK: - The shell's side

public enum ProjectShellFile {
    /// What the zsh integration reads before each prompt: the project's folder, the prompt file to use
    /// in it, and the variables to set while the shell is in it. Outside a project there's at most a
    /// prompt file, for wherever the shell is; empty when there's nothing.
    public static func text(root: String?, promptFile: String?, environment: [ProjectConfig.Variable]) -> String {
        guard root != nil || promptFile != nil else { return "" }
        let root = root ?? "*"
        var lines = ["# Written by Codec for this pane's project. Edits are overwritten."]
        lines.append("_codec_next_root=" + ShellQuoting.quote(root))
        lines.append("_codec_next_prompt=" + ShellQuoting.quote(promptFile ?? ""))
        let pairs = environment.filter { ProjectConfig.isVariableName($0.name) }
            .flatMap { [$0.name, $0.value] }.map(ShellQuoting.quote)
        lines.append("_codec_next_env=(" + pairs.joined(separator: " ") + ")")
        return lines.joined(separator: "\n") + "\n"
    }
}
