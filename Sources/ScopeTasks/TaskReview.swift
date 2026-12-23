import Foundation

/// The review of a task by an agent that did not write it (`scope task review`): a second thread in the task's
/// sandbox, with a context of its own and this brief. Anthropic's AI-native SDLC playbook asks for a reviewer
/// independent of the author; what makes it independent here is the fresh context, and that it changes nothing.
public enum TaskReview {
    /// The row label of a review thread.
    public static let title = "Review"

    /// What the reviewer is asked. `author` is the thread that did the work, when the task has one: the findings
    /// go back to it. `focus` is what the caller wants looked at first.
    public static func prompt(task: TaskRecord, author: String?, focus: String? = nil) -> String {
        var lines = [
            "You are the reviewer of the task “\(task.name)”, not its author: another agent wrote this change"
                + (author.map { " (thread \($0))" } ?? "") + ". You come to it with a fresh context, which is the point: "
                + "judge the change against the brief, not against the author's account of it.",
            "",
            "Read first: the brief" + (task.checks.isEmpty ? "" : " and *Done when*") + " in your context file, then the whole change — "
                + "in each sandbox, `git diff @{upstream}...HEAD` for what is committed and `git diff HEAD` for what is not — "
                + "and the code around it.",
            "",
            "Look for, in this order:",
            "1. Correctness: a bug, a case the brief asks for that the change misses, a regression in the code it touches.",
            "2. Proof: what shows it works. "
                + (task.checks.isEmpty ? "The task names no check: say what would prove it."
                                       : "Run `scope task verify` and read the verdict; say which behaviour no check covers."),
            "3. Scope: changes the brief did not ask for.",
            "Skip style, and anything a linter or a formatter decides.",
            "",
            "Change nothing: no edit, no commit, no push. You report; the author fixes.",
            "",
            "Each finding is `Important` (it would break something, or the brief is not met) or `Nit`, with a `file:line`, "
                + "what is wrong and the evidence: the input that breaks it, the output you saw. No finding is a valid "
                + "result: say what you checked. A finding neither approves nor blocks the change: the user decides.",
            "",
        ]
        if let author {
            lines.append("When you are done, send the findings to the author — `scope thread send \(author) \"<findings>\"` — "
                + "and end with the same list as your answer.")
        } else {
            lines.append("When you are done, end with the list of findings as your answer.")
        }
        if let focus = focus?.trimmingCharacters(in: .whitespacesAndNewlines), !focus.isEmpty {
            lines += ["", "Look first at: \(focus)"]
        }
        return lines.joined(separator: "\n")
    }
}
