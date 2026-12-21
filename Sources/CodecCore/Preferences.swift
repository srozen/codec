import Foundation
import Combine

/// App settings, persisted to a `UserDefaults` store. Changes publish through `objectWillChange` and
/// post `Preferences.didChange` once the new value is stored.
@MainActor
public final class Preferences: ObservableObject {
    public static let shared = Preferences(defaults: .standard)
    public static let didChange = Notification.Name("CodecPreferencesDidChange")

    private let defaults: UserDefaults
    /// Where state that isn't a setting is kept (the file tree's width, say): the same store, without
    /// change notifications.
    public var stateDefaults: UserDefaults { defaults }

    @Published public var themeID: String { didSet { store(themeID, .themeID) } }
    /// Empty means the system monospaced font (SF Mono).
    @Published public var fontName: String { didSet { store(fontName, .fontName) } }
    @Published public var fontSize: Double { didSet { store(fontSize, .fontSize) } }
    @Published public var opacity: Double { didSet { store(opacity, .opacity) } }
    @Published public var blur: Bool { didSet { store(blur, .blur) } }
    @Published public var scanlines: Bool { didSet { store(scanlines, .scanlines) } }
    @Published public var dimInactivePanes: Bool { didSet { store(dimInactivePanes, .dimInactivePanes) } }
    /// Draws a line above each command's prompt, between it and what the command before printed, and
    /// a bar in the margin beside a command that failed or is running (zsh).
    @Published public var commandSeparators: Bool { didSet { store(commandSeparators, .commandSeparators) } }
    /// Shades every other command, prompt and output, like the rows of a table (zsh).
    @Published public var shadeAlternateCommands: Bool { didSet { store(shadeAlternateCommands, .shadeAlternateCommands) } }
    @Published public var bell: BellBehavior { didSet { store(bell.rawValue, .bell) } }
    @Published public var notifyInBackground: Bool { didSet { store(notifyInBackground, .notifyInBackground) } }
    @Published public var codecSounds: Bool { didSet { store(codecSounds, .codecSounds) } }
    @Published public var paneSounds: Bool { didSet { store(paneSounds, .paneSounds) } }
    @Published public var soundVolume: Double { didSet { store(soundVolume, .soundVolume) } }
    @Published public var optionAsMeta: Bool { didSet { store(optionAsMeta, .optionAsMeta) } }
    @Published public var exitBehavior: ExitBehavior { didSet { store(exitBehavior.rawValue, .exitBehavior) } }
    @Published public var shellIntegration: Bool { didSet { store(shellIntegration, .shellIntegration) } }
    /// Empty means the user's login shell.
    @Published public var shellPath: String { didSet { store(shellPath, .shellPath) } }
    @Published public var showSystemStats: Bool { didSet { store(showSystemStats, .showSystemStats) } }
    @Published public var prompt: PromptConfiguration { didSet { storePrompt() } }
    /// How far the trackpad and the mouse wheel scroll, as a multiple of the system's own rate. At 1×,
    /// SwiftTerm's, the scrollback follows the fingers and a wheel notch moves one line: many swipes to
    /// get through a long output.
    @Published public var scrollSpeed: Double { didSet { store(scrollSpeed, .scrollSpeed) } }
    public static let scrollSpeeds: ClosedRange<Double> = 1...5
    /// Folds a command's output once the next command has run, when it's longer than
    /// `foldLongOutputLines` (zsh).
    @Published public var foldLongOutput: Bool { didSet { store(foldLongOutput, .foldLongOutput) } }
    @Published public var foldLongOutputLines: Int { didSet { store(foldLongOutputLines, .foldLongOutputLines) } }
    public static let foldLongOutputLineCounts: ClosedRange<Int> = 5...10_000
    /// Copies text to the clipboard as soon as it's selected.
    @Published public var copyOnSelect: Bool { didSet { store(copyOnSelect, .copyOnSelect) } }
    /// Shows the rest of a matching earlier command, dimmed, as you type (zsh).
    @Published public var suggestCommands: Bool { didSet { store(suggestCommands, .suggestCommands) } }
    /// ↑ opens the history menu and ⌃R the history search at the prompt (zsh).
    @Published public var historyKeys: Bool { didSet { store(historyKeys, .historyKeys) } }
    /// Tab completion that ignores case, matches inside names and forgives typos (zsh).
    @Published public var friendlyCompletion: Bool { didSet { store(friendlyCompletion, .friendlyCompletion) } }
    /// Colors file listings (`ls`, eza, completion lists) in the theme's palette, unless the
    /// user's own color settings say otherwise.
    @Published public var colorFileListings: Bool { didSet { store(colorFileListings, .colorFileListings) } }
    /// Makes `ls` run eza, with icons and folders first, when it's installed (zsh).
    @Published public var ezaForLs: Bool { didSet { store(ezaForLs, .ezaForLs) } }
    /// Keeps the commands you run, with where and how they ran, for the history.
    @Published public var recordHistory: Bool { didSet { store(recordHistory, .recordHistory) } }
    /// Opens the windows, tabs and splits from last time at launch.
    @Published public var restoreWindows: Bool { didSet { store(restoreWindows, .restoreWindows) } }
    /// With them, what each pane showed and the commands it ran.
    @Published public var restorePaneContents: Bool { didSet { store(restorePaneContents, .restorePaneContents) } }
    /// Shows how far along a running command likely is, from how long it usually takes.
    @Published public var showUsualDuration: Bool { didSet { store(showUsualDuration, .showUsualDuration) } }
    /// Activate a project's Python virtual environment (`.venv`) on the way in, once allowed; zsh only.
    @Published public var activateVenvs: Bool { didSet { store(activateVenvs, .activateVenvs) } }
    /// Follow a repository's `.codec/config.yml`, and `~/.codec/config.yml`'s defaults for every repository.
    @Published public var projectSettings: Bool { didSet { store(projectSettings, .projectSettings) } }
    /// Offers to explain a failed command with Apple Intelligence, on this Mac.
    @Published public var explainFailures: Bool { didSet { store(explainFailures, .explainFailures) } }
    /// Shows what a coding agent in a pane is doing, from its hooks, and alerts when it needs you.
    @Published public var showAgentStatus: Bool { didSet { store(showAgentStatus, .showAgentStatus) } }
    /// Programs to take as coding agents besides the ones Codec knows: "devin, kiro".
    @Published public var otherAgents: String { didSet { store(otherAgents, .otherAgents) } }

    /// The programs in `otherAgents`, by name, lowercased.
    public var otherAgentNames: Set<String> {
        Set(otherAgents.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map { $0.lowercased() })
    }

    /// Whether a program is a coding agent: one Codec knows, or one named in Settings.
    public func isAgent(_ program: String) -> Bool {
        CodingAgents.displayName(of: program) != nil
            || otherAgentNames.contains((program as NSString).lastPathComponent.lowercased())
    }
    /// Looks once a day for a newer Codec.
    @Published public var checkForUpdates: Bool { didSet { store(checkForUpdates, .checkForUpdates) } }

    /// Commands that run at least this long notify you when they finish in the background.
    public let longCommandThreshold: TimeInterval = 10

    private enum Key: String {
        case themeID, fontName, fontSize, opacity, blur, scanlines, dimInactivePanes, bell, notifyInBackground,
             codecSounds, paneSounds, soundVolume, optionAsMeta, exitBehavior, shellIntegration, shellPath,
             showSystemStats, prompt, copyOnSelect, suggestCommands, historyKeys, friendlyCompletion, colorFileListings,
             ezaForLs, recordHistory, restoreWindows, restorePaneContents, showUsualDuration, activateVenvs, projectSettings, explainFailures,
             checkForUpdates, commandSeparators, shadeAlternateCommands, scrollSpeed, foldLongOutput, foldLongOutputLines,
             showAgentStatus, otherAgents
    }

    private static let factoryDefaults: [Key: Any] = [
        .themeID: "codec",
        .fontName: "",
        .fontSize: 13.0,
        .opacity: 0.9,
        .blur: true,
        .scanlines: false,
        .dimInactivePanes: true,
        .commandSeparators: true,
        .shadeAlternateCommands: true,
        .bell: BellBehavior.visual.rawValue,
        .notifyInBackground: true,
        .codecSounds: true,
        .paneSounds: false,
        .soundVolume: 0.6,
        .optionAsMeta: true,
        .exitBehavior: ExitBehavior.closeIfClean.rawValue,
        .shellIntegration: true,
        .shellPath: "",
        .showSystemStats: true,
        .scrollSpeed: 2.0,
        .foldLongOutput: false,
        .foldLongOutputLines: 100,
        .copyOnSelect: false,
        .suggestCommands: true,
        .historyKeys: true,
        .friendlyCompletion: true,
        .colorFileListings: true,
        .ezaForLs: false,
        .recordHistory: true,
        .restoreWindows: true,
        .restorePaneContents: true,
        .showUsualDuration: true,
        .activateVenvs: true,
        .projectSettings: true,
        .explainFailures: true,
        .showAgentStatus: true,
        .otherAgents: "",
        .checkForUpdates: true,
    ]

    public init(defaults: UserDefaults) {
        self.defaults = defaults
        defaults.register(defaults: Dictionary(uniqueKeysWithValues: Self.factoryDefaults.map { ($0.key.rawValue, $0.value) }))
        themeID = defaults.string(forKey: Key.themeID.rawValue) ?? "codec"
        fontName = defaults.string(forKey: Key.fontName.rawValue) ?? ""
        fontSize = Self.clamp(defaults.double(forKey: Key.fontSize.rawValue), 7...72, fallback: 13)
        opacity = Self.clamp(defaults.double(forKey: Key.opacity.rawValue), 0.3...1, fallback: 0.9)
        blur = defaults.bool(forKey: Key.blur.rawValue)
        scanlines = defaults.bool(forKey: Key.scanlines.rawValue)
        dimInactivePanes = defaults.bool(forKey: Key.dimInactivePanes.rawValue)
        commandSeparators = defaults.bool(forKey: Key.commandSeparators.rawValue)
        shadeAlternateCommands = defaults.bool(forKey: Key.shadeAlternateCommands.rawValue)
        bell = defaults.string(forKey: Key.bell.rawValue).flatMap(BellBehavior.init(rawValue:)) ?? .visual
        notifyInBackground = defaults.bool(forKey: Key.notifyInBackground.rawValue)
        codecSounds = defaults.bool(forKey: Key.codecSounds.rawValue)
        paneSounds = defaults.bool(forKey: Key.paneSounds.rawValue)
        soundVolume = Self.clamp(defaults.double(forKey: Key.soundVolume.rawValue), 0...1, fallback: 0.6)
        optionAsMeta = defaults.bool(forKey: Key.optionAsMeta.rawValue)
        exitBehavior = defaults.string(forKey: Key.exitBehavior.rawValue).flatMap(ExitBehavior.init(rawValue:)) ?? .closeIfClean
        shellIntegration = defaults.bool(forKey: Key.shellIntegration.rawValue)
        shellPath = defaults.string(forKey: Key.shellPath.rawValue) ?? ""
        showSystemStats = defaults.bool(forKey: Key.showSystemStats.rawValue)
        scrollSpeed = Self.clamp(defaults.double(forKey: Key.scrollSpeed.rawValue), Self.scrollSpeeds, fallback: 2)
        foldLongOutput = defaults.bool(forKey: Key.foldLongOutput.rawValue)
        let foldLines = defaults.integer(forKey: Key.foldLongOutputLines.rawValue)
        foldLongOutputLines = Self.foldLongOutputLineCounts.contains(foldLines) ? foldLines : 100
        copyOnSelect = defaults.bool(forKey: Key.copyOnSelect.rawValue)
        suggestCommands = defaults.bool(forKey: Key.suggestCommands.rawValue)
        historyKeys = defaults.bool(forKey: Key.historyKeys.rawValue)
        friendlyCompletion = defaults.bool(forKey: Key.friendlyCompletion.rawValue)
        colorFileListings = defaults.bool(forKey: Key.colorFileListings.rawValue)
        ezaForLs = defaults.bool(forKey: Key.ezaForLs.rawValue)
        recordHistory = defaults.bool(forKey: Key.recordHistory.rawValue)
        restoreWindows = defaults.bool(forKey: Key.restoreWindows.rawValue)
        restorePaneContents = defaults.bool(forKey: Key.restorePaneContents.rawValue)
        showUsualDuration = defaults.bool(forKey: Key.showUsualDuration.rawValue)
        activateVenvs = defaults.bool(forKey: Key.activateVenvs.rawValue)
        projectSettings = defaults.bool(forKey: Key.projectSettings.rawValue)
        explainFailures = defaults.bool(forKey: Key.explainFailures.rawValue)
        showAgentStatus = defaults.bool(forKey: Key.showAgentStatus.rawValue)
        otherAgents = defaults.string(forKey: Key.otherAgents.rawValue) ?? ""
        checkForUpdates = defaults.bool(forKey: Key.checkForUpdates.rawValue)
        prompt = defaults.data(forKey: Key.prompt.rawValue)
            .flatMap { try? JSONDecoder().decode(PromptConfiguration.self, from: $0) } ?? .default
    }

    private static func clamp(_ value: Double, _ range: ClosedRange<Double>, fallback: Double) -> Double {
        range.contains(value) ? value : fallback
    }

    private func storePrompt() {
        guard let data = try? JSONEncoder().encode(prompt) else { return }
        store(data, .prompt)
    }

    private func store(_ value: Any, _ key: Key) {
        defaults.set(value, forKey: key.rawValue)
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }

    public var attentionPolicy: AttentionPolicy {
        AttentionPolicy(bell: bell, notifyInBackground: notifyInBackground, longCommandThreshold: longCommandThreshold)
    }

    /// The shell to launch: the configured one if it's executable, else the account's login shell.
    public func resolvedShell(fileManager: FileManager = .default) -> String {
        if !shellPath.isEmpty, fileManager.isExecutableFile(atPath: shellPath) {
            return shellPath
        }
        return Self.loginShell
    }

    public nonisolated static var loginShell: String {
        if let entry = getpwuid(getuid()), let shell = entry.pointee.pw_shell {
            let path = String(cString: shell)
            if !path.isEmpty { return path }
        }
        return "/bin/zsh"
    }
}
