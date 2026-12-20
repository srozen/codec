import Foundation

/// Coding agents run in a pane (Claude Code, Codex, Aider…): which programs they are, what their hooks
/// report, and what each one is doing.
public enum CodingAgents {
    /// The programs Codec knows as coding agents, by the name their command line or process has, with
    /// the name people call them by.
    public static let names: [String: String] = [
        "claude": "Claude", "codex": "Codex", "aider": "Aider", "gemini": "Gemini", "goose": "Goose",
        "opencode": "opencode", "amp": "Amp", "crush": "Crush", "qwen": "Qwen Code", "cursor-agent": "Cursor",
    ]

    /// The agent a program is, if it's one: `claude` → "Claude".
    public static func displayName(of program: String) -> String? {
        names[(program as NSString).lastPathComponent.lowercased()]
    }

    /// The name to show for an agent's program, known or not: "Claude", or the program's own name.
    public static func label(of program: String) -> String {
        displayName(of: program) ?? program
    }

    /// Each agent's badge: two letters, like an element's symbol, since several agents start with the
    /// same one (Claude, Codex, Crush, Cursor), and a color of its own. Codec's own marks, not the
    /// agents' logos, which their makers don't allow in other apps without asking.
    public static let marks: [String: AgentMark] = [
        "claude": AgentMark(letters: "Cl", color: 0xE08A5E),
        "codex": AgentMark(letters: "Cx", color: 0xE4E6E8),
        "gemini": AgentMark(letters: "Ge", color: 0x6F8DF5),
        "aider": AgentMark(letters: "Ai", color: 0x3FB37F),
        "goose": AgentMark(letters: "Go", color: 0xC8A46E),
        "opencode": AgentMark(letters: "oc", color: 0x8F9BA8),
        "amp": AgentMark(letters: "Am", color: 0xEF6A8A),
        "crush": AgentMark(letters: "Cr", color: 0xA97BEA),
        "qwen": AgentMark(letters: "Qw", color: 0x7468F0),
        "cursor-agent": AgentMark(letters: "Cu", color: 0x5E6673),
    ]

    /// An agent's badge; one Codec doesn't know gets the first two letters of its name, in grey.
    public static func mark(of program: String) -> AgentMark {
        let name = (program as NSString).lastPathComponent.lowercased()
        if let mark = marks[name] { return mark }
        let letters = name.filter(\.isLetter).prefix(2)
        return AgentMark(letters: letters.prefix(1).uppercased() + letters.dropFirst(), color: 0x8A8F94)
    }
}

/// The badge that stands for an agent on its tab and in the status bar.
public struct AgentMark: Equatable, Sendable {
    public let letters: String
    /// 0xRRGGBB.
    public let color: UInt32

    public init(letters: String, color: UInt32) {
        self.letters = letters
        self.color = color
    }

    /// How light the color is, 0 to 1 (relative luminance), to pick ink that reads on it.
    public var luminance: Double {
        func channel(_ shift: UInt32) -> Double {
            let value = Double((color >> shift) & 0xFF) / 255
            return value <= 0.03928 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel(16) + 0.7152 * channel(8) + 0.0722 * channel(0)
    }

    /// Dark letters on a light badge, light ones on a dark badge: whichever contrasts more with it.
    public var wantsDarkInk: Bool { (luminance + 0.05) / 0.05 > 1.05 / (luminance + 0.05) }
}

/// A tool call an agent made or wants to make, reduced to what's worth showing: what kind of thing
/// it does and what it does it to.
public struct AgentTool: Equatable, Sendable {
    public enum Kind: String, Codable, Equatable, Sendable {
        case edit, read, command, search, web, subagent, plan, other
    }

    /// The tool's own name: `Edit`, `Bash`, `mcp__github__create_issue`.
    public var name: String
    public var kind: Kind
    /// The file's name, the command, the pattern, the address; nil when the tool has none to show.
    public var detail: String?
    /// The whole path of the file it edits or reads, to open it.
    public var path: String?

    public init(name: String, kind: Kind, detail: String? = nil, path: String? = nil) {
        self.name = name
        self.kind = kind
        self.detail = detail
        self.path = path
    }

    /// Reads a Claude Code tool call: its name and its `tool_input`.
    public init(claudeTool name: String, input: [String: Any]) {
        self.name = name
        func string(_ key: String) -> String? {
            (input[key] as? String).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
        }
        func fileName(_ key: String) -> String? { string(key).map { ($0 as NSString).lastPathComponent } }
        switch name {
        case "Edit", "MultiEdit", "Write", "NotebookEdit":
            kind = .edit
            detail = fileName("file_path") ?? fileName("notebook_path")
            path = string("file_path") ?? string("notebook_path")
        case "Read":
            kind = .read
            detail = fileName("file_path")
            path = string("file_path")
        case "Bash", "BashOutput", "PowerShell", "write_stdin":
            kind = .command
            // Codex may give a command as its words, with the shell's own in front: ["bash", "-lc", "make"].
            let words = input["command"] as? [String]
            let command = words.map { $0.count == 3 && $0[1].hasPrefix("-") && $0[1].contains("c") ? $0[2] : $0.joined(separator: " ") }
            detail = (command ?? string("command")).map(Self.firstLine)
        case "apply_patch":
            // Codex's edits: a patch naming the files it adds, changes or deletes.
            kind = .edit
            let files = (string("command") ?? string("input") ?? "").split(separator: "\n").compactMap { line -> String? in
                for marker in ["*** Update File: ", "*** Add File: ", "*** Delete File: "] where line.hasPrefix(marker) {
                    return String(line.dropFirst(marker.count)).trimmingCharacters(in: .whitespaces)
                }
                return nil
            }
            detail = files.first.map { ($0 as NSString).lastPathComponent + (files.count > 1 ? " and \(files.count - 1) more" : "") }
            path = files.count == 1 ? files[0] : nil
        case "Grep", "Glob", "LS":
            kind = .search
            detail = string("pattern") ?? fileName("path")
        case "WebFetch":
            kind = .web
            detail = string("url").flatMap { URL(string: $0)?.host() } ?? string("url")
        case "WebSearch":
            kind = .web
            detail = string("query")
        case "Task", "Agent":
            kind = .subagent
            detail = string("description")
        case "TodoWrite", "ExitPlanMode", "TaskCreate", "TaskUpdate":
            kind = .plan
            detail = nil
        default:
            kind = .other
            detail = nil
        }
    }

    /// What the agent is doing with it, as the status bar says it: "editing Pane.swift".
    public var activity: String {
        switch kind {
        case .edit: detail.map { "editing \($0)" } ?? "editing files"
        case .read: detail.map { "reading \($0)" } ?? "reading files"
        case .command: detail.map { "running \($0)" } ?? "running a command"
        case .search: detail.map { "searching for \($0)" } ?? "searching"
        case .web: detail.map { name == "WebSearch" ? "searching the web for \($0)" : "reading \($0)" } ?? "on the web"
        case .subagent: detail.map { "delegating: \($0)" } ?? "running a subagent"
        case .plan: "updating its plan"
        case .other: "using \(displayName)"
        }
    }

    /// What it asks permission for: "run swift test", "edit Pane.swift".
    public var request: String {
        switch kind {
        case .edit: detail.map { "edit \($0)" } ?? "edit files"
        case .read: detail.map { "read \($0)" } ?? "read files"
        case .command: detail.map { "run \($0)" } ?? "run a command"
        case .search: detail.map { "search for \($0)" } ?? "search files"
        case .web: detail.map { name == "WebSearch" ? "search the web for \($0)" : "fetch \($0)" } ?? "use the web"
        case .subagent: "start a subagent"
        case .plan: "change its plan"
        case .other: "use \(displayName)"
        }
    }

    /// The tool's name as people read it: an MCP tool's `mcp__github__create_issue` is "github create_issue".
    public var displayName: String {
        name.hasPrefix("mcp__") ? name.dropFirst(5).replacingOccurrences(of: "__", with: " ") : name
    }

    private static func firstLine(_ text: String) -> String {
        let line = text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: true).first.map(String.init) ?? text
        return line.count > 200 ? String(line.prefix(200)) + "…" : line
    }
}

/// A tool call an agent made while its command ran, kept with the command: a row under it in the
/// Commands sidebar, saved and restored with the pane.
public struct AgentStep: Codable, Equatable, Sendable {
    public enum Outcome: String, Codable, Sendable {
        case running, succeeded, failed
        /// Waiting for the user's permission.
        case waiting
        /// The command ended before the tool did.
        case stopped
    }

    public var name: String
    public var kind: AgentTool.Kind
    public var detail: String?
    public var path: String?
    public var started: Date
    public var duration: TimeInterval?
    public var outcome: Outcome

    public init(_ tool: AgentTool, started: Date, outcome: Outcome = .running) {
        name = tool.name
        kind = tool.kind
        detail = tool.detail
        path = tool.path
        self.started = started
        self.outcome = outcome
    }

    public var tool: AgentTool { AgentTool(name: name, kind: kind, detail: detail, path: path) }

    /// The tool's name as people read it: "Edit", "Bash", "github create_issue".
    public var displayName: String { tool.displayName }
}

/// One thing an agent's hooks reported.
public struct AgentEvent: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        /// A session began, or was resumed or cleared: the agent waits for a prompt.
        case sessionStarted
        /// The user sent a prompt: the agent is working.
        case promptSubmitted
        case toolStarted(AgentTool)
        /// The agent stopped to ask whether it may use a tool.
        case permissionRequested(AgentTool?)
        case toolFinished(AgentTool, failed: Bool)
        /// The agent waits for an answer, other than a permission: a question, or the next prompt.
        case waiting(Wait)
        /// It finished its turn.
        case stopped
        case sessionEnded
    }

    public enum Wait: Equatable, Sendable {
        /// It asked a question and waits for the answer.
        case question
        /// It's been idle a while at its prompt.
        case idle
    }

    /// The agent's program: `claude`.
    public var agent: String
    public var kind: Kind
    /// The event came from a subagent the agent started, not the agent itself.
    public var fromSubagent: Bool

    public init(agent: String, kind: Kind, fromSubagent: Bool = false) {
        self.agent = agent
        self.kind = kind
        self.fromSubagent = fromSubagent
    }

    /// Reads what a hook was given on stdin: Claude Code's, or Codex's, which has the same fields. Nil
    /// for events that don't change what the agent is doing.
    public init?(claudeHook data: Data, agent: String = "claude") {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let event = json["hook_event_name"] as? String else { return nil }
        self.agent = agent
        fromSubagent = json["agent_id"] != nil
        func tool() -> AgentTool? {
            guard let name = json["tool_name"] as? String else { return nil }
            var tool = AgentTool(claudeTool: name, input: json["tool_input"] as? [String: Any] ?? [:])
            // A patch names its files from where the agent works.
            if let path = tool.path, !path.hasPrefix("/"), let cwd = json["cwd"] as? String {
                tool.path = (cwd as NSString).appendingPathComponent(path)
            }
            return tool
        }
        switch event {
        case "SessionStart":
            kind = .sessionStarted
        case "UserPromptSubmit":
            kind = .promptSubmitted
        case "PreToolUse":
            guard let tool = tool() else { return nil }
            kind = .toolStarted(tool)
        case "PermissionRequest":
            kind = .permissionRequested(tool())
        case "PostToolUse", "PostToolUseFailure":
            guard let tool = tool() else { return nil }
            // A tool the user interrupted didn't fail.
            let interrupted = json["is_interrupt"] as? Bool == true
            kind = .toolFinished(tool, failed: event == "PostToolUseFailure" && !interrupted)
        case "Notification":
            switch json["notification_type"] as? String {
            case "permission_prompt": kind = .permissionRequested(nil)
            case "idle_prompt": kind = .waiting(.idle)
            case "elicitation_dialog", "agent_needs_input": kind = .waiting(.question)
            default: return nil
            }
        case "Stop":
            kind = .stopped
        case "SessionEnd":
            kind = .sessionEnded
        default:
            return nil
        }
    }
}

/// What an agent in a pane is doing, kept up from its events.
public struct AgentActivity: Equatable, Sendable {
    public enum Status: Equatable, Sendable {
        /// Working on a prompt.
        case working
        /// Stopped until the user answers: a permission, or a question.
        case needsYou
        /// Done with its turn, and the user hasn't looked yet.
        case finished
        /// Waiting for a prompt, nothing new to see.
        case ready
    }

    public enum Request: Equatable, Sendable {
        /// May it use this tool? Nil when the agent didn't say which.
        case permission(AgentTool?)
        case question
        /// Idle at its prompt for a while, before the user has seen what it did.
        case input
    }

    /// What one turn did, from the prompt to the end.
    public struct Tally: Equatable, Sendable {
        /// The files edited, each once.
        public var files: [String] = []
        public var commands = 0
        public var failures = 0

        public init() {}

        /// "Edited 3 files, ran 4 commands", "Ran 1 command, 1 failed"; nil when it did neither.
        public var summary: String? {
            var parts: [String] = []
            if !files.isEmpty { parts.append(files.count == 1 ? "edited \(files[0])" : "edited \(files.count) files") }
            if commands > 0 { parts.append("ran \(commands) command\(commands == 1 ? "" : "s")") }
            if failures > 0 { parts.append("\(failures) failed") }
            guard let first = parts.first else { return nil }
            return ([first.prefix(1).uppercased() + first.dropFirst()] + parts.dropFirst()).joined(separator: ", ")
        }
    }

    /// The agent's program: `claude`.
    public var agent: String
    public var status: Status
    /// When it took on its status.
    public var since: Date
    /// The tool it's using, while it works; nil while it thinks.
    public var tool: AgentTool?
    /// What it waits for, while it needs you.
    public var request: Request?
    /// When the turn began: the prompt the user sent.
    public var turnStarted: Date?
    public var tally = Tally()
    /// A permission it asked for that may not need the user: see `promotePendingPermission`.
    public var pendingPermission: AgentTool?
    /// Known from the agent's own hooks. Otherwise guessed from its output, and only shown, never alerted.
    public var reported: Bool

    public init(agent: String, status: Status = .ready, since: Date = Date(), reported: Bool = true) {
        self.agent = agent
        self.status = status
        self.since = since
        self.reported = reported
    }

    /// What's worth telling the user about, once the activity has changed.
    public enum Change: Equatable, Sendable {
        /// It asked for a permission: call `promotePendingPermission` a moment later.
        case permissionPending
        case needsYou
        /// The turn ended after `duration`.
        case finished(duration: TimeInterval?)
    }

    /// The agent's name, as people say it: "Claude".
    public var name: String { CodingAgents.label(of: agent) }

    /// Takes in an event. Returns what changed that may need the user, if anything.
    @discardableResult
    public mutating func apply(_ event: AgentEvent, at date: Date = Date()) -> Change? {
        reported = true
        switch event.kind {
        case .sessionStarted:
            enter(.ready, at: date)
            tally = Tally()
            turnStarted = nil
        case .promptSubmitted:
            enter(.working, at: date)
            tally = Tally()
            turnStarted = date
        case .toolStarted(let tool):
            // Asked a question, or got its permission and went on: working again.
            if status != .working { enter(.working, at: date) }
            pendingPermission = nil
            self.tool = tool
            if turnStarted == nil { turnStarted = date }
        case .permissionRequested(let tool?):
            // Asked at once, before the user is shown anything, and also when a rule or another hook
            // answers it: it only needs the user if nothing has come of it a moment later.
            pendingPermission = tool
            return .permissionPending
        case .permissionRequested(nil):
            // Claude Code's notice that the question has waited a few seconds.
            if status == .needsYou, case .permission = request { return nil }
            let asked = pendingPermission ?? tool
            enter(.needsYou, at: date)
            request = .permission(asked)
            return .needsYou
        case .toolFinished(let tool, let failed):
            if status == .needsYou { enter(.working, at: date) }
            if pendingPermission == tool { pendingPermission = nil }
            if self.tool == tool { self.tool = nil }
            if tool.kind == .edit, let file = tool.detail, !tally.files.contains(file) { tally.files.append(file) }
            if tool.kind == .command { tally.commands += 1 }
            if failed { tally.failures += 1 }
        case .waiting(let wait):
            switch wait {
            case .question:
                enter(.needsYou, at: date)
                request = .question
                return .needsYou
            case .idle:
                // Idle after a turn the user hasn't looked at yet keeps saying it's finished.
                guard status == .working else { return nil }
                enter(.needsYou, at: date)
                request = .input
                return .needsYou
            }
        case .stopped:
            // A subagent stopping isn't the turn ending.
            guard !event.fromSubagent else { return nil }
            let duration = turnStarted.map { date.timeIntervalSince($0) }
            enter(.finished, at: date)
            turnStarted = nil
            return .finished(duration: duration)
        case .sessionEnded:
            enter(.ready, at: date)
        }
        return nil
    }

    /// A permission it asked for a moment ago is still unanswered: it waits for the user.
    @discardableResult
    public mutating func promotePendingPermission(at date: Date = Date()) -> Change? {
        guard let tool = pendingPermission else { return nil }
        enter(.needsYou, at: date)
        request = .permission(tool)
        return .needsYou
    }

    /// The user looked at the pane: a finished turn has been seen.
    public mutating func acknowledge(at date: Date = Date()) {
        if status == .finished { enter(.ready, at: date) }
    }

    private mutating func enter(_ status: Status, at date: Date) {
        if self.status != status { since = date }
        self.status = status
        if status != .working { tool = nil }
        if status != .needsYou { request = nil }
        pendingPermission = nil
    }

    /// One line on what it's doing, for the status bar: "editing Pane.swift", "wants to run swift test".
    public var headline: String {
        switch status {
        case .working:
            guard reported else { return "working" }
            return tool?.activity ?? "thinking"
        case .needsYou:
            switch request {
            case .permission(let tool?): return "wants to \(tool.request)"
            case .permission(nil): return "needs your permission"
            case .question: return "has a question"
            case .input, nil: return "waiting for you"
            }
        case .finished:
            return tally.summary.map { "finished: " + $0.prefix(1).lowercased() + $0.dropFirst() } ?? "finished"
        case .ready:
            return reported ? "ready" : "quiet"
        }
    }

    /// The notification for a change: its title and what goes under it.
    public func notification(for change: Change) -> (title: String, body: String) {
        switch change {
        case .needsYou:
            switch request {
            case .permission(let tool?): return ("\(name) wants to \(tool.request)", "Waiting for your permission")
            case .permission(nil): return ("\(name) needs your permission", "Waiting for your answer")
            case .question: return ("\(name) has a question", "Waiting for your answer")
            case .input, nil: return ("\(name) is waiting for you", "Its turn is over")
            }
        case .permissionPending:
            return notification(for: .needsYou)
        case .finished(let duration):
            let summary = tally.summary ?? "Done"
            return ("\(name) finished", duration.map { "\(summary) in \(Formatting.duration($0))" } ?? summary)
        }
    }
}

extension Formatting {
    /// A clock for how long something has waited: `0:42`, `4:12`, `1:05:00`.
    public static func clock(_ seconds: TimeInterval) -> String {
        let total = Int(max(0, seconds))
        let (hours, minutes, rest) = (total / 3600, (total % 3600) / 60, total % 60)
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, rest) : String(format: "%d:%02d", minutes, rest)
    }
}

/// The folder a pane's agents leave their events in: the hook script writes each event to a file
/// of its own, which the pane reads, oldest first, and deletes.
///
/// A file per event rather than an escape sequence to the terminal: the agent draws its own screen
/// on that terminal, and a sequence written in the middle of its output would break it. Files also
/// work whatever the agent's hooks have as a terminal, and an event can be as large as it likes.
public struct AgentEventFolder: Sendable {
    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    /// The default parent of each pane's folder, in the user's temporary folder.
    public static let standardParent = FileManager.default.temporaryDirectory.appendingPathComponent("codec-agent-events", isDirectory: true)

    /// Makes the folder, for the user only.
    public func create(fileManager: FileManager = .default) throws {
        try fileManager.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    public func remove(fileManager: FileManager = .default) {
        try? fileManager.removeItem(at: url)
    }

    /// The events waiting in the folder, oldest first, and takes them out of it. Files the hook is
    /// still writing (their names start with a dot) wait for the next time.
    public func drain(fileManager: FileManager = .default) -> [AgentEvent] {
        let keys: [URLResourceKey] = [.creationDateKey]
        guard let files = try? fileManager.contentsOfDirectory(at: url, includingPropertiesForKeys: keys,
                                                               options: [.skipsHiddenFiles]) else { return [] }
        let dated = files.filter { $0.pathExtension == "json" }.map { file in
            (file, (try? file.resourceValues(forKeys: Set(keys)).creationDate) ?? .distantPast)
        }
        let ordered = dated.sorted { $0.1 == $1.1 ? $0.0.lastPathComponent < $1.0.lastPathComponent : $0.1 < $1.1 }
        var events: [AgentEvent] = []
        for (file, _) in ordered {
            defer { try? fileManager.removeItem(at: file) }
            // `claude-1734567890-4242.json`: the agent, from the hook's argument.
            let agent = file.lastPathComponent.split(separator: "-").first.map(String.init) ?? "claude"
            guard let data = try? Data(contentsOf: file), let event = AgentEvent(claudeHook: data, agent: agent) else { continue }
            events.append(event)
        }
        return events
    }
}

/// The hook script, and the entries that make Claude Code run it, in `~/.claude/settings.json`.
public struct AgentHooks: Sendable {
    /// Where the script is installed.
    public let script: URL

    public init(script: URL) {
        self.script = script
    }

    /// An agent whose hooks can run the script: its program, the events it reports to Codec, and where
    /// its hooks are set. Claude Code and Codex share a format: `{"hooks": {event: [{matcher, hooks}]}}`.
    public struct Agent: Equatable, Sendable {
        /// Its program, given to the script so the pane knows who's speaking: `claude`.
        public let program: String
        public let events: [String]
        /// The file its hooks are kept in, from the home folder.
        public let file: String

        /// The hooks file in the user's home folder.
        public var settings: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(file) }

        public static let claude = Agent(program: "claude", events: [
            "SessionStart", "UserPromptSubmit", "PreToolUse", "PermissionRequest", "PostToolUse", "PostToolUseFailure",
            "Notification", "Stop", "SessionEnd",
        ], file: ".claude/settings.json")

        /// Codex has no notices (a permission is known from its request alone) and no failure event of
        /// its own. It runs new hooks only once the user trusts them, with `/hooks` in Codex.
        public static let codex = Agent(program: "codex", events: [
            "SessionStart", "UserPromptSubmit", "PreToolUse", "PermissionRequest", "PostToolUse", "Stop", "SessionEnd",
        ], file: ".codex/hooks.json")
    }

    /// The events Claude Code reports to Codec.
    public static var claudeEvents: [String] { Agent.claude.events }
    /// The ones that match on a tool's name.
    static let toolEvents: Set<String> = ["PreToolUse", "PermissionRequest", "PostToolUse", "PostToolUseFailure"]

    /// The standard place for Claude Code's own settings.
    public static var claudeSettings: URL { Agent.claude.settings }

    /// The script Claude Code runs for each event, with the event as JSON on stdin and the agent's name
    /// as its argument. Outside Codec (no `CODEC_AGENT_EVENTS`) it does nothing. It never prints and
    /// always succeeds, so it can't change what the agent does.
    public static let scriptText = """
        #!/bin/sh
        # Codec: hands a coding agent's hook event to the Codec pane the agent runs in, as a file in the
        # folder that pane gave it. Prints nothing and always succeeds, so the agent carries on as before.
        dir=$CODEC_AGENT_EVENTS
        if [ -z "$dir" ] || [ ! -d "$dir" ]; then
          cat >/dev/null
          exit 0
        fi
        name="${1:-claude}-$(date +%s)-$$"
        cat > "$dir/.$name" 2>/dev/null && mv -f "$dir/.$name" "$dir/$name.json" 2>/dev/null
        exit 0

        """

    /// Writes the script, replacing an older one.
    public func installScript(fileManager: FileManager = .default) throws {
        try fileManager.createDirectory(at: script.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.scriptText.write(to: script, atomically: true, encoding: .utf8)
        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
    }

    /// The command line in the settings: the script, quoted for `sh`, and the agent.
    public func command(agent: String = "claude") -> String {
        "'" + script.path.replacingOccurrences(of: "'", with: "'\\''") + "' " + agent
    }

    /// Whether Claude Code's settings run the script for each event Codec needs.
    public enum State: Equatable, Sendable {
        case installed
        /// Some events, or a script elsewhere (an older Codec): installing again puts it right.
        case outdated
        case notInstalled
        /// The settings file isn't JSON Codec can read; it's left alone.
        case unreadable
    }

    public func state(settings: URL, for agent: Agent = .claude) -> State {
        guard let data = try? Data(contentsOf: settings) else { return .notInstalled }
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return .unreadable }
        let hooks = json["hooks"] as? [String: Any] ?? [:]
        var current = 0, codec = 0
        for event in agent.events {
            let commands = Self.commands(in: hooks[event])
            if commands.contains(command(agent: agent.program)) { current += 1 }
            if commands.contains(where: Self.isCodecCommand) { codec += 1 }
        }
        if current == agent.events.count { return .installed }
        return codec > 0 ? .outdated : .notInstalled
    }

    public enum InstallError: Error, LocalizedError {
        case unreadable(URL)

        public var errorDescription: String? {
            switch self {
            case .unreadable(let url):
                "\((url.path as NSString).abbreviatingWithTildeInPath) isn’t JSON that Codec can read, so Codec left it alone."
            }
        }
    }

    /// Adds Codec's entries to an agent's hooks, keeping everything else in the file. Leaves a copy of
    /// the file as it was beside it (`settings.json.before-codec`) when it had none of them yet.
    public func install(settings: URL, for agent: Agent = .claude, fileManager: FileManager = .default) throws {
        try update(settings, backingUp: true, fileManager: fileManager) {
            Self.adding(command(agent: agent.program), to: $0, events: agent.events)
        }
    }

    /// Takes Codec's entries out of an agent's hooks, and nothing else.
    public func remove(settings: URL, fileManager: FileManager = .default) throws {
        guard fileManager.fileExists(atPath: settings.path) else { return }
        try update(settings, backingUp: false, fileManager: fileManager, Self.removingCodec)
    }

    private func update(_ settings: URL, backingUp: Bool, fileManager: FileManager,
                        _ change: ([String: Any]) -> [String: Any]) throws {
        var json: [String: Any] = [:]
        if let data = try? Data(contentsOf: settings) {
            guard let read = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                throw InstallError.unreadable(settings)
            }
            json = read
            let hooks = read["hooks"] as? [String: Any] ?? [:]
            let isTheirs = !hooks.values.contains { Self.commands(in: $0).contains(where: Self.isCodecCommand) }
            if backingUp, isTheirs { try data.write(to: settings.appendingPathExtension("before-codec"), options: .atomic) }
        }
        try fileManager.createDirectory(at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: change(json), options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try (data + Data("\n".utf8)).write(to: settings, options: .atomic)
    }

    /// The settings with `command` run for each of Codec's events, in place of any Codec command.
    public static func adding(_ command: String, to settings: [String: Any],
                              events: [String] = Agent.claude.events) -> [String: Any] {
        var settings = removingCodec(settings)
        var hooks = settings["hooks"] as? [String: Any] ?? [:]
        for event in events {
            var groups = hooks[event] as? [Any] ?? []
            var group: [String: Any] = ["hooks": [["type": "command", "command": command, "timeout": 10] as [String: Any]]]
            if toolEvents.contains(event) { group["matcher"] = "*" }
            groups.append(group)
            hooks[event] = groups
        }
        settings["hooks"] = hooks
        return settings
    }

    /// The settings without any of Codec's commands, and without the groups and events only they were in.
    public static func removingCodec(_ settings: [String: Any]) -> [String: Any] {
        guard var hooks = settings["hooks"] as? [String: Any] else { return settings }
        for (event, value) in hooks {
            guard let groups = value as? [Any] else { continue }
            let kept = groups.compactMap { group -> Any? in
                guard var group = group as? [String: Any], let handlers = group["hooks"] as? [Any] else { return group }
                let others = handlers.filter { handler in
                    guard let command = (handler as? [String: Any])?["command"] as? String else { return true }
                    return !isCodecCommand(command)
                }
                guard others.count != handlers.count else { return group }
                guard !others.isEmpty else { return nil }
                group["hooks"] = others
                return group
            }
            hooks[event] = kept.isEmpty ? nil : kept
        }
        var settings = settings
        settings["hooks"] = hooks.isEmpty ? nil : hooks
        return settings
    }

    /// The command lines of an event's entries.
    static func commands(in event: Any?) -> [String] {
        (event as? [Any] ?? []).flatMap { group in
            ((group as? [String: Any])?["hooks"] as? [Any] ?? []).compactMap { ($0 as? [String: Any])?["command"] as? String }
        }
    }

    /// A command line that runs Codec's script, wherever it was installed.
    static func isCodecCommand(_ command: String) -> Bool {
        command.contains("/Codec/shell-integration/agent-hook")
    }
}
