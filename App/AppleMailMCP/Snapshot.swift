#if DEBUG
import AppKit
import SwiftUI

/// Debug builds only. `Apple Mail MCP --snapshot DIR` draws each page, the menu bar panel and the Settings window to
/// PNGs in DIR and exits. An app may always draw its own views, so this needs no screen-recording permission (the same
/// approach as Pistachio's Snapshot).
@MainActor
enum Snapshot {
    static var directory: String? {
        let arguments = CommandLine.arguments
        guard let index = arguments.firstIndex(of: "--snapshot"), index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
    }

    static var requested: Bool { directory != nil }

    static func run(_ model: AppModel) {
        guard let directory else { return }
        model.refresh()
        // The agent's report arrives asynchronously; wait for it (or its absence) before drawing.
        let deadline = Date().addingTimeInterval(10)
        while model.checkingAgent, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let suffix = appearance == .aqua ? "light" : "dark"
            for page in AppModel.Page.allCases {
                model.page = page
                draw(
                    MainWindow(model: model).frame(width: 920, height: 620), name: "page-\(page.rawValue)-\(suffix)",
                    appearance: appearance, in: directory)
            }
            draw(MenuBarPanel(model: model).fixedSize(), name: "menu-bar-panel-\(suffix)", appearance: appearance, in: directory)
            draw(SettingsWindow(model: model), name: "settings-\(suffix)", appearance: appearance, in: directory)
        }
        NSApp.terminate(nil)
    }

    private static func draw(_ view: some View, name: String, appearance: NSAppearance.Name, in directory: String) {
        // A window paints its own background; a view drawn on its own needs one behind it.
        let host = NSHostingView(rootView: view.background(Color(nsColor: .windowBackgroundColor)))
        host.appearance = NSAppearance(named: appearance)
        let size = host.fittingSize
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: appearance)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        let url = URL(fileURLWithPath: directory).appendingPathComponent("\(name).png")
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }
}
#endif
