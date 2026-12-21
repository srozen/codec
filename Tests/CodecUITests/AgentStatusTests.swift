import Testing
import AppKit
import CryptoKit
import CodecCore
@testable import CodecUI

@Suite("Coding agents", .serialized, .timeLimit(.minutes(1)))
@MainActor
struct AgentStatusTests {
    /// Leaves an event in the pane's folder, as the hook script does.
    private func report(_ event: String, _ fields: [String: Any] = [:], to pane: Pane) throws {
        var json: [String: Any] = ["hook_event_name": event, "session_id": "s1", "cwd": pane.session.directory]
        json.merge(fields) { $1 }
        let data = try JSONSerialization.data(withJSONObject: json)
        try data.write(to: pane.agentEvents.url.appendingPathComponent("claude-\(UUID().uuidString).json"))
    }

    @Test func givesTheShellAFolderForItsAgents() throws {
        let env = try TestEnvironment()
        defer { env.tearDown() }
        let pane = env.makePane()
        defer { pane.shutDown() }
        let folder = pane.agentEvents.url
        #expect(pane.shellEnvironment(shell: "/bin/bash")["CODEC_AGENT_EVENTS"] == folder.path)
        var isDirectory: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory) && isDirectory.boolValue)

        env.preferences.showAgentStatus = false
        #expect(pane.shellEnvironment(shell: "/bin/zsh")["CODEC_AGENT_EVENTS"] == nil)

        pane.shutDown()
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }

    @Test func followsWhatTheHooksReport() async throws {
        let env = try TestEnvironment()
        defer { env.tearDown() }
        let pane = env.makePane()
        defer { pane.shutDown() }

        try report("UserPromptSubmit", ["prompt": "fix the resize bug"], to: pane)
        try report("PreToolUse", ["tool_name": "Edit", "tool_input": ["file_path": "/code/Pane.swift"]], to: pane)
        #expect(await waitUntil { pane.session.agent?.headline == "editing Pane.swift" })
        #expect(pane.session.agent?.reported == true)
        #expect(pane.session.agent?.status == .working)
        // The folder is emptied as it's read.
        #expect(await waitUntil { (try? FileManager.default.contentsOfDirectory(atPath: pane.agentEvents.url.path))?.isEmpty == true })

        try report("SessionEnd", ["reason": "prompt_input_exit"], to: pane)
        #expect(await waitUntil { pane.session.agent == nil })
    }

    @Test func callsYouWhenItWaitsInAPaneYouArentLookingAt() async throws {
        let env = try TestEnvironment()
        defer { env.tearDown() }
        let host = FakeHost()
        let pane = env.makePane(host: host)
        defer { pane.shutDown() }
        let test = ["tool_name": "Bash", "tool_input": ["command": "swift test"]] as [String: Any]

        pane.handle(AgentEvent(agent: "claude", kind: .promptSubmitted))
        pane.handle(AgentEvent(claudeHook: try JSONSerialization.data(withJSONObject: ["hook_event_name": "PreToolUse"].merging(test) { $1 }))!)
        pane.handle(AgentEvent(claudeHook: try JSONSerialization.data(withJSONObject: ["hook_event_name": "PermissionRequest"].merging(test) { $1 }))!)
        // Not at once: a rule may answer it.
        #expect(pane.session.agent?.status == .working)
        #expect(env.notifier.posted.isEmpty)

        #expect(await waitUntil { pane.session.agent?.status == .needsYou })
        #expect(pane.session.agent?.headline == "wants to run swift test")
        #expect(pane.session.needsAttention)
        #expect(env.notifier.posted.map(\.title) == ["Claude wants to run swift test"])
        #expect(env.notifier.posted.first?.body.hasPrefix("Waiting for your permission · ") == true)
        #expect(env.sounds.played == [.call])
    }

    @Test func aPermissionARuleAnswersNeverCalls() async throws {
        let env = try TestEnvironment()
        defer { env.tearDown() }
        let pane = env.makePane(host: FakeHost())
        defer { pane.shutDown() }
        let test = AgentTool(name: "Bash", kind: .command, detail: "swift test")
        pane.handle(AgentEvent(agent: "claude", kind: .toolStarted(test)))
        pane.handle(AgentEvent(agent: "claude", kind: .permissionRequested(test)))
        pane.handle(AgentEvent(agent: "claude", kind: .toolFinished(test, failed: false)))
        try await Task.sleep(for: .seconds(Pane.permissionGrace + 0.5))
        #expect(pane.session.agent?.status == .working)
        #expect(env.notifier.posted.isEmpty)
    }

    @Test func saysWhenALongTurnFinishesOutOfSight() throws {
        let env = try TestEnvironment()
        defer { env.tearDown() }
        let host = FakeHost()
        let pane = env.makePane(host: host)
        defer { pane.shutDown() }
        let now = Date()
        let edit = AgentTool(name: "Edit", kind: .edit, detail: "Pane.swift")
        pane.handle(AgentEvent(agent: "claude", kind: .promptSubmitted), at: now - 130)
        pane.handle(AgentEvent(agent: "claude", kind: .toolFinished(edit, failed: false)), at: now - 60)
        pane.handle(AgentEvent(agent: "claude", kind: .stopped), at: now)
        #expect(pane.session.agent?.status == .finished)
        #expect(env.notifier.posted.map(\.title) == ["Claude finished"])
        #expect(env.notifier.posted.first?.body.hasPrefix("Edited Pane.swift in 2m 10s · ") == true)

        // Looking at it puts it back to waiting for a prompt.
        pane.didComeToFront()
        #expect(pane.session.agent?.status == .ready)
        #expect(!pane.session.needsAttention)
    }

    @Test func staysQuietAboutWhatYouCanSee() throws {
        let env = try TestEnvironment()
        defer { env.tearDown() }
        let host = FakeHost()
        host.inFront = true
        let pane = env.makePane(host: host)
        defer { pane.shutDown() }
        pane.handle(AgentEvent(agent: "claude", kind: .promptSubmitted), at: Date() - 300)
        pane.handle(AgentEvent(agent: "claude", kind: .waiting(.question)))
        #expect(pane.session.agent?.status == .needsYou)
        pane.handle(AgentEvent(agent: "claude", kind: .stopped))
        #expect(env.notifier.posted.isEmpty)
        #expect(!pane.session.needsAttention)
    }

    @Test func turnedOffItShowsNothing() throws {
        let env = try TestEnvironment()
        defer { env.tearDown() }
        env.preferences.showAgentStatus = false
        let pane = env.makePane()
        defer { pane.shutDown() }
        try report("UserPromptSubmit", ["prompt": "hi"], to: pane)
        pane.readAgentEvents()
        #expect(pane.session.agent == nil)
    }

    /// An agent without hooks: known by its name, working while it prints and quiet otherwise, in
    /// grey, and never alerting.
    @Test func guessesAtAnAgentThatDoesntReport() async throws {
        let env = try TestEnvironment(shell: "/bin/zsh", integration: true)
        defer { env.tearDown() }
        // Kept from the user's own configuration; any command called claude will do.
        let config = env.directory.appendingPathComponent("zdotdir")
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        try "PS1='%# '\nalias claude='sleep 30'\n".write(to: config.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)
        setenv("ZDOTDIR", config.path, 1)
        let pane = env.makePane(host: FakeHost())
        unsetenv("ZDOTDIR")
        defer { pane.shutDown() }
        #expect(await waitUntil { pane.isAtCommandLine })
        try await Task.sleep(for: .milliseconds(200))
        pane.terminal.send(txt: "claude\r")
        #expect(await waitUntil { pane.session.agent != nil })
        let agent = try #require(pane.session.agent)
        #expect(!agent.reported)
        #expect(pane.session.title == "claude · \(env.directory.lastPathComponent)")
        // Nothing printed: quiet.
        #expect(await waitUntil { pane.session.agent?.headline == "quiet" })
        #expect(env.notifier.posted.isEmpty)

        pane.terminal.send(txt: "\u{03}")
        #expect(await waitUntil { pane.session.agent == nil })
    }

    /// The agent's tool calls, under its command in the Commands sidebar: the newest few, the rest on
    /// asking; a file it edited opens at a click.
    @Test func listsItsToolCallsUnderItsCommand() async throws {
        let env = try TestEnvironment()
        defer { env.tearDown() }
        let controller = TerminalWindowController(directory: env.directory.path, environment: env.environment)
        controller.window?.setContentSize(NSSize(width: 1100, height: 600))
        defer {
            controller.model.tabs.flatMap(\.panes).forEach { $0.shutDown() }
            controller.window?.close()
        }
        let pane = try #require(controller.model.selected?.focused)
        let host = FakeHost()
        pane.host = host
        let file = env.directory.appendingPathComponent("Pane.swift")
        try "struct Pane {}\n".write(to: file, atomically: true, encoding: .utf8)
        // As shell integration reports it: claude started.
        pane.timeline.begin(command: "claude", directory: env.directory.path, started: Date(), block: nil, usualDuration: nil)
        let edit = AgentTool(name: "Edit", kind: .edit, detail: "Pane.swift", path: file.path)
        let test = AgentTool(name: "Bash", kind: .command, detail: "swift test")
        pane.handle(AgentEvent(agent: "claude", kind: .promptSubmitted))
        pane.handle(AgentEvent(agent: "claude", kind: .toolStarted(edit)))
        pane.handle(AgentEvent(agent: "claude", kind: .toolFinished(edit, failed: false)))
        pane.handle(AgentEvent(agent: "claude", kind: .toolStarted(test)))
        pane.handle(AgentEvent(agent: "claude", kind: .permissionRequested(nil)))
        #expect(pane.timeline.running?.agentSteps?.map(\.outcome) == [.succeeded, .waiting])

        controller.toggleCommandTimeline(nil)
        controller.window?.layoutIfNeeded()
        let sidebar = controller.timelineSidebar!
        sidebar.reload()
        let entry = try #require(pane.timeline.running)
        let steps = try #require(entry.agentSteps)
        #expect(sidebar.rows.suffix(3) == [.entry(entry), .step(steps[0], entryID: entry.id), .step(steps[1], entryID: entry.id)])
        let row = try #require(sidebar.rows.lastIndex { if case .step = $0 { true } else { false } })
        let cell = try #require(sidebar.table.view(atColumn: 0, row: row, makeIfNecessary: true) as? TimelineStepCell)
        #expect(cell.shown == ("Bash", "swift test", "needs you"))

        sidebar.open(steps[0], from: pane)
        #expect(host.openedFiles == [file])

        // A long session: the newest steps, and one row for the older ones until it's clicked.
        for index in 0..<10 {
            let read = AgentTool(name: "Read", kind: .read, detail: "\(index).swift")
            pane.handle(AgentEvent(agent: "claude", kind: .toolStarted(read)))
        }
        sidebar.reload()
        let earlier = try #require(sidebar.rows.firstIndex { if case .earlierSteps = $0 { true } else { false } })
        #expect(sidebar.rows[earlier] == .earlierSteps(4, entryID: entry.id))
        #expect(sidebar.rows.count - earlier - 1 == CommandTimelineSidebar.recentSteps)
    }

    @Test func showsTheMostUrgentAgentOfATab() {
        var working = AgentActivity(agent: "claude", status: .working)
        let needsYou = AgentActivity(agent: "codex", status: .needsYou)
        let guessed = AgentActivity(agent: "aider", status: .working, reported: false)
        #expect(AgentActivity.mostUrgent([working, needsYou, guessed])?.agent == "codex")
        #expect(AgentActivity.mostUrgent([guessed, working])?.agent == "claude")
        working.status = .finished
        #expect(AgentActivity.mostUrgent([guessed, working])?.status == .finished)
        #expect(AgentActivity.mostUrgent([]) == nil)
    }

    @Test func showsTheLogosTheirMakersSupply() throws {
        let claude = try #require(AgentLogo.image(for: "claude", dark: true))
        #expect(claude.image.size.width > 0)
        // The Blossom in white on dark themes, in black on light ones.
        let dark = try #require(AgentLogo.image(for: "codex", dark: true))
        let light = try #require(AgentLogo.image(for: "codex", dark: false))
        #expect(dark.image !== light.image)
        // Every agent Codec knows has one, in both kinds of theme; anything else wears Codec's badge.
        for agent in CodingAgents.names.keys {
            #expect(AgentLogo.image(for: agent, dark: true) != nil, "\(agent)")
            #expect(AgentLogo.image(for: agent, dark: false) != nil, "\(agent)")
        }
        #expect(AgentLogo.image(for: "devin", dark: true) == nil)
    }

    /// Their makers' terms allow the logos only as supplied: these are the files as downloaded.
    @Test func logosAreTheFilesAsSupplied() throws {
        let expected = [
            "aider-icon.png": "6efbd1fc700f455630b59d233aa37bfc764cffb0bcb255a42e73837f12497a2b",
            "amp-app-icon.svg": "40c79d8c7baa04c2fee214cc1c66a9797eb6aa96bec6c5b20c7d12cd66490696",
            "claude-spark.svg": "6d53db4be375e899c937c26cf16684a80d6e869b1928d72b37748bef2560e219",
            "crush-icon.png": "a41177d5afbdbc6838526d0a1b62076a686a18d2949e262eb405a2142dd082f2",
            "cursor-cube-dark.svg": "cd0e3e5d8991a4cdd4577f8896cd063105207665165c73e25a1ff918dd367eb7",
            "cursor-cube-light.svg": "c483c02f78eb2619778fdd959e72a9adfac4844854472cd2653d4cbfd60e4d71",
            "gemini-cli-icon.png": "351e9f5b1bf863d738cd7be4ed040a625a1419450ae7fc490143e4042b7c2438",
            "goose-icon.svg": "b4a9ab0aa1da378732f41c0e00733e7a37c9b97bab368ea6fddc25821ddbefc2",
            "goose.svg": "83e0df4a1f707f56112eaebca94ba0644d8ed0f35b77f7165316918b844c3ed0",
            "openai-blossom-black.svg": "75c1e9fffa5e8c437bec1d67197a73992bca45d166c6ff23215185dea8fae92a",
            "openai-blossom-white.svg": "01d158767c4eec0e47bd617e67759c33da0accd1438be1a8d29dfdb99ce87285",
            "opencode-logo-dark.svg": "c6e736136fe3c57f98ea73228907c6ac7cc1ced6216ddef1feb637d84737a2b5",
            "opencode-logo-light.svg": "0192e1384d474d2d2d4fef81c02bf6aa0d75d2d47b28a529e86c01a1664c842a",
            "qwen-code-logo.svg": "24156c849c9124505e13b38c6583a9d5d85a1f57d996c324d967f480a4d88696",
        ]
        for (name, digest) in expected {
            let url = try #require(AgentLogo.location(of: name))
            #expect(SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined() == digest, "\(name)")
        }
        let used = Set(AgentLogo.logos.values.flatMap { [$0.dark, $0.light] })
        #expect(used == Set(expected.keys))
    }

    @Test func clocksShowTheirColon() {
        let glyphs = SevenSegment.glyphs("4:12")
        #expect(glyphs.count == 3)
        #expect(glyphs.map(\.colon) == [true, false, false])
        #expect(glyphs.allSatisfy { !$0.dot })
    }

    @Test func amberCallsInADifferentColorFromItsAccent() {
        for theme in CodecTheme.all {
            #expect(theme.call != theme.accent, "\(theme.name)")
        }
        #expect(CodecTheme.amber.call == CodecTheme.amber.ansi[14])
    }
}
