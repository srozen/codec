import SwiftUI
import AppKit
import CodecCore

extension CodecTheme {
    /// What a coding agent waiting for you is drawn in: the theme's yellow, unless that's too close to
    /// its accent to tell from an agent at work, as in Amber.
    var call: NSColor { id == "amber" ? ansi[14] : warning }
    var callColor: Color { Color(nsColor: call) }
}

extension AgentActivity {
    /// Of several agents, the one to show: the one that needs you, then one that finished, then one at work.
    static func mostUrgent(_ agents: [AgentActivity]) -> AgentActivity? {
        func rank(_ agent: AgentActivity) -> Int {
            switch agent.status {
            case .needsYou: agent.reported ? 4 : 0
            case .finished: 3
            case .working: agent.reported ? 2 : 1
            case .ready: 0
            }
        }
        return agents.max { rank($0) < rank($1) }
    }
}

/// The official logos of the agents whose makers supply one, drawn exactly as supplied: no tint, no
/// effect, the clear space their files have kept, which their makers' terms ask for. They ship in the
/// app's Resources/AgentLogos, with a notice of where each comes from.
enum AgentLogo {
    struct Logo {
        /// The file for dark themes, and the one for light themes.
        var dark: String
        var light: String
        /// How big it's drawn, in points: a file with clear space built in is drawn larger, so its mark
        /// comes out about as big as the others.
        var size: CGFloat
    }

    /// By the agent's program. App icons (square tiles) are drawn a touch larger than bare marks, so
    /// the two kinds look about as big.
    static let logos: [String: Logo] = [
        "claude": Logo(dark: "claude-spark.svg", light: "claude-spark.svg", size: 12),
        "codex": Logo(dark: "openai-blossom-white.svg", light: "openai-blossom-black.svg", size: 19),
        "gemini": Logo(dark: "gemini-cli-icon.png", light: "gemini-cli-icon.png", size: 14),
        "cursor-agent": Logo(dark: "cursor-cube-dark.svg", light: "cursor-cube-light.svg", size: 13),
        "aider": Logo(dark: "aider-icon.png", light: "aider-icon.png", size: 13),
        "opencode": Logo(dark: "opencode-logo-dark.svg", light: "opencode-logo-light.svg", size: 13),
        "amp": Logo(dark: "amp-app-icon.svg", light: "amp-app-icon.svg", size: 14),
        "qwen": Logo(dark: "qwen-code-logo.svg", light: "qwen-code-logo.svg", size: 13),
        // The goose alone is black: on a dark theme, it comes on its own white tile.
        "goose": Logo(dark: "goose-icon.svg", light: "goose.svg", size: 14),
        "crush": Logo(dark: "crush-icon.png", light: "crush-icon.png", size: 13),
    ]

    /// The agent's logo for a dark or light theme, or nil for an agent without one, or when the file
    /// can't be found.
    @MainActor static func image(for program: String, dark: Bool) -> (image: NSImage, size: CGFloat)? {
        guard let logo = logos[(program as NSString).lastPathComponent.lowercased()],
              let image = load(dark ? logo.dark : logo.light) else { return nil }
        return (image, logo.size)
    }

    @MainActor private static var cache: [String: NSImage] = [:]

    @MainActor private static func load(_ name: String) -> NSImage? {
        if let image = cache[name] { return image }
        guard let url = location(of: name), let image = NSImage(contentsOf: url) else { return nil }
        cache[name] = image
        return image
    }

    /// In the app bundle, or, for development builds and tests, in the repository.
    static func location(of name: String) -> URL? {
        let candidates = [
            Bundle.main.resourceURL?.appendingPathComponent("AgentLogos/\(name)"),
            URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().appendingPathComponent("Resources/AgentLogos/\(name)"),
        ]
        return candidates.compactMap { $0 }.first { FileManager.default.fileExists(atPath: $0.path) }
    }
}

/// Who the agent is: its maker's logo when there's one, or else Codec's badge for it.
struct AgentIdentity: View {
    let agent: AgentActivity
    let theme: CodecTheme

    var body: some View {
        if let logo = AgentLogo.image(for: agent.agent, dark: theme.isDark) {
            Image(nsImage: logo.image)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: logo.size, height: logo.size)
                // The room a badge takes in the row, so titles line up whatever the agent.
                .frame(width: 17, height: 14)
                .accessibilityHidden(true)
        } else {
            AgentBadge(mark: CodingAgents.mark(of: agent.agent), muted: !agent.reported)
        }
    }
}

/// The agent's badge: its two letters on its color, greyed while what it's doing is only a guess.
struct AgentBadge: View {
    let mark: AgentMark
    var muted = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 3.5, style: .continuous)
        // Monospaced, whose l has a tail: in a rounded face "Cl" reads as "CI".
        Text(mark.letters)
            .font(.system(size: 8.5, weight: .bold, design: .monospaced))
            .tracking(-0.3)
            .foregroundStyle(mark.wantsDarkInk ? Color.black.opacity(0.8) : Color.white.opacity(0.95))
            .frame(width: 17, height: 13)
            .background(shape.fill(Color(nsColor: NSColor(hex: mark.color))))
            // A hairline, so a pale badge (Codex's) still has an edge on a pale theme.
            .overlay(shape.strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.5))
            .saturation(muted ? 0 : 1)
            .opacity(muted ? 0.55 : 1)
            .accessibilityHidden(true)
    }
}

/// An agent as Codec's signal bars: rising in a wave while it works, blinking like an incoming call
/// while it waits for you, a check once it's done, and still and faint while it waits for a prompt.
/// A guess from its output, rather than what it reported, is drawn in grey.
struct AgentGlyph: View {
    let agent: AgentActivity
    let theme: CodecTheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            switch agent.status {
            case .finished:
                Image(systemName: "checkmark")
                    .font(.system(size: 9, weight: .heavy))
                    .foregroundStyle(theme.accentColor)
                    .transition(.scale(scale: 0.4).combined(with: .opacity))
            case .working where !reduceMotion:
                TimelineView(.animation(minimumInterval: 1 / 30)) { context in
                    bars(heights: Self.wave(at: context.date.timeIntervalSinceReferenceDate), color: workingColor)
                }
            case .needsYou where agent.reported && !reduceMotion:
                TimelineView(.periodic(from: agent.since, by: 0.3)) { context in
                    // The top bar goes on and off like a call lamp, not a fade: lit most of the time, dark
                    // for a beat. The others stay lit, so the color reads whenever you glance at it.
                    let lit = context.date.timeIntervalSince(agent.since).truncatingRemainder(dividingBy: 1.2) < 0.9
                    bars(heights: Self.rising, color: theme.callColor, dimmed: lit ? [] : [2])
                }
            case .needsYou:
                bars(heights: Self.rising, color: agent.reported ? theme.callColor : Color.secondary.opacity(0.5))
            case .working:
                bars(heights: [0.7, 0.5, 0.85], color: workingColor)
            case .ready:
                bars(heights: Self.rising, color: Color.secondary.opacity(0.35))
            }
        }
        .frame(width: 11, height: 10)
        .animation(.spring(duration: 0.3), value: agent.status)
        .accessibilityHidden(true)
    }

    private var workingColor: Color { agent.reported ? theme.accentColor : Color.secondary.opacity(0.6) }

    /// The signal meter's own shape.
    static let rising: [CGFloat] = [0.45, 0.72, 1]

    /// Three bars going up and down one after another, like a level meter on a transmission.
    static func wave(at time: TimeInterval) -> [CGFloat] {
        (0..<3).map { index in 0.3 + 0.7 * CGFloat(abs(sin(time * 2.6 + Double(index) * 0.95))) }
    }

    /// Three bars of these heights (fractions of the glyph's), those in `dimmed` faint.
    private func bars(heights: [CGFloat], color: Color, dimmed: Set<Int> = []) -> some View {
        Canvas { context, size in
            let gap: CGFloat = 1.5
            let width = (size.width - gap * 2) / 3
            for (index, height) in heights.enumerated() {
                let tall = max(size.height * height, 2)
                let rect = CGRect(x: CGFloat(index) * (width + gap), y: size.height - tall, width: width, height: tall)
                context.fill(Path(roundedRect: rect, cornerRadius: 0.75), with: .color(color.opacity(dimmed.contains(index) ? 0.25 : 1)))
            }
        }
    }
}

/// How long an agent has waited for you, on a seven-segment clock that ticks each second.
struct AgentWaitClock: View {
    let since: Date
    let theme: CodecTheme
    var height: CGFloat = 9

    var body: some View {
        TimelineView(.periodic(from: since, by: 1)) { context in
            let text = Formatting.clock(context.date.timeIntervalSince(since))
            SevenSegmentDisplay(text: text, color: theme.callColor, ghost: 0.12, glow: 0.3)
                .frame(height: height)
                .fixedSize()
                .accessibilityLabel("Waiting for \(Formatting.duration(context.date.timeIntervalSince(since)))")
        }
    }
}

/// What the agent in the focused pane is doing, in the status bar, in place of the command it runs.
struct AgentStatusChip: View {
    let agent: AgentActivity
    let theme: CodecTheme

    var body: some View {
        let waiting = agent.status == .needsYou && agent.reported
        HStack(spacing: 6) {
            AgentIdentity(agent: agent, theme: theme)
            AgentGlyph(agent: agent, theme: theme)
            Text(agent.name)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(waiting ? theme.callColor : .primary)
            Text(agent.headline)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(waiting ? .primary : .secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            if waiting {
                AgentWaitClock(since: agent.since, theme: theme, height: 10)
                    .padding(.leading, 2)
            } else if agent.status == .working, agent.reported, let started = agent.turnStarted {
                TimelineView(.periodic(from: started, by: 1)) { context in
                    Text(Formatting.duration(context.date.timeIntervalSince(started).rounded(.down)))
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .padding(.horizontal, 9)
        .frame(height: 20)
        .background {
            Capsule().fill(waiting ? theme.callColor.opacity(0.16) : Color.primary.opacity(0.07))
        }
        .overlay {
            if waiting { Capsule().strokeBorder(theme.callColor.opacity(0.55), lineWidth: 1) }
        }
        .fixedSize(horizontal: false, vertical: true)
        .animation(.easeOut(duration: 0.2), value: waiting)
        .help(help)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(agent.name) \(agent.headline)")
    }

    private var help: String {
        switch agent.status {
        case .needsYou where agent.reported: "\(agent.name) \(agent.headline), and is waiting for your answer in this pane"
        case _ where !agent.reported: "\(agent.name)’s hooks aren’t reporting to Codec, so this is a guess from its output. Install them in Settings › Shell › Coding agents."
        default: "\(agent.name) \(agent.headline)"
        }
    }
}
