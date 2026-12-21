import Testing
import Foundation
@testable import CodecCore

@Suite("YAML")
struct YAMLTests {
    @Test func readsNestedMapsAndLists() throws {
        let value = try YAML.parse("""
        # a comment
        title: dev
        split: horizontal          # left | right
        shares: [0.6, 0.4]
        panes:
          - directory: .
            command: npm run dev
          - split: vertical
            panes:
              - directory: .
                command: "npm test -- --watch"
              - directory: packages/api
        """)
        #expect(value["title"] == .scalar("dev"))
        #expect(value["split"] == .scalar("horizontal"))
        #expect(value["shares"] == .list([.scalar("0.6"), .scalar("0.4")]))
        let panes = try #require(value["panes"]?.list)
        #expect(panes.count == 2)
        #expect(panes[0]["command"] == .scalar("npm run dev"))
        let inner = try #require(panes[1]["panes"]?.list)
        #expect(inner.map { $0["directory"]?.string } == [".", "packages/api"])
        #expect(inner[0]["command"] == .scalar("npm test -- --watch"))
    }

    @Test func keepsColonsAndHashesThatArentSyntax() throws {
        let value = try YAML.parse("""
        env:
          DATABASE_URL: postgres://localhost/app_dev
          COLOR: "#ff0000"
          GREETING: 'it''s here'
        startup:
        - echo "a: b"
        - make # build first
        """)
        #expect(value["env"]?["DATABASE_URL"] == .scalar("postgres://localhost/app_dev"))
        #expect(value["env"]?["COLOR"] == .scalar("#ff0000"))
        #expect(value["env"]?["GREETING"] == .scalar("it's here"))
        // A list may sit at its key's indent.
        #expect(value["startup"]?.strings == ["echo \"a: b\"", "make"])
    }

    @Test func saysWhatsWrongAndWhere() {
        #expect(throws: YAML.Failure(line: 2, message: "Indent with spaces, not tabs.")) {
            try YAML.parse("env:\n\tA: b")
        }
        #expect(throws: YAML.Failure.self) { try YAML.parse("a: b\n    c: d") }
        #expect(throws: YAML.Failure.self) { try YAML.parse("a: [b, c") }
        #expect((try? YAML.parse("")) == .map([]))
    }
}

@Suite("Project settings")
struct ProjectSettingsTests {
    @Test func readsAConfigFile() {
        let config = ProjectConfig.parse("""
        theme: Amber
        prompt: [directory, branch, kubernetes, duration, status]
        env:
          DATABASE_URL: postgres://localhost/app_dev
          RAILS_ENV: development
        startup:
          - nvm use
        tab_title: api
        """)
        #expect(config.theme == "Amber")
        #expect(config.prompt == [.directory, .gitBranch, .kubernetesContext, .duration, .exitStatus])
        #expect(config.environment == [.init("DATABASE_URL", "postgres://localhost/app_dev"), .init("RAILS_ENV", "development")])
        #expect(config.startup == ["nvm use"])
        #expect(config.tabTitle == "api")
        #expect(config.problems.isEmpty)
        #expect(config.needsPermission)
    }

    @Test func listsWhatItCouldntUse() {
        let config = ProjectConfig.parse("""
        prompt: [directory, sparkles]
        env:
          1BAD: x
          GOOD: y
        colour: red
        """)
        #expect(config.prompt == [.directory])
        #expect(config.environment == [.init("GOOD", "y")])
        #expect(config.problems.count == 3)
        #expect(ProjectConfig.parse("env:\n\tA: b").problems == ["Line 2: Indent with spaces, not tabs."])
    }

    @Test func theProjectsOwnSettingsWinOverTheUsers() {
        let personal = ProjectConfig(theme: "Arctic", environment: [.init("EDITOR", "vim"), .init("A", "1")], startup: ["nvm use"])
        let project = ProjectConfig(prompt: [.directory], environment: [.init("A", "2")], startup: ["bundle"], tabTitle: "api")
        let merged = project.over(personal)
        #expect(merged.theme == "Arctic")
        #expect(merged.prompt == [.directory])
        #expect(merged.environment == [.init("EDITOR", "vim"), .init("A", "2")])
        #expect(merged.startup == ["nvm use", "bundle"])
        #expect(merged.tabTitle == "api")

        let resolved = ResolvedProject(root: "/p", personal: personal, project: project)
        // Not allowed: only what can't do harm comes from the project.
        let safe = resolved.settings(allowingProject: false)
        #expect(safe.environment == [.init("EDITOR", "vim"), .init("A", "1")])
        #expect(safe.startup == ["nvm use"])
        #expect(safe.tabTitle == "api")
        #expect(resolved.settings(allowingProject: true) == merged)
    }

    @Test func aChangeToVariablesOrCommandsChangesTheFingerprint() {
        let config = ProjectConfig(environment: [.init("A", "1")], startup: ["make"])
        var changed = config
        changed.environment[0].value = "2"
        var renamed = config
        renamed.tabTitle = "other"
        #expect(config.fingerprint != changed.fingerprint)
        #expect(config.fingerprint == renamed.fingerprint)
    }

    @Test func showsOnlyTheProjectsPromptSegments() {
        let prompt = PromptConfiguration.default.showing([.kubernetesContext, .directory])
        #expect(prompt.enabledSegments.map(\.kind) == [.kubernetesContext, .directory])
        #expect(prompt.segments.count == PromptConfiguration.Kind.allCases.count)
        #expect(prompt.segments[0].color == PromptConfiguration.default.segments.first { $0.kind == .kubernetesContext }?.color)
    }

    @Test func writesTheFileTheShellReads() {
        #expect(ProjectShellFile.text(root: nil, promptFile: nil, environment: []) == "")
        let text = ProjectShellFile.text(root: "/Users/me/my app", promptFile: "/tmp/p.zsh",
                                         environment: [.init("A", "it's $HOME"), .init("B", "plain")])
        #expect(text.contains("_codec_next_root='/Users/me/my app'"))
        #expect(text.contains("_codec_next_prompt=/tmp/p.zsh"))
        #expect(text.contains("_codec_next_env=(A 'it'\\''s $HOME' B plain)"))
    }
}

@Suite("Project layouts")
struct ProjectLayoutTests {
    static let dev = """
    title: dev
    split: horizontal
    shares: [0.6, 0.4]
    panes:
      - directory: .
        command: npm run dev
      - split: vertical
        panes:
          - command: npm test -- --watch
          - directory: packages/api
    """

    @Test func readsALayout() throws {
        let layout = try ProjectLayout.parse(Self.dev, fallbackTitle: "x")
        #expect(layout.title == "dev")
        #expect(layout.root == .split(.horizontal, [
            .pane(directory: ".", command: "npm run dev"),
            .split(.vertical, [.pane(directory: ".", command: "npm test -- --watch"), .pane(directory: "packages/api", command: nil)], shares: nil),
        ], shares: [0.6, 0.4]))
        #expect(layout.commands == ["npm run dev", "npm test -- --watch"])
        #expect(layout.root.paneCount == 3)
    }

    @Test func resolvesItsFoldersFromTheProject() throws {
        let layout = try ProjectLayout.parse(Self.dev, fallbackTitle: "x")
        let (saved, commands) = layout.resolved(base: "/code/app", home: "/Users/me")
        #expect(saved == .split(.horizontal, [
            .pane(directory: "/code/app"),
            .split(.vertical, [.pane(directory: "/code/app"), .pane(directory: "/code/app/packages/api")]),
        ], sizes: [0.6, 0.4]))
        #expect(commands == ["npm run dev", "npm test -- --watch", nil])
        #expect(ProjectLayout.resolve("~/notes", base: "/code/app", home: "/Users/me") == "/Users/me/notes")
        #expect(ProjectLayout.resolve("../other", base: "/code/app", home: "/Users/me") == "/code/other")
    }

    @Test func aSinglePaneOrPlainCommandsAreEnough() throws {
        let single = try ProjectLayout.parse("command: make serve", fallbackTitle: "serve")
        #expect(single == ProjectLayout(title: "serve", root: .pane(directory: ".", command: "make serve")))
        let plain = try ProjectLayout.parse("panes:\n  - make serve\n  - make watch", fallbackTitle: "both")
        #expect(plain.root == .split(.horizontal, [.pane(directory: ".", command: "make serve"), .pane(directory: ".", command: "make watch")], shares: nil))
    }

    @Test func rejectsWhatItCantOpen() {
        #expect(throws: ProjectLayout.Failure.self) { try ProjectLayout.parse("split: diagonal\npanes:\n  - a\n  - b", fallbackTitle: "x") }
        #expect(throws: ProjectLayout.Failure.self) { try ProjectLayout.parse("panes: []", fallbackTitle: "x") }
        #expect(throws: (any Error).self) { try ProjectLayout.parse("- a\n- b", fallbackTitle: "x") }
    }

    @Test func writesATabAndReadsItBack() throws {
        let saved = SavedLayout.split(.horizontal, [
            .pane(directory: "/code/app"),
            .split(.vertical, [.pane(directory: "/code/app/web"), .pane(directory: "/Users/me/notes")], sizes: [0.5, 0.5]),
        ], sizes: [0.6666, 0.3334])
        let layout = ProjectLayout(title: "dev: full", saved: saved, commands: ["npm run dev", nil, "vim"], base: "/code/app", home: "/Users/me")
        let text = layout.fileText
        #expect(text.contains("title: \"dev: full\""))
        #expect(text.contains("shares: [0.67, 0.33]"))
        #expect(text.contains("  - directory: .\n    command: npm run dev"))
        #expect(text.contains("directory: ~/notes"))
        let read = try ProjectLayout.parse(text, fallbackTitle: "x")
        #expect(read == layout)
        #expect(ProjectLayout.fileName(for: "Dev: Full") == "dev-full.yml")
    }
}

@Suite("Project trust")
struct ProjectTrustTests {
    private func trust() -> ProjectTrust {
        ProjectTrust(file: FileManager.default.temporaryDirectory.appendingPathComponent("trust-\(UUID().uuidString)"))
    }

    @Test func remembersAnswersAboutWhatWasAllowed() throws {
        let trust = trust()
        defer { try? FileManager.default.removeItem(at: trust.file) }
        #expect(trust.answer(root: "/p", subject: .settings, fingerprint: "a") == .unknown)
        try trust.set(.allow, root: "/p", subject: .settings, fingerprint: "a")
        #expect(trust.answer(root: "/p", subject: .settings, fingerprint: "a") == .allowed)
        // What it sets or runs changed: ask again.
        #expect(trust.answer(root: "/p", subject: .settings, fingerprint: "b") == .changed)
        // Layouts are answered apart.
        #expect(trust.answer(root: "/p", subject: .layout("dev.yml"), fingerprint: "a") == .unknown)
        try trust.set(.deny, root: "/p", subject: .layout("dev.yml"), fingerprint: "c")
        #expect(trust.answer(root: "/p", subject: .layout("dev.yml"), fingerprint: "anything") == .denied)
        try trust.set(.deny, root: "/p", subject: .settings, fingerprint: "a")
        #expect(trust.answer(root: "/p", subject: .settings, fingerprint: "a") == .denied)
        #expect(trust.entries.count == 2)
    }

    @Test func forgetsAnswers() throws {
        let trust = trust()
        defer { try? FileManager.default.removeItem(at: trust.file) }
        let here = FileManager.default.temporaryDirectory.path
        try trust.set(.allow, root: here, subject: .settings, fingerprint: "a")
        try trust.set(.allow, root: "/no/such/project", subject: .settings, fingerprint: "a")
        #expect(try trust.removeMissing() == 1)
        let entry = try #require(trust.entries.first)
        #expect(entry.root == here)
        try trust.remove(entry)
        #expect(trust.entries.isEmpty)
    }
}

@Suite("Project settings reader")
struct ProjectSettingsReaderTests {
    @Test func findsTheRepositorysSettingsAndTheUsers() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("project-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let repo = folder.appendingPathComponent("app")
        try FileManager.default.createDirectory(at: repo.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: repo.appendingPathComponent(".codec"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: repo.appendingPathComponent("src"), withIntermediateDirectories: true)
        try "tab_title: api\n".write(to: repo.appendingPathComponent(".codec/config.yml"), atomically: true, encoding: .utf8)
        let personal = folder.appendingPathComponent("config.yml")
        try "theme: amber\n".write(to: personal, atomically: true, encoding: .utf8)

        let reader = ProjectSettingsReader(personalFile: personal)
        let project = try #require(reader.project(containing: repo.appendingPathComponent("src").path))
        #expect(project.root == ProjectSettingsReader.realPath(repo.path))
        #expect(project.name == "app")
        #expect(project.settings(allowingProject: false).tabTitle == "api")
        #expect(project.settings(allowingProject: false).theme == "amber")
        #expect(reader.project(containing: folder.path) == nil)

        // Rereads a file once it changes.
        try "tab_title: web\n".write(to: repo.appendingPathComponent(".codec/config.yml"), atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(5)],
                                              ofItemAtPath: repo.appendingPathComponent(".codec/config.yml").path)
        #expect(reader.project(at: project.root).project?.tabTitle == "web")
    }
}
