import SwiftUI

/// The Settings window: one tab per section, each a short form, as in Pistachio.
struct SettingsWindow: View {
    let model: AppModel

    var body: some View {
        TabView {
            Form {
                Section {
                    Toggle("Run the background agent", isOn: Binding(get: { model.agentRunning }, set: { model.setAgent(on: $0) }))
                    Toggle("Open Apple Mail MCP at login", isOn: Binding(get: { model.opensAtLogin }, set: { model.setOpensAtLogin($0) }))
                    Text("The agent keeps your mail index current and serves MCP clients. It starts with your Mac while it's on.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Section {
                    LabeledContent("Agent folder") {
                        Button("Show in Finder") { model.revealSupportFolder() }
                    }
                    LabeledContent("Login Items") {
                        Button("Open Settings") { model.openLoginItems() }
                    }
                }
            }
            .formStyle(.grouped)
            .tabItem { Label("General", systemImage: "slider.horizontal.3") }

            Form {
                LabeledContent("Version", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
                LabeledContent("License", value: "Apache-2.0")
                Text("Apple and Apple Mail are trademarks of Apple Inc. This project is not affiliated with Apple.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            .formStyle(.grouped)
            .tabItem { Label("About", systemImage: "info.circle") }
        }
        .frame(width: 520, height: 320)
        .onAppear { model.refresh() }
    }
}
