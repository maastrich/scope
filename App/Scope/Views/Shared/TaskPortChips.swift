import SwiftUI
import ScopeCore

/// `localhost:41003 ↗` for each port of the task's block something listens on: the dev servers the task is running.
/// A click opens it in the task's Browser pane (the system browser with ⌥, or as the preference says). Nothing is
/// drawn when no port is taken.
struct TaskPortChips: View {
    @Environment(AppModel.self) private var model
    let task: TaskState
    var compact = false

    var body: some View {
        if !task.listeningPorts.isEmpty || !task.otherPorts.isEmpty {
            FlowRow(spacing: 6) {
                // The block's first, then what the task serves elsewhere (5173 without --port $SCOPE_PORT).
                ForEach(task.listeningPorts + task.otherPorts, id: \.self) { port in
                    Button {
                        model.openPort(port, of: task)
                    } label: {
                        HStack(spacing: 3) {
                            Text("localhost:\(String(port))")
                                .font(.system(size: compact ? 10.5 : 11, design: .monospaced))
                            Image(systemName: "arrow.up.right")
                                .font(.system(size: compact ? 8 : 9, weight: .semibold))
                        }
                        .padding(.horizontal, 6)
                        .frame(height: compact ? 17 : 19)
                        .background(Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 4))
                        .foregroundStyle(Color.accentColor)
                    }
                    .buttonStyle(.plain)
                    .cursor(.pointingHand)
                    .help("Open http://localhost:\(String(port)) in the Browser pane — a server of this task listens there; ⌥-click for the system browser")
                    .accessibilityLabel("Open localhost port \(String(port))")
                    .usageID("task-port", label: "Open a task's port")
                }
            }
        }
    }
}

/// `1.2 GB on disk`, from the task's last measurement; nothing until one was made.
struct TaskDiskCaption: View {
    let task: TaskState

    var body: some View {
        if let usage = task.diskUsage {
            Text("\(SandboxSize.text(usage.bytes)) on disk")
                .help("What the task's sandboxes take, measured \(usage.measuredAt.formatted(.relative(presentation: .named)))")
                .accessibilityLabel("\(SandboxSize.text(usage.bytes)) on disk")
        }
    }
}
