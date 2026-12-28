import AppKit
import Observation
import SwiftUI

/// The menu bar icon: a click opens the main window; a right-click (or Control-click) shows the panel below it.
/// SwiftUI's MenuBarExtra can't tell the two apart, so this is an AppKit status item, as in Pistachio.
@MainActor
final class MenuBarItem: NSObject {
    private static var shared: MenuBarItem?
    private let model: AppModel
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let popover = NSPopover()

    static func install(_ model: AppModel, openWindow: OpenWindowAction) {
        model.openMainWindow = {
            openWindow(id: "main")
            NSApp.activate()
        }
        guard shared == nil else { return }
        shared = MenuBarItem(model: model)
    }

    private init(model: AppModel) {
        self.model = model
        super.init()
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(
            rootView: MenuBarPanel(model: model) { [weak self] in self?.popover.performClose(nil) })
        guard let button = item.button else { return }
        button.target = self
        button.action = #selector(clicked)
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        showCondition()
        // Status changes come from other processes (the agent, System Settings), so look again every two minutes.
        Timer.scheduledTimer(withTimeInterval: 120, repeats: true) { _ in
            MainActor.assumeIsolated { MenuBarItem.shared?.model.refresh() }
        }
        model.refresh()
    }

    /// Redraws the icon for the model's condition, and again whenever it changes.
    private func showCondition() {
        let condition = withObservationTracking {
            model.condition
        } onChange: {
            Task { @MainActor in MenuBarItem.shared?.showCondition() }
        }
        guard let button = item.button else { return }
        let (symbol, tip): (String, String) =
            switch condition {
            case .ready: ("envelope.badge.shield.half.filled", "Apple Mail MCP is ready")
            case .needsSetup: ("envelope.badge", "Apple Mail MCP needs setup")
            case .off: ("envelope", "Apple Mail MCP's background agent is off")
            case .waiting: ("paperplane.circle.fill", "A send is waiting for your confirmation")
            }
        let icon = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)
        icon?.isTemplate = true
        button.image = icon
        button.appearsDisabled = condition == .off
        button.toolTip = tip + ". Click to open, right-click for status."
    }

    @objc private func clicked(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        let wantsPanel = event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true
        if popover.isShown {
            popover.performClose(nil)
            if wantsPanel { return }
        }
        if wantsPanel {
            model.refresh()
            popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
            if let window = popover.contentViewController?.view.window {
                window.makeKey()
                // Pointer opening should not select the first footer button. Keep the normal key-view loop
                // so Tab can still move focus to a button and display its keyboard focus indicator.
                window.makeFirstResponder(nil)
            }
        } else {
            model.openMainWindow()
        }
    }
}

struct MenuBarPanel: View {
    let model: AppModel
    var close: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                IconTile(symbol: "envelope.fill", size: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Apple Mail MCP").font(.headline)
                    Text(model.setupComplete ? "Ready" : "Setup needed").font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
            }
            Card(padding: 12) {
                CardRow(label: "Agent") { StatusText(text: model.agent.label, dot: model.agent.dot) }
                CardRow(label: "Mail data") {
                    StatusText(text: model.fullDiskAccess.label, dot: model.fullDiskAccess.dot)
                }
                CardRow(label: "Index") { Text(IndexText.describe(model)).foregroundStyle(.secondary) }
                CardRow(label: "Sending", last: true) {
                    Text(model.settings?.sendEnabled == true ? "On" : "Off").foregroundStyle(.secondary)
                }
            }
            if let entry = model.activity.first {
                Label(ActivityRow.describe(entry), systemImage: "clock").font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Divider()
            HStack {
                Button("Open Apple Mail MCP") {
                    close()
                    model.openMainWindow()
                }
                Spacer()
                Button("Settings…") {
                    close()
                    model.openSettingsWindow()
                }
                Button("Quit") {
                    close()
                    NSApp.terminate(nil)
                }
            }
            .buttonStyle(.borderless)
        }
        .padding(12)
        .frame(width: 320)
        .onAppear { model.refresh() }
    }
}
