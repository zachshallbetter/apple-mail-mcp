import AppKit
import SwiftUI

// Host app (decision 0006): registers the background agent and shows its state. It lives only in the menu bar
// (LSUIElement): no Dock icon and no ⌘-Tab entry; the menu bar icon opens the window.
@main
struct AppleMailMCPApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        Window("Apple Mail MCP", id: "main") {
            MainWindow(model: model)
                .frame(minWidth: 760, minHeight: 500)
                .modifier(InstallsMenuBarItem(model: model))
        }
        .defaultSize(width: 920, height: 620)
        .defaultLaunchBehavior(.presented)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }

        Settings {
            SettingsWindow(model: model)
        }
    }
}

private struct InstallsMenuBarItem: ViewModifier {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    func body(content: Content) -> some View {
        content.onAppear {
            // A menu-bar-only app isn't brought forward when it opens a window; do it so the window isn't hidden.
            NSApp.activate()
            model.openSettingsWindow = {
                openSettings()
                NSApp.activate()
            }
            #if DEBUG
            if Snapshot.requested {
                Snapshot.run(model)
                return
            }
            #endif
            MenuBarItem.install(model, openWindow: openWindow)
            ConfirmationLink.shared.start()
        }
    }
}
