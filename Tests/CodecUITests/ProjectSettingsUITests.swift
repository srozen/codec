import Testing
import AppKit
import CodecCore
@testable import CodecUI

/// A repository's `.codec/config.yml`, in a real zsh pane and a real window.
@Suite("Project settings in panes", .serialized)
@MainActor
struct ProjectSettingsUITests {
    /// A folder that counts as a repository, with a `.codec/config.yml` saying `config`.
    @discardableResult
    static func makeProject(_ name: String, in env: TestEnvironment, config: String? = nil) throws -> URL {
        let project = env.directory.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: project.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: project.appendingPathComponent(".codec"), withIntermediateDirectories: true)
        if let config {
            try config.write(to: project.appendingPathComponent(".codec/config.yml"), atomically: true, encoding: .utf8)
        }
        // Its real path, as projects are told apart by.
        return URL(fileURLWithPath: realpath(project.path, nil).map { String(cString: $0) } ?? project.path)
    }

    static let config = """
    env:
      CODEC_TEST_GREETING: hello there
    startup:
      - echo "started $CODEC_TEST_GREETING"
    tab_title: api
    """

    private func environment() throws -> TestEnvironment {
        let env = try TestEnvironment(shell: "/bin/zsh", integration: true)
        env.preferences.activateVenvs = false
        return env
    }

    private func zshPane(_ env: TestEnvironment, directory: String? = nil, host: FakeHost? = nil) async throws -> (Pane, NSWindow) {
        let pane = env.makePane(directory: directory, host: host)
        let window = makeTestWindow()
        window.contentView = pane.view
        #expect(await waitUntil { pane.promptIsDrawn && pane.isAtCommandLine })
        return (pane, window)
    }

    private func output(_ pane: Pane, _ command: String) -> String? {
        pane.timeline.entries.last { $0.command == command }?.output?.text
    }

    @Test func asksBeforeSettingVariablesAndRunningCommands() async throws {
        let env = try environment()
        defer { env.tearDown() }
        let project = try Self.makeProject("shop", in: env, config: Self.config)
        let (pane, window) = try await zshPane(env)
        defer { pane.shutDown(); window.close() }
        #expect(pane.session.pendingProject == nil)

        pane.terminal.send(txt: "cd shop\r")
        #expect(await waitUntil { pane.session.pendingProject != nil })
        let question = try #require(pane.session.pendingProject)
        #expect(question.root == project.path)
        #expect(question.name == "shop")
        #expect(question.summary == ["Runs echo \"started $CODEC_TEST_GREETING\"", "Sets CODEC_TEST_GREETING"])
        #expect(question.details.contains("CODEC_TEST_GREETING=hello there"))
        // What can't do harm applies without asking.
        #expect(pane.session.title == "api")
        #expect(!pane.timeline.entries.contains { $0.command.contains("started") })

        pane.decide(question, .always)
        #expect(pane.session.pendingProject == nil)
        #expect(await waitUntil { output(pane, "echo \"started $CODEC_TEST_GREETING\"")?.contains("started hello there") == true })
        #expect(env.environment.projectTrust.entries.map(\.root) == [project.path])

        // Outside it, the variable is gone and the tab is the folder's again.
        pane.terminal.send(txt: "cd /tmp && echo \"now ${CODEC_TEST_GREETING:-nothing}\"; cd - >/dev/null; cd /tmp\r")
        #expect(await waitUntil { pane.session.directory.hasSuffix("/tmp") })
        pane.terminal.send(txt: "echo \"now ${CODEC_TEST_GREETING:-nothing}\"\r")
        #expect(await waitUntil { output(pane, "echo \"now ${CODEC_TEST_GREETING:-nothing}\"")?.contains("now nothing") == true })
        #expect(pane.session.title == "tmp")

        // Back in it, the variable is; the startup commands ran once.
        pane.terminal.send(txt: "cd \(project.path)\r")
        #expect(await waitUntil { pane.session.directory == project.path && pane.promptIsDrawn })
        #expect(pane.session.pendingProject == nil)
        pane.terminal.send(txt: "echo \"again $CODEC_TEST_GREETING\"\r")
        #expect(await waitUntil { output(pane, "echo \"again $CODEC_TEST_GREETING\"")?.contains("again hello there") == true })
        #expect(pane.timeline.entries.count { $0.command.contains("started") } == 1)
    }

    @Test func aPaneOpenedInAnAllowedProjectStartsWithItsSettings() async throws {
        let env = try environment()
        defer { env.tearDown() }
        let project = try Self.makeProject("shop", in: env, config: Self.config)
        try env.environment.projectTrust.set(.allow, root: project.path, subject: .settings,
                                             fingerprint: ProjectConfig.parse(Self.config).fingerprint)
        let (pane, window) = try await zshPane(env, directory: project.path)
        defer { pane.shutDown(); window.close() }
        #expect(await waitUntil { output(pane, "echo \"started $CODEC_TEST_GREETING\"")?.contains("started hello there") == true })

        // Changed since: asked again, and nothing of it applies till then.
        try Self.config.replacingOccurrences(of: "hello there", with: "goodbye")
            .write(to: project.appendingPathComponent(".codec/config.yml"), atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(5)],
                                              ofItemAtPath: project.appendingPathComponent(".codec/config.yml").path)
        #expect(await waitUntil { pane.promptIsDrawn })
        pane.terminal.send(txt: "true\r")
        #expect(await waitUntil { pane.session.pendingProject?.changed == true })
    }

    @Test func answersReachOtherPanesAndNotNowOnlyThisOne() throws {
        let env = try environment()
        defer { env.tearDown() }
        let project = try Self.makeProject("shop", in: env, config: Self.config)
        let first = env.makePane(directory: project.path), second = env.makePane(directory: project.path)
        defer { [first, second].forEach { $0.shutDown() } }
        let question = try #require(first.session.pendingProject)
        first.decide(question, .notNow)
        #expect(first.session.pendingProject == nil)
        #expect(second.session.pendingProject != nil)
        #expect(env.environment.projectTrust.entries.isEmpty)
        second.decide(question, .never)
        #expect(second.session.pendingProject == nil)
        #expect(second.project.settings.environment.isEmpty)
        #expect(env.environment.projectTrust.entries.map(\.decision) == [.deny])

        // Turned off in Settings, nothing applies.
        env.preferences.projectSettings = false
        let third = env.makePane(directory: project.path)
        defer { third.shutDown() }
        #expect(third.session.pendingProject == nil)
        #expect(third.session.projectTitle == nil)
    }

    @Test func thisTimeLastsUntilTheShellLeaves() async throws {
        let env = try environment()
        defer { env.tearDown() }
        let project = try Self.makeProject("shop", in: env, config: Self.config)
        let (pane, window) = try await zshPane(env, directory: project.path)
        defer { pane.shutDown(); window.close() }
        pane.decide(try #require(pane.session.pendingProject), .once)
        #expect(await waitUntil { output(pane, "echo \"started $CODEC_TEST_GREETING\"")?.contains("started hello there") == true })
        #expect(env.environment.projectTrust.entries.isEmpty)
        #expect(await waitUntil { pane.promptIsDrawn })
        pane.terminal.send(txt: "cd /tmp\r")
        #expect(await waitUntil { pane.session.directory.hasSuffix("/tmp") && pane.promptIsDrawn })
        pane.terminal.send(txt: "cd \(project.path)\r")
        #expect(await waitUntil { pane.session.pendingProject != nil })
    }

    @Test func theUsersOwnDefaultsApplyWithoutAsking() async throws {
        let env = try environment()
        defer { env.tearDown() }
        try "env:\n  CODEC_TEST_MINE: yes please\n".write(to: env.directory.appendingPathComponent("config.yml"), atomically: true, encoding: .utf8)
        let project = try Self.makeProject("shop", in: env)
        let (pane, window) = try await zshPane(env, directory: project.path)
        defer { pane.shutDown(); window.close() }
        #expect(pane.session.pendingProject == nil)
        pane.terminal.send(txt: "echo \"mine: $CODEC_TEST_MINE\"\r")
        #expect(await waitUntil { output(pane, "echo \"mine: $CODEC_TEST_MINE\"")?.contains("mine: yes please") == true })
    }

    @Test func theWindowTakesTheFocusedPanesProjectsTheme() async throws {
        let env = try environment()
        defer { env.tearDown() }
        env.preferences.themeID = "codec"
        let amber = try Self.makeProject("amber", in: env, config: "theme: Amber\n")
        let plain = try Self.makeProject("plain", in: env)
        let controller = TerminalWindowController(directory: amber.path, environment: env.environment)
        defer { controller.close() }
        #expect(controller.model.theme.id == "amber")
        #expect(controller.allPanes[0].session.theme.id == "amber")
        controller.addTab(directory: plain.path)
        #expect(controller.model.theme.id == "codec")
        #expect(controller.allPanes.map(\.session.theme.id) == ["codec", "codec"])
        controller.select(controller.model.tabs[0])
        #expect(controller.model.theme.id == "amber")
        #expect(env.preferences.themeID == "codec")
        // The prompt's colors come from the window's theme, in a file of the pane's own.
        let shell = try String(contentsOf: controller.allPanes[1].projectFile, encoding: .utf8)
        #expect(shell.contains("-prompt.zsh"))
    }

    @Test func typingAheadInAProjectsNewTabMeetsNoRedrawKeys() async throws {
        let env = try environment()
        defer { env.tearDown() }
        env.preferences.themeID = "codec"
        let amber = try Self.makeProject("amber", in: env, config: "theme: Amber\n")
        let controller = TerminalWindowController(directory: amber.path, environment: env.environment)
        defer { controller.close() }
        let pane = controller.allPanes[0]
        // The window's theme settled while the shell was starting: it reads that by itself.
        #expect(!pane.project.redrawsPrompt)
        pane.terminal.send(txt: "\r\recho typed ahead\r")
        #expect(await waitUntil { output(pane, "echo typed ahead") != nil && pane.promptIsDrawn })
        let screen = pane.terminal.terminalContentSnapshot(region: .history(maximumScrollbackRows: 100))?.rows.map(\.text) ?? []
        #expect(!screen.contains { $0.contains("57018") })
    }

    // MARK: Layouts

    @discardableResult
    private func makeLayout(_ name: String, _ text: String, in folder: URL) throws -> URL {
        let layouts = folder.appendingPathComponent("layouts")
        try FileManager.default.createDirectory(at: layouts, withIntermediateDirectories: true)
        let url = layouts.appendingPathComponent(name)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private static let dev = """
    title: dev
    shares: [0.7, 0.3]
    panes:
      - command: echo "left in ${PWD:t}"
      - split: vertical
        panes:
          - directory: web
            command: echo "right in ${PWD:t}"
          - directory: missing
            command: echo never
    """

    @Test func opensAProjectsLayoutOnceItsCommandsAreAllowed() async throws {
        let env = try environment()
        defer { env.tearDown() }
        let project = try Self.makeProject("shop", in: env)
        try FileManager.default.createDirectory(at: project.appendingPathComponent("web"), withIntermediateDirectories: true)
        try makeLayout("dev.yml", Self.dev, in: project.appendingPathComponent(".codec"))
        try makeLayout("broken.yml", "split: diagonal\npanes:\n  - a\n  - b", in: project.appendingPathComponent(".codec"))
        try makeLayout("mine.yml", "panes:\n  - directory: ~\n  - directory: .", in: env.directory)
        let controller = TerminalWindowController(directory: project.path, environment: env.environment)
        defer { controller.close() }

        controller.setNavigatorVisible(true, tab: .intel)
        #expect(controller.intel.layouts.map(\.title) == ["broken", "dev", "mine"])
        #expect(controller.intel.layouts.map(\.summary) == ["Project · can’t be read", "Project · 3 panes", "Personal · 2 panes"])
        #expect(controller.intelSidebar.rows.prefix(4).map(\.isLayouts) == [true, true, true, true])
        let titles = controller.paletteCommands().map(\.title)
        #expect(titles.contains("Layout: dev") && titles.contains("Layout: mine") && !titles.contains("Layout: broken"))
        #expect(titles.contains("Save Current Tab as Layout…"))

        // Asked about first: nothing opens till there's an answer.
        let dev = controller.intel.layouts[1]
        controller.openLayout(dev)
        #expect(controller.model.tabs.count == 1)
        let sheet = try #require(controller.window?.attachedSheet)
        controller.window?.endSheet(sheet, returnCode: .cancel)
        #expect(controller.model.tabs.count == 1)

        controller.decide(dev, .always)
        #expect(controller.model.tabs.count == 2)
        let tab = try #require(controller.model.selected)
        #expect(tab.title == "dev")
        #expect(tab.panes.count == 3)
        #expect(tab.shares(for: tab.layout) == [0.7, 0.3])
        #expect(await waitUntil { output(tab.panes[0], "echo \"left in ${PWD:t}\"")?.contains("left in shop") == true })
        #expect(await waitUntil { output(tab.panes[1], "echo \"right in ${PWD:t}\"")?.contains("right in web") == true })
        // A folder that isn't there: its command doesn't run somewhere else instead.
        #expect(await waitUntil { tab.panes[2].isAtCommandLine })
        #expect(tab.panes[2].timeline.entries.isEmpty)

        // Allowed: it opens straight away now. Refused: it opens without its commands.
        controller.openLayout(dev)
        #expect(controller.model.tabs.count == 3)
        controller.decide(dev, .never)
        let quiet = try #require(controller.model.selected)
        #expect(quiet.panes.allSatisfy { $0.project.queue.isEmpty })
    }

    @Test func savesATabAsALayoutWithWhatRunsInIt() async throws {
        let env = try environment()
        defer { env.tearDown() }
        let project = try Self.makeProject("shop", in: env)
        let controller = TerminalWindowController(directory: project.path, environment: env.environment)
        defer { controller.close() }
        let pane = controller.allPanes[0]
        #expect(await waitUntil { pane.promptIsDrawn && pane.isAtCommandLine })
        controller.split(pane, axis: .horizontal, before: false)
        pane.terminal.send(txt: "sleep 30\r")
        #expect(await waitUntil { pane.timeline.running?.command == "sleep 30" })

        let tab = try #require(controller.model.selected)
        controller.showLayoutSaver(for: tab)
        #expect(controller.isShowingOverlayForm)
        let layout = TerminalWindowController.layout(of: tab, title: "Dev Server", base: project.path)
        #expect(layout.root == .split(.horizontal, [.pane(directory: ".", command: "sleep 30"), .pane(directory: ".", command: nil)], shares: [0.5, 0.5]))
        #expect(controller.saveLayout(layout, to: .project) == nil)
        #expect(!controller.isShowingOverlayForm)

        let file = project.appendingPathComponent(".codec/layouts/dev-server.yml")
        #expect(try ProjectLayout.parse(String(contentsOf: file, encoding: .utf8), fallbackTitle: "") == layout)
        // The user's own: no question about it.
        let entry = try #require(controller.intel.layouts.first)
        controller.openLayout(entry)
        #expect(controller.model.tabs.count == 2)
        #expect(controller.window?.attachedSheet == nil)
    }

    @Test func settingsListAnswersToChangeOrForget() throws {
        let env = try environment()
        defer { env.tearDown() }
        let project = try Self.makeProject("shop", in: env, config: Self.config)
        let pane = env.makePane(directory: project.path)
        defer { pane.shutDown() }
        let trust = env.environment.projectTrust
        try trust.set(.allow, root: "/gone/app", subject: .settings, fingerprint: "x")
        let model = ProjectDecisionsModel(trust: trust)
        #expect(model.rows.map(\.title) == ["app"])
        pane.decide(try #require(pane.session.pendingProject), .never)
        #expect(model.rows.map(\.title) == ["app", "shop"])
        #expect(model.missingCount == 1)
        #expect(model.rows[1].summary.hasSuffix("Sets CODEC_TEST_GREETING"))
        #expect(pane.project.settings.environment.isEmpty)

        // Allowed there, the pane takes it.
        model.set(.allow, for: model.rows[1])
        #expect(pane.project.settings.environment.map(\.name) == ["CODEC_TEST_GREETING"])
        model.removeMissing()
        #expect(model.rows.map(\.title) == ["shop"])
        model.forget(model.rows[0])
        #expect(pane.session.pendingProject != nil)
    }
}
