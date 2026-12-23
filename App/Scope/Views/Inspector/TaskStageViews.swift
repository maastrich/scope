import SwiftUI
import ScopeCore
import ScopeTasks

/// The six stages of a task in a line, the one it has reached in primary ink (`TaskStage`). Read from what the task
/// holds, never set: nothing here is a control.
struct StageStrip: View {
    let stage: TaskStage

    var body: some View {
        HStack(spacing: 4) {
            ForEach(TaskStage.allCases, id: \.self) { step in
                if step != .plan {
                    Image(systemName: "chevron.compact.right")
                        .font(.system(size: 9))
                        .foregroundStyle(Ink.tertiary)
                        .accessibilityHidden(true)
                }
                Text(step.title)
                    .font(.system(size: 11, weight: step == stage ? .semibold : .regular))
                    .foregroundStyle(step == stage ? Ink.primary : step < stage ? Ink.secondary : Ink.tertiary)
                    .lineLimit(1)
                    .help(step.summary)
            }
            Spacer(minLength: 0)
        }
        .minimumScaleFactor(0.85)
        .padding(.vertical, 4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Stage: \(stage.title)")
        .accessibilityHint(stage.summary)
        .usageID("task.stage", label: "Task stage strip")
    }
}

/// *Done when*: the task's checks with the verdict of their last run, and the button that runs them now.
struct TaskChecksList: View {
    @Environment(AppModel.self) private var model
    let task: TaskState

    var body: some View {
        let checks = task.record.checks
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Image(systemName: "checklist")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Ink.secondary)
                Text("Done when")
                    .font(.system(size: 11.5, weight: .semibold))
                if let caption = TaskChecks.caption(checks) {
                    Text(caption)
                        .font(.scopeCaption.monospacedDigit())
                        .foregroundStyle(Ink.tertiary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                if model.verifying.contains(task.id) {
                    ProgressView().controlSize(.mini)
                } else {
                    Button("Run") { model.verifyFromUI(task) }
                        .buttonStyle(.scopeLink)
                        .font(.scopeCaption)
                        .help("Run the checks in the sandbox now; a failure goes to the task's thread")
                        .usageID("task.verify-run", label: "Run a task's checks")
                }
            }
            .padding(.bottom, 2)
            ForEach(Array(checks.enumerated()), id: \.element.id) { index, check in
                CheckRow(task: task, number: index + 1, check: check)
            }
        }
        .padding(.vertical, 6)
    }
}

private struct CheckRow: View {
    @Environment(AppModel.self) private var model
    let task: TaskState
    let number: Int
    let check: TaskCheck
    @State private var hovering = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(color)
                .frame(width: 14)
                .accessibilityLabel(check.state.rawValue)
            Text(check.command)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(Ink.primary)
                .lineLimit(1)
                .truncationMode(.middle)
            if check.state == .failed, let exit = check.exit {
                Text(exit)
                    .font(.scopeCaption)
                    .foregroundStyle(Color("WarningText"))
                    .lineLimit(1)
                    .fixedSize()
            }
            Spacer(minLength: 0)
            Button {
                model.removeCheckFromUI(check, of: task)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10))
            }
            .buttonStyle(.iconTight)
            .foregroundStyle(Ink.tertiary)
            .help("Remove Check")
            .accessibilityLabel("Remove the check \(check.command)")
            .usageID("task.check-remove", label: "Remove a check")
            .opacity(hovering ? 1 : 0)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(hovering ? Fill.hover : .clear, in: RoundedRectangle(cornerRadius: 5))
        .padding(.horizontal, -6)
        .onHover { hovering = $0 }
        .help(check.log ?? check.command)
        .contextMenu {
            Button("Remove Check") { model.removeCheckFromUI(check, of: task) }
        }
    }

    private var symbol: String {
        switch check.state {
        case .pending: "circle"
        case .passed: "checkmark.circle.fill"
        case .failed: "xmark.circle"
        }
    }

    private var color: Color {
        switch check.state {
        case .pending: Ink.tertiary
        case .passed: ThreadStateStyle.done
        case .failed: Color(nsColor: .systemRed)
        }
    }
}
