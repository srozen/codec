import Testing
import AppKit
import SwiftTerm
@testable import CodecUI

/// A window on a screen whose pixel density the test picks. It counts as visible, so its terminals
/// draw frames, which test windows otherwise never do.
private final class ScreenWindow: NSWindow {
    var scale: CGFloat = 1
    override var backingScaleFactor: CGFloat { scale }
    override var occlusionState: NSWindow.OcclusionState { .visible }
}

@Suite("Display changes", .serialized, .timeLimit(.minutes(1)))
@MainActor
struct DisplayChangeTests {
    private func makeWindow() -> ScreenWindow {
        _ = NSApplication.shared
        let window = ScreenWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700), styleMask: [.titled],
                                  backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        // Whatever a terminal made outside a window measured its cells for.
        window.scale = NSScreen.main?.backingScaleFactor ?? 1
        return window
    }

    private func show(_ pane: Pane, in window: NSWindow) {
        guard let content = window.contentView else { return }
        content.addSubview(pane.view)
        pane.view.frame = content.bounds
        content.layoutSubtreeIfNeeded()
    }

    private func rows(_ pane: Pane) -> Int { pane.terminal.terminalStateSnapshot().dimensions.rows }

    private func screen(_ pane: Pane) -> String {
        pane.terminal.terminalContentSnapshot(region: .viewport)?.rows.map(\.text).joined(separator: "\n") ?? ""
    }

    /// Lets the terminal draw a few frames, which is when it applies a size it had put off.
    private func drawFrames() async throws {
        try await Task.sleep(for: .milliseconds(400))
    }

    @Test func paneInAnotherTabFitsTheWindowAfterItsScreenWentAway() async throws {
        let env = try TestEnvironment()
        defer { env.tearDown() }
        let pane = env.makePane()
        defer { pane.shutDown() }
        let window = makeWindow()
        defer { window.close() }
        window.orderFront(nil)
        show(pane, in: window)
        #expect(await waitUntil { pane.terminal.process.running })
        try await drawFrames()
        let tall = rows(pane)

        // Its tab isn't selected when the external display is unplugged: the window moves to a
        // screen with another pixel density, and shrinks to fit it.
        pane.view.removeFromSuperview()
        window.scale = window.scale == 2 ? 1 : 2
        window.setContentSize(NSSize(width: 900, height: 300))
        show(pane, in: window)
        let short = rows(pane)
        #expect(short < tall)

        try await drawFrames()
        #expect(rows(pane) == short)
        // The shell was told the same, and its prompt is on a row the pane shows.
        pane.terminal.send(txt: "echo rows=$(stty size | cut -d' ' -f1).\n")
        #expect(await waitUntil { screen(pane).contains("rows=\(short).") })
        let viewport = try #require(pane.terminal.terminalContentSnapshot(region: .viewport))
        #expect(viewport.rows.count == short)
        #expect(viewport.rows.contains { $0.absoluteRow == viewport.cursorRow })
    }

    @Test func paneOnScreenFitsTheWindowAfterItsScreenWentAway() async throws {
        let env = try TestEnvironment()
        defer { env.tearDown() }
        let pane = env.makePane()
        defer { pane.shutDown() }
        let window = makeWindow()
        defer { window.close() }
        window.orderFront(nil)
        show(pane, in: window)
        #expect(await waitUntil { pane.terminal.process.running })
        try await drawFrames()
        let tall = rows(pane)

        window.scale = window.scale == 2 ? 1 : 2
        pane.terminal.viewDidChangeBackingProperties()
        window.setContentSize(NSSize(width: 900, height: 300))
        show(pane, in: window)
        let short = rows(pane)
        #expect(short < tall)

        try await drawFrames()
        #expect(rows(pane) == short)
    }
}
