import Foundation

/// Where a task stands in its lifecycle (spec §4.3 *Le cycle d'une task*). The six stages are the ones of Anthropic's
/// AI-native SDLC playbook, kept under their names: Plan, Design, Build, Test, Deploy, Maintain. A stage is never
/// declared by the agent: it is read from what the task holds (a plan, changes, a verdict, a pull request), so it
/// cannot say more than the work does.
public enum TaskStage: String, Codable, Sendable, CaseIterable, Comparable {
    /// The intent is captured (the brief); nothing else exists yet.
    case plan
    /// The agent has a plan and has not changed a file.
    case design
    /// Files are changing in the sandbox.
    case build
    /// The task's checks have been run on the changes.
    case test
    /// A pull request is open: review, CI, conflicts.
    case deploy
    /// The pull request merged.
    case maintain

    public var title: String {
        switch self {
        case .plan: "Plan"
        case .design: "Design"
        case .build: "Build"
        case .test: "Test"
        case .deploy: "Deploy"
        case .maintain: "Maintain"
        }
    }

    /// What the stage is about, for a tooltip.
    public var summary: String {
        switch self {
        case .plan: "The intent is captured; no plan and no change yet"
        case .design: "The agent has a plan and has not changed a file"
        case .build: "Files are changing in the sandbox"
        case .test: "The task's checks were run on the changes"
        case .deploy: "A pull request is open: review, CI, conflicts"
        case .maintain: "The pull request merged"
        }
    }

    public static func < (lhs: TaskStage, rhs: TaskStage) -> Bool {
        allCases.firstIndex(of: lhs)! < allCases.firstIndex(of: rhs)!
    }

    /// What a stage is derived from.
    public struct Facts: Sendable, Equatable {
        /// An agent of the task holds a plan (plan mode, a to-do list).
        public var hasPlan: Bool
        /// A sandbox has commits past its base, or uncommitted files.
        public var hasChanges: Bool
        public var verdict: TaskVerdict
        /// `open`, `merged`, `closed` for the task as a whole (`TaskRecord.pullRequestState`), `nil` without one.
        public var pullRequestState: String?

        public init(hasPlan: Bool = false, hasChanges: Bool = false, verdict: TaskVerdict = .none, pullRequestState: String? = nil) {
            self.hasPlan = hasPlan
            self.hasChanges = hasChanges
            self.verdict = verdict
            self.pullRequestState = pullRequestState
        }
    }

    /// The furthest stage the facts reach. A closed pull request delivers nothing: the task is back to what its
    /// sandbox says. A failed check is still the Test stage: it has been run, and the verdict says how it went.
    public static func derive(_ facts: Facts) -> TaskStage {
        switch facts.pullRequestState {
        case "merged": return .maintain
        case "open": return .deploy
        default: break
        }
        if facts.hasChanges {
            return facts.verdict == .passed || facts.verdict == .failed ? .test : .build
        }
        return facts.hasPlan ? .design : .plan
    }

    /// What the task's agent is told about working through the stages, one line each: the playbook's plays that an
    /// agent can apply alone in a sandbox.
    static func guidance(task: TaskRecord) -> [String] {
        let verify = task.checks.isEmpty
            ? "Give yourself a feedback loop: a command that comes back pass or fail (the tests, a build, a linter). "
                + "Register each one with `scope task verify --add \"<command>\"`; it runs them in the sandbox and keeps the verdict."
            : "Run `scope task verify`: it runs the checks under *Done when* in the sandbox and keeps the verdict. "
                + "Add one you find missing with `--add \"<command>\"`."
        return [
            "Work through the stages in order. Scope shows the user which one the task has reached, from what it holds, not from what you say.",
            "",
            "1. **Plan** — restate the intent: the problem, the expected outcome, what is out of scope, what done looks like. A real doubt about it is asked before any code.",
            "2. **Design** — read the code, then write the plan before editing: the files that change, the order, the tests, what could break. Iterate until someone else could implement from the plan alone.",
            "3. **Build** — implement the plan in small commits. If the implementation diverges, update the plan.",
            "4. **Test** — \(verify) For a bug, write the failing test first. Report evidence, not a claim: paste the output.",
            "5. **Deploy** — once the checks pass, have a change that is more than trivial read by a second agent — `scope task review` — and fix what it marks Important; then open the pull request. Scope sends CI failures, review comments and conflicts back to this thread: fix them until it is mergeable.",
            "6. **Maintain** — what is left becomes the next intent: say it in your report. A mistake you made twice belongs in the repository's `CLAUDE.md`.",
        ]
    }
}
