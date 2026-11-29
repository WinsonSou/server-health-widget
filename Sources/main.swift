import AppKit
import SwiftUI

let arguments = CommandLine.arguments

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(2)
}

func collectOnce() -> Snapshot {
    let collector = Collector()
    collector.runOnce()
    return collector.current()
}

/// Renders the card off-screen through ImageRenderer, at 2x.
@MainActor
func renderCard(_ snapshot: Snapshot, to path: String) {
    _ = NSApplication.shared
    let store = Store()
    store.snapshot = snapshot
    let renderer = ImageRenderer(content: CardView(store: store))
    renderer.scale = 2
    guard let image = renderer.cgImage else { fail("render failed: no image") }
    let bitmap = NSBitmapImageRep(cgImage: image)
    guard let data = bitmap.representation(using: .png, properties: [:]) else {
        fail("render failed: no PNG data")
    }
    do {
        try data.write(to: URL(fileURLWithPath: path))
    } catch {
        fail("cannot write \(path): \(error.localizedDescription)")
    }
    print("wrote \(path) (\(image.width)x\(image.height))")
}

/// SwiftUI content swallows mouse-down, so a borderless window never starts a drag by itself.
final class DraggableHostingView<Content: View>: NSHostingView<Content> {
    override func mouseDown(with event: NSEvent) {
        window?.performDrag(with: event)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {    private let collector = Collector()
    private let store = Store()
    private var window: NSWindow?
    private var statusItem: NSStatusItem?
    private var redrawTimer: Timer?
    /// Bottom-left corner of the card, i.e. what the user dragged it to.
    private var anchor = NSPoint.zero

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        // One blocking pass so the card opens at its real size instead of growing into place.
        collector.runOnce()
        store.snapshot = collector.current()
        collector.start()
        makeStatusItem()
        makeWindow()
        redrawTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.store.snapshot = self.collector.current()
            self.fitWindow()
        }
    }

    private func makeWindow() {
        let hosting = DraggableHostingView(rootView: CardView(store: store))
        hosting.setFrameSize(NSSize(width: 380, height: 200))
        hosting.layoutSubtreeIfNeeded()

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 380, height: max(hosting.fittingSize.height, 40)),
                              styleMask: .borderless,
                              backing: .buffered,
                              defer: false)
        window.contentView = hosting
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.isMovableByWindowBackground = true
        // Finder's desktop picture window sits exactly at .desktopIconWindow on this macOS
        // build and covers anything ordered at that level, so the card goes one notch above it.
        // Still far below ordinary windows: it stays behind everything but the desktop.
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
        window.delegate = self
        anchor = savedOrigin() ?? defaultOrigin(for: window.frame.size)
        window.setFrameOrigin(anchor)
        window.orderFrontRegardless()
        self.window = window
        fitWindow()
    }

    /// Keeps the card's bottom edge where the user put it while the content height changes,
    /// and never lets the card hang off the screen.
    private func fitWindow() {
        guard let window, let hosting = window.contentView as? NSHostingView<CardView> else { return }
        let height = max(hosting.fittingSize.height.rounded(.up), 40)
        var origin = anchor
        if let visible = NSScreen.main?.visibleFrame {
            origin.y = min(origin.y, visible.maxY - height)
            origin.x = min(max(origin.x, visible.minX), visible.maxX - 380)
        }
        let frame = NSRect(x: origin.x, y: origin.y, width: 380, height: height)
        guard frame != window.frame else { return }
        window.setFrame(frame, display: true)
    }

    private func makeStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = NSImage(systemSymbolName: "server.rack", accessibilityDescription: "Server health")
        item.button?.image?.isTemplate = true

        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "Restart collectors", action: #selector(restartCollectors), keyEquivalent: "r"))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(quit), keyEquivalent: "q"))
        for entry in menu.items where entry.action != nil {
            entry.target = self
        }
        item.menu = menu
        statusItem = item
    }

    @objc private func restartCollectors() {
        store.snapshot = Snapshot()
        collector.start()
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    func windowDidMove(_ notification: Notification) {
        guard let window else { return }
        anchor = window.frame.origin
        UserDefaults.standard.set(NSStringFromPoint(anchor), forKey: "ServerHealth.origin")
    }

    private func savedOrigin() -> NSPoint? {
        guard let stored = UserDefaults.standard.string(forKey: "ServerHealth.origin") else { return nil }
        let point = NSPointFromString(stored)
        return point == .zero ? nil : point
    }

    private func defaultOrigin(for size: NSSize) -> NSPoint {
        guard let screen = NSScreen.main else { return NSPoint(x: 100, y: 100) }
        let visible = screen.visibleFrame
        return NSPoint(x: visible.maxX - size.width - 24, y: visible.minY + 24)
    }
}

if arguments.contains("--dump") {
    print(collectOnce().json)
    exit(0)
} else if let index = arguments.firstIndex(of: "--render") {
    guard index + 1 < arguments.count else { fail("usage: ServerHealth --render <path.png>") }
    MainActor.assumeIsolated { renderCard(collectOnce(), to: arguments[index + 1]) }
    exit(0)
} else {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
