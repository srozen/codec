import Testing
import Foundation
@testable import CodecCore

/// What a Claude Code hook is given on stdin, as JSON.
func claudeHook(_ event: String, _ fields: [String: Any] = [:]) -> Data {
    var json: [String: Any] = ["hook_event_name": event, "session_id": "abc", "cwd": "/tmp", "transcript_path": "/tmp/t.jsonl"]
    json.merge(fields) { $1 }
    return try! JSONSerialization.data(withJSONObject: json)
}

@Suite("Agent events")
struct AgentEventTests {
    @Test func namesKnownAgents() {
        #expect(CodingAgents.displayName(of: "claude") == "Claude")
        #expect(CodingAgents.displayName(of: "/opt/homebrew/bin/codex") == "Codex")
        #expect(CodingAgents.displayName(of: "vim") == nil)
        #expect(CodingAgents.label(of: "vim") == "vim")
    }

    @Test func badgesTellAgentsApart() {
        #expect(CodingAgents.marks.keys.sorted() == CodingAgents.names.keys.sorted())
        let marks = Array(CodingAgents.marks.values)
        #expect(Set(marks.map(\.letters)).count == marks.count)
        #expect(Set(marks.map(\.color)).count == marks.count)
        #expect(CodingAgents.mark(of: "claude").letters == "Cl")
        #expect(CodingAgents.mark(of: "/opt/homebrew/bin/codex").letters == "Cx")
        // One Codec doesn't know still gets letters of its own.
        #expect(CodingAgents.mark(of: "devin").letters == "De")
        // Each badge's letters read on it: black or white, whichever contrasts more, at 4.5:1 or better.
        for mark in marks {
            let contrast = mark.wantsDarkInk ? (mark.luminance + 0.05) / 0.05 : 1.05 / (mark.luminance + 0.05)
            #expect(contrast >= 4.5, "\(mark.letters): \(contrast)")
        }
    }

    @Test func readsToolCalls() throws {
        let edit = try #require(AgentEvent(claudeHook: claudeHook("PreToolUse", [
            "tool_name": "Edit", "tool_input": ["file_path": "/code/codec/Sources/CodecUI/Pane.swift", "old_string": "a"],
        ])))
        #expect(edit.kind == .toolStarted(AgentTool(name: "Edit", kind: .edit, detail: "Pane.swift")))

        let bash = try #require(AgentEvent(claudeHook: claudeHook("PreToolUse", [
            "tool_name": "Bash", "tool_input": ["command": "swift build -j 2\nswift test", "description": "Build"],
        ])))
        #expect(bash.kind == .toolStarted(AgentTool(name: "Bash", kind: .command, detail: "swift build -j 2")))

        let fetch = try #require(AgentEvent(claudeHook: claudeHook("PreToolUse", [
            "tool_name": "WebFetch", "tool_input": ["url": "https://docs.swift.org/swift-book/", "prompt": "x"],
        ])))
        #expect(fetch.kind == .toolStarted(AgentTool(name: "WebFetch", kind: .web, detail: "docs.swift.org")))
    }

    @Test func toldWhatToolsDo() {
        #expect(AgentTool(name: "Edit", kind: .edit, detail: "Pane.swift").activity == "editing Pane.swift")
        #expect(AgentTool(name: "Bash", kind: .command, detail: "swift test").request == "run swift test")
        #expect(AgentTool(name: "Grep", kind: .search, detail: "sizeChanged").activity == "searching for sizeChanged")
        #expect(AgentTool(name: "WebSearch", kind: .web, detail: "SwiftTerm").activity == "searching the web for SwiftTerm")
        let mcp = AgentTool(claudeTool: "mcp__github__create_issue", input: [:])
        #expect(mcp.kind == .other)
        #expect(mcp.activity == "using github create_issue")
    }

    @Test func readsTheTurnAndWhatItWaitsFor() {
        func kind(_ data: Data) -> AgentEvent.Kind? { AgentEvent(claudeHook: data)?.kind }
        #expect(kind(claudeHook("UserPromptSubmit", ["prompt": "fix it"])) == .promptSubmitted)
        #expect(kind(claudeHook("Stop", ["stop_hook_active": false])) == .stopped)
        #expect(kind(claudeHook("SessionStart", ["source": "startup"])) == .sessionStarted)
        #expect(kind(claudeHook("SessionEnd", ["reason": "prompt_input_exit"])) == .sessionEnded)
        #expect(kind(claudeHook("Notification", ["message": "Claude needs your permission", "notification_type": "permission_prompt"]))
                == .permissionRequested(nil))
        #expect(kind(claudeHook("Notification", ["notification_type": "idle_prompt"])) == .waiting(.idle))
        #expect(kind(claudeHook("Notification", ["notification_type": "elicitation_dialog"])) == .waiting(.question))
        // Nothing to show for these.
        #expect(kind(claudeHook("Notification", ["notification_type": "auth_success"])) == nil)
        #expect(kind(claudeHook("PreCompact")) == nil)
        #expect(AgentEvent(claudeHook: Data("not json".utf8)) == nil)
    }

    @Test func toldAFailureFromAnInterruption() {
        let input: [String: Any] = ["tool_name": "Bash", "tool_input": ["command": "swift test"], "error": "exit 1"]
        #expect(AgentEvent(claudeHook: claudeHook("PostToolUseFailure", input))?.kind
                == .toolFinished(AgentTool(name: "Bash", kind: .command, detail: "swift test"), failed: true))
        var interrupted = input
        interrupted["is_interrupt"] = true
        #expect(AgentEvent(claudeHook: claudeHook("PostToolUseFailure", interrupted))?.kind
                == .toolFinished(AgentTool(name: "Bash", kind: .command, detail: "swift test"), failed: false))
    }

    @Test func toldWhenASubagentStops() {
        #expect(AgentEvent(claudeHook: claudeHook("Stop"))?.fromSubagent == false)
        #expect(AgentEvent(claudeHook: claudeHook("Stop", ["agent_id": "a1", "agent_type": "Explore"]))?.fromSubagent == true)
    }
}

@Suite("Agent activity")
struct AgentActivityTests {
    let start = Date(timeIntervalSinceReferenceDate: 1000)
    let test = AgentTool(name: "Bash", kind: .command, detail: "swift test")
    let edit = AgentTool(name: "Edit", kind: .edit, detail: "Pane.swift")

    @Test func followsATurn() {
        var activity = AgentActivity(agent: "claude")
        #expect(activity.headline == "ready")
        activity.apply(AgentEvent(agent: "claude", kind: .promptSubmitted), at: start)
        #expect(activity.status == .working)
        #expect(activity.headline == "thinking")
        activity.apply(AgentEvent(agent: "claude", kind: .toolStarted(edit)), at: start + 1)
        #expect(activity.headline == "editing Pane.swift")
        activity.apply(AgentEvent(agent: "claude", kind: .toolFinished(edit, failed: false)), at: start + 2)
        #expect(activity.headline == "thinking")
        activity.apply(AgentEvent(agent: "claude", kind: .toolStarted(test)), at: start + 3)
        activity.apply(AgentEvent(agent: "claude", kind: .toolFinished(test, failed: true)), at: start + 9)
        let change = activity.apply(AgentEvent(agent: "claude", kind: .stopped), at: start + 75)
        #expect(change == .finished(duration: 75))
        #expect(activity.status == .finished)
        #expect(activity.since == start + 75)
        #expect(activity.headline == "finished: edited Pane.swift, ran 1 command, 1 failed")
        #expect(activity.notification(for: change!) == ("Claude finished", "Edited Pane.swift, ran 1 command, 1 failed in 1m 15s"))
        activity.acknowledge(at: start + 80)
        #expect(activity.status == .ready)
    }

    @Test func waitsAMomentBeforeAPermissionNeedsTheUser() {
        var activity = AgentActivity(agent: "claude")
        activity.apply(AgentEvent(agent: "claude", kind: .promptSubmitted), at: start)
        activity.apply(AgentEvent(agent: "claude", kind: .toolStarted(test)), at: start + 1)
        #expect(activity.apply(AgentEvent(agent: "claude", kind: .permissionRequested(test)), at: start + 1) == .permissionPending)
        #expect(activity.status == .working)

        // Answered by a rule: it went on, and never needed anyone.
        activity.apply(AgentEvent(agent: "claude", kind: .toolFinished(test, failed: false)), at: start + 2)
        #expect(activity.promotePendingPermission(at: start + 3) == nil)
        #expect(activity.status == .working)

        // Not answered: it needs the user.
        activity.apply(AgentEvent(agent: "claude", kind: .toolStarted(edit)), at: start + 4)
        activity.apply(AgentEvent(agent: "claude", kind: .permissionRequested(edit)), at: start + 4)
        #expect(activity.promotePendingPermission(at: start + 6) == .needsYou)
        #expect(activity.status == .needsYou)
        #expect(activity.since == start + 6)
        #expect(activity.headline == "wants to edit Pane.swift")
        #expect(activity.notification(for: .needsYou) == ("Claude wants to edit Pane.swift", "Waiting for your permission"))
        // Claude Code's own notice a few seconds later says nothing new.
        #expect(activity.apply(AgentEvent(agent: "claude", kind: .permissionRequested(nil)), at: start + 10) == nil)

        // Allowed: back to work.
        activity.apply(AgentEvent(agent: "claude", kind: .toolFinished(edit, failed: false)), at: start + 12)
        #expect(activity.status == .working)
        #expect(activity.request == nil)
    }

    @Test func theNoticeAloneNeedsTheUser() {
        var activity = AgentActivity(agent: "claude")
        activity.apply(AgentEvent(agent: "claude", kind: .promptSubmitted), at: start)
        activity.apply(AgentEvent(agent: "claude", kind: .toolStarted(test)), at: start + 1)
        #expect(activity.apply(AgentEvent(agent: "claude", kind: .permissionRequested(nil)), at: start + 7) == .needsYou)
        #expect(activity.headline == "wants to run swift test")
    }

    @Test func questionsAndIdlePrompts() {
        var activity = AgentActivity(agent: "claude")
        activity.apply(AgentEvent(agent: "claude", kind: .promptSubmitted), at: start)
        #expect(activity.apply(AgentEvent(agent: "claude", kind: .waiting(.question)), at: start + 1) == .needsYou)
        #expect(activity.headline == "has a question")
        activity.apply(AgentEvent(agent: "claude", kind: .promptSubmitted), at: start + 2)
        activity.apply(AgentEvent(agent: "claude", kind: .stopped), at: start + 3)
        // Idle after a turn the user hasn't looked at: still just finished.
        #expect(activity.apply(AgentEvent(agent: "claude", kind: .waiting(.idle)), at: start + 63) == nil)
        #expect(activity.status == .finished)
    }

    @Test func aSubagentStoppingIsntTheEnd() {
        var activity = AgentActivity(agent: "claude")
        activity.apply(AgentEvent(agent: "claude", kind: .promptSubmitted), at: start)
        #expect(activity.apply(AgentEvent(agent: "claude", kind: .stopped, fromSubagent: true), at: start + 5) == nil)
        #expect(activity.status == .working)
    }

    @Test func summarizesWhatATurnDid() {
        var tally = AgentActivity.Tally()
        #expect(tally.summary == nil)
        tally.files = ["a.swift", "b.swift", "c.swift"]
        tally.commands = 4
        #expect(tally.summary == "Edited 3 files, ran 4 commands")
    }

    @Test func clocks() {
        #expect(Formatting.clock(42) == "0:42")
        #expect(Formatting.clock(252) == "4:12")
        #expect(Formatting.clock(3900) == "1:05:00")
    }

    @Test func alertsOnlyAboutPanesOutOfSight() {
        let policy = AttentionPolicy(bell: .visual, notifyInBackground: true)
        let attention = AttentionPolicy.Reaction(markForAttention: true, notify: true, sound: .call)
        #expect(policy.reactionToAgent(.needsYou, paneInFront: false) == attention)
        #expect(policy.reactionToAgent(.needsYou, paneInFront: true) == .none)
        #expect(policy.reactionToAgent(.permissionPending, paneInFront: false) == .none)
        #expect(policy.reactionToAgent(.finished(duration: 60), paneInFront: false) == attention)
        // A quick answer is there when you look; nothing to call you back for.
        #expect(policy.reactionToAgent(.finished(duration: 4), paneInFront: false) == .none)
    }
}

@Suite("Agent hooks")
struct AgentHooksTests {
    let hooks = AgentHooks(script: URL(fileURLWithPath: "/Users/me/Library/Application Support/Codec/shell-integration/agent-hook"))

    private func scratch() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("agent-hooks-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func quotesTheScriptForTheShell() {
        #expect(hooks.command() == "'/Users/me/Library/Application Support/Codec/shell-integration/agent-hook' claude")
        let odd = AgentHooks(script: URL(fileURLWithPath: "/Users/o'neil/Codec/shell-integration/agent-hook"))
        #expect(odd.command() == "'/Users/o'\\''neil/Codec/shell-integration/agent-hook' claude")
    }

    @Test func installsBesideTheUsersOwnHooksAndRemovesOnlyCodecs() throws {
        let theirs: [String: Any] = ["matcher": "Bash", "hooks": [["type": "command", "command": "./lint.sh"]]]
        let settings: [String: Any] = ["model": "opus", "hooks": ["PreToolUse": [theirs]]]

        let installed = AgentHooks.adding(hooks.command(), to: settings)
        #expect(installed["model"] as? String == "opus")
        let events = try #require(installed["hooks"] as? [String: Any])
        #expect(Set(events.keys) == Set(AgentHooks.claudeEvents))
        #expect(AgentHooks.commands(in: events["PreToolUse"]) == ["./lint.sh", hooks.command()])
        #expect(AgentHooks.commands(in: events["Stop"]) == [hooks.command()])
        #expect(((events["PreToolUse"] as? [[String: Any]])?.last?["matcher"]) as? String == "*")
        #expect(((events["Stop"] as? [[String: Any]])?.last?["matcher"]) == nil)

        // Installing again doesn't add a second entry.
        let again = AgentHooks.adding(hooks.command(), to: installed)
        #expect(AgentHooks.commands(in: (again["hooks"] as? [String: Any])?["Stop"]) == [hooks.command()])

        let removed = AgentHooks.removingCodec(installed)
        #expect(removed["model"] as? String == "opus")
        let left = try #require(removed["hooks"] as? [String: Any])
        #expect(Array(left.keys) == ["PreToolUse"])
        #expect(AgentHooks.commands(in: left["PreToolUse"]) == ["./lint.sh"])
        #expect(AgentHooks.removingCodec(["hooks": [String: Any]()])["hooks"] == nil)
    }

    @Test func installsIntoTheSettingsFileAndKeepsACopy() throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let settings = folder.appendingPathComponent(".claude/settings.json")
        #expect(hooks.state(settings: settings) == .notInstalled)

        // No settings yet: they're made.
        try hooks.install(settings: settings)
        #expect(hooks.state(settings: settings) == .installed)
        #expect(!FileManager.default.fileExists(atPath: settings.appendingPathExtension("before-codec").path))

        try hooks.remove(settings: settings)
        #expect(hooks.state(settings: settings) == .notInstalled)

        // Settings of their own: kept, with a copy of the file as it was.
        let original = Data(#"{"theme": "dark", "hooks": {"Stop": [{"hooks": [{"type": "command", "command": "say done"}]}]}}"#.utf8)
        try original.write(to: settings)
        try hooks.install(settings: settings)
        #expect(try Data(contentsOf: settings.appendingPathExtension("before-codec")) == original)
        let json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: settings)) as? [String: Any])
        #expect(json["theme"] as? String == "dark")
        #expect(AgentHooks.commands(in: (json["hooks"] as? [String: Any])?["Stop"]) == ["say done", hooks.command()])
    }

    @Test func tellsAnOlderInstallFromNone() throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let settings = folder.appendingPathComponent("settings.json")
        let older = AgentHooks(script: URL(fileURLWithPath: "/Volumes/Old/Codec/shell-integration/agent-hook"))
        try older.install(settings: settings)
        #expect(hooks.state(settings: settings) == .outdated)
        try hooks.install(settings: settings)
        #expect(hooks.state(settings: settings) == .installed)
        let json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: settings)) as? [String: Any])
        #expect(AgentHooks.commands(in: (json["hooks"] as? [String: Any])?["Stop"]) == [hooks.command()])
    }

    @Test func leavesSettingsItCantReadAlone() throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let settings = folder.appendingPathComponent("settings.json")
        let text = Data("{ // a comment\n}".utf8)
        try text.write(to: settings)
        #expect(hooks.state(settings: settings) == .unreadable)
        #expect(throws: AgentHooks.InstallError.self) { try hooks.install(settings: settings) }
        #expect(try Data(contentsOf: settings) == text)
    }

    /// The script, run as Claude Code runs it, leaves the event in the pane's folder, and does nothing
    /// outside Codec.
    @Test func theScriptHandsEventsToThePane() throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let hooks = AgentHooks(script: folder.appendingPathComponent("shell-integration/agent-hook"))
        try hooks.installScript()
        let events = AgentEventFolder(url: folder.appendingPathComponent("events"))
        try events.create()

        func run(_ data: Data, environment: [String: String]) throws -> (status: Int32, output: Data) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", hooks.command()]
            process.environment = environment
            let input = Pipe(), output = Pipe()
            process.standardInput = input
            process.standardOutput = output
            try process.run()
            input.fileHandleForWriting.write(data)
            try input.fileHandleForWriting.close()
            process.waitUntilExit()
            return (process.terminationStatus, output.fileHandleForReading.readDataToEndOfFile())
        }

        let outside = try run(claudeHook("Stop"), environment: ["PATH": "/usr/bin:/bin"])
        #expect(outside.status == 0)
        #expect(outside.output.isEmpty)

        let inCodec = ["PATH": "/usr/bin:/bin", "CODEC_AGENT_EVENTS": events.url.path]
        let prompt = try run(claudeHook("UserPromptSubmit", ["prompt": "fix it"]), environment: inCodec)
        let stop = try run(claudeHook("Stop"), environment: inCodec)
        #expect(prompt.status == 0 && stop.status == 0)
        #expect(prompt.output.isEmpty && stop.output.isEmpty)
        #expect(events.drain().map(\.kind) == [.promptSubmitted, .stopped])
        #expect(events.drain().isEmpty)
    }
}
