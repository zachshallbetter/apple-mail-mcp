import SwiftUI

/// First-run setup, at the top of Overview until the agent can serve clients: each step with its state and the one
/// action that moves it on.
struct SetupCard: View {
    let model: AppModel
    @AppStorage("copiedClientCommand") private var copiedClientCommand = false

    var body: some View {
        Card {
            SetupStep(
                number: 1, title: "Turn on the background agent",
                detail: "It keeps your mail index current and serves MCP clients.",
                done: model.agentRunning
            ) {
                Button("Turn On") { model.setAgent(on: true) }
            }
            SetupStep(
                number: 2, title: "Allow Full Disk Access",
                detail: "Turn on Apple Mail MCP in the list so the agent can read Mail's data.",
                done: model.fullDiskAccess == .granted, enabled: model.agentRunning
            ) {
                Button("Open Settings") { model.openFullDiskAccess() }
            }
            SetupStep(
                number: 3, title: "Allow control of Mail",
                detail: model.mailControl == .denied
                    ? "Turned off. Turn it on for Apple Mail MCP under Automation."
                    : "Lets the agent create drafts, file messages and send what you confirm.",
                done: model.mailControl == .granted, enabled: model.agentRunning && model.fullDiskAccess == .granted
            ) {
                if model.mailControl == .denied {
                    Button("Open Settings") { model.openAutomation() }
                } else if model.requestingMailAccess {
                    ProgressView().controlSize(.small)
                } else {
                    Button("Ask Now") { model.requestMailAccess() }
                }
            }
            SetupStep(
                number: 4, title: "Connect a client", detail: "Add the server to Claude Code or another MCP client.",
                done: copiedClientCommand, enabled: model.setupComplete, last: true
            ) {
                Button("Copy Command") {
                    model.copy(model.addCommand)
                    copiedClientCommand = true
                }
            }
        }
    }
}

/// One setup step: a number (a check once done), what to do, why, and its action while it isn't done.
struct SetupStep<Action: View>: View {
    let number: Int
    let title: String
    let detail: String
    let done: Bool
    var enabled = true
    var last = false
    @ViewBuilder let action: () -> Action

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                ZStack {
                    Circle().fill(done ? AnyShapeStyle(Color.green.gradient) : AnyShapeStyle(.quaternary))
                    if done {
                        Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).foregroundStyle(.white)
                    } else {
                        Text("\(number)").font(.callout.weight(.semibold)).monospacedDigit()
                            .foregroundStyle(enabled ? .primary : .tertiary)
                    }
                }
                .frame(width: 24, height: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.body.weight(.semibold)).foregroundStyle(enabled || done ? .primary : .secondary)
                    Text(detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                if !done { action().disabled(!enabled) }
            }
            .padding(.vertical, 12)
            if !last { Divider() }
        }
    }
}
