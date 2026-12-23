import Foundation

/// One check of a task: a shell command that proves the work, run in the sandbox by `scope task verify`. The agent's
/// feedback loop (spec §4.3 *Le cycle d'une task*): something it can run that comes back pass or fail, whose verdict
/// Scope keeps so "done" is evidence and not a sentence in a reply.
public struct TaskCheck: Codable, Sendable, Equatable, Hashable, Identifiable {
    public enum State: String, Codable, Sendable, CaseIterable {
        /// Named, never run — or changed since.
        case pending
        /// The command exited 0.
        case passed
        /// The command failed; `log` says how.
        case failed
    }

    public var id: String
    public var command: String
    public var state: State
    public var ranAt: Date?
    /// `exit 0`, `exit 1`, `timed out`: how the last run ended.
    public var exit: String?
    /// The end of the last run's output, bounded like a milestone's (`Mission.logLimit`).
    public var log: String?

    public init(id: String = Milestone.newID(), command: String, state: State = .pending, ranAt: Date? = nil,
                exit: String? = nil, log: String? = nil) {
        self.id = id
        self.command = command.trimmingCharacters(in: .whitespacesAndNewlines)
        self.state = state
        self.ranAt = ranAt
        self.exit = exit
        self.log = log
    }

    private enum CodingKeys: String, CodingKey { case id, command, state, ranAt, exit, log }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? container.decodeIfPresent(String.self, forKey: .id)).flatMap { $0 } ?? Milestone.newID()
        command = try container.decode(String.self, forKey: .command)
        state = (try? container.decodeIfPresent(State.self, forKey: .state)).flatMap { $0 } ?? .pending
        ranAt = (try? container.decodeIfPresent(Date.self, forKey: .ranAt)).flatMap { $0 }
        exit = (try? container.decodeIfPresent(String.self, forKey: .exit)).flatMap { $0 }
        log = (try? container.decodeIfPresent(String.self, forKey: .log)).flatMap { $0 }
    }
}

/// What a task's checks say together.
public enum TaskVerdict: String, Codable, Sendable, CaseIterable {
    /// The task names no check.
    case none
    /// Some check has never run.
    case pending
    /// Every check passed on its last run.
    case passed
    /// A check failed on its last run.
    case failed
}

/// Operations on a task's checks (`TaskRecord.checks`). Pure: the app runs the commands and hands back what they said.
public enum TaskChecks {
    /// How long a run of all the checks may take together: the bound of a milestone's validation.
    public static let timeout: Duration = Mission.validationTimeout

    /// Adds `command` at the end. An empty one is refused; one already listed is returned as it is, so naming a
    /// check twice (the brief, then the agent) keeps one line and its verdict.
    public static func add(_ command: String, to checks: inout [TaskCheck]) -> Result<TaskCheck, TaskCheckError> {
        let command = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty else { return .failure(.emptyCommand) }
        if let known = checks.first(where: { $0.command == command }) { return .success(known) }
        let check = TaskCheck(command: command)
        checks.append(check)
        return .success(check)
    }

    /// The check `reference` names: its 1-based number, its id, or its command.
    public static func index(of reference: String, in checks: [TaskCheck]) -> Int? {
        let trimmed = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        if let number = Int(trimmed), checks.indices.contains(number - 1) { return number - 1 }
        if let found = checks.firstIndex(where: { $0.id == trimmed }) { return found }
        return checks.firstIndex { $0.command == trimmed }
    }

    /// Records what a run of check `id` said. A check removed while its command ran is left alone.
    public static func apply(to checks: inout [TaskCheck], id: String, succeeded: Bool, exit: String, output: String, at date: Date) {
        guard let index = checks.firstIndex(where: { $0.id == id }) else { return }
        checks[index].state = succeeded ? .passed : .failed
        checks[index].ranAt = date
        checks[index].exit = exit
        checks[index].log = Mission.tail(output)
    }

    public static func verdict(_ checks: [TaskCheck]) -> TaskVerdict {
        if checks.isEmpty { return .none }
        if checks.contains(where: { $0.state == .failed }) { return .failed }
        if checks.contains(where: { $0.state == .pending }) { return .pending }
        return .passed
    }

    /// `2/3 checks passing`, `1 check, not run yet`; `nil` without checks.
    public static func caption(_ checks: [TaskCheck]) -> String? {
        guard !checks.isEmpty else { return nil }
        let noun = checks.count == 1 ? "check" : "checks"
        if checks.allSatisfy({ $0.state == .pending }) { return "\(checks.count) \(noun), not run yet" }
        return "\(checks.filter { $0.state == .passed }.count)/\(checks.count) \(noun) passing"
    }

    /// What `scope task verify` answers: one line per check, the log of each failure under it.
    public static func report(_ checks: [TaskCheck]) -> String {
        var lines: [String] = []
        for (index, check) in checks.enumerated() {
            lines.append("\(index + 1). [\(check.state.rawValue)] `\(check.command)`" + (check.exit.map { " (\($0))" } ?? ""))
            if check.state == .failed, let log = check.log {
                lines.append("```")
                lines.append(log)
                lines.append("```")
            }
        }
        if let caption = caption(checks) { lines.append(caption) }
        return lines.joined(separator: "\n")
    }

    /// The message a task's thread gets when someone else ran its checks and one failed.
    public static func failureMessage(_ checks: [TaskCheck]) -> String {
        "[Scope: the checks of this task were run and did not all pass.]\n"
            + "Fix what fails, then run them again (`scope task verify`).\n\n"
            + report(checks)
    }
}

public enum TaskCheckError: Error, Sendable, Equatable, CustomStringConvertible {
    case emptyCommand

    public var description: String {
        switch self {
        case .emptyCommand: "a check needs a command"
        }
    }
}
