import Foundation
import ScopeControl
import ScopeCore
import ScopeTasks

/// A task's checks and its stage (spec §4.3 *Le cycle d'une task*): Scope keeps the commands that prove the work on
/// the record, runs them in the sandbox when asked, and reads the stage from what the task holds.
extension AppModel {
    /// Where `task` stands, from its plan, its changes, its verdict and its pull requests (`TaskStage.derive`).
    func stage(of task: TaskState) -> TaskStage {
        let hasPlan = threads(in: task.id).contains { $0.activity.plan != nil }
        let hasChanges = task.summaries.values.contains { $0.ahead > 0 || $0.files > 0 || $0.isDirty }
        return TaskStage.derive(.init(hasPlan: hasPlan, hasChanges: hasChanges, verdict: TaskChecks.verdict(task.record.checks),
                                      pullRequestState: task.record.pullRequestState))
    }

    /// Names checks on `task`. A command already listed keeps its line and its verdict.
    func addChecks(_ commands: [String], to task: TaskState) async -> Result<[TaskCheck], ControlError> {
        let commands = commands.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard !commands.contains(where: \.isEmpty) else { return .failure(.badRequest(TaskCheckError.emptyCommand.description)) }
        do {
            let record = try await env.tasks.updateChecks(for: task.id) { checks in
                for command in commands { _ = TaskChecks.add(command, to: &checks) }
            }
            task.update(record: record)
            await regenerateContextFile(of: task)
            return .success(record.checks)
        } catch {
            return .failure(.failed("could not save the checks", error: error))
        }
    }

    /// `scope task remove check`: one check out of the task, by number, id or command.
    func removeCheck(_ reference: String, of task: TaskState, by requester: CloseRequester = .user) async throws -> TaskCheck {
        guard let index = TaskChecks.index(of: reference, in: task.record.checks) else {
            throw TaskError.persistence("no check “\(reference)” on \(task.record.slug)")
        }
        let removed = task.record.checks[index]
        let record = try await env.tasks.updateChecks(for: task.id) { checks in checks.removeAll { $0.id == removed.id } }
        task.update(record: record)
        await regenerateContextFile(of: task)
        journalRemove("check", task: task, outcome: "ok", by: requester)
        return removed
    }

    /// `scope task verify`: runs every check in the task's thread directory, one after the other, and records each
    /// verdict as it lands. The checks share `TaskChecks.timeout`. With `notify`, a failure goes to the task's
    /// thread: whoever ran them was not the agent that has to fix it.
    func verify(_ task: TaskState, notify: Bool) async -> Result<[TaskCheck], ControlError> {
        let checks = task.record.checks
        guard !checks.isEmpty else { return .success([]) }
        guard !verifying.contains(task.id) else {
            return .failure(.badRequest("the checks of \(task.record.slug) are already running"))
        }
        verifying.insert(task.id)
        defer { verifying.remove(task.id) }

        Usage.click("task.verify", label: "A task's checks ran")
        let cwd = task.record.threadCwd
        var environment = task.record.environment
        environment["SCOPE_SANDBOX"] = cwd.path
        environment["SCOPE_SCOPE"] = scope(task.scopeID)?.declaration.slug ?? task.record.scopeSlug
        let shell = await env.shell.environment()
        let runner = ShellCommandRunner(shell: shell.shell, baseEnvironment: shell.variables)
        let deadline = ContinuousClock.now + TaskChecks.timeout
        for check in checks {
            let left = deadline - ContinuousClock.now
            let outcome = left > .seconds(1)
                ? await runner.run(check.command, in: cwd, environment: environment, timeout: left)
                : CommandOutcome(exitCode: nil, timedOut: true)
            do {
                let record = try await env.tasks.updateChecks(for: task.id) { current in
                    TaskChecks.apply(to: &current, id: check.id, succeeded: outcome.succeeded, exit: outcome.summary,
                                     output: outcome.output, at: .now)
                }
                task.update(record: record)
            } catch {
                return .failure(.failed("could not record the verdict of `\(check.command)`", error: error))
            }
        }
        await regenerateContextFile(of: task)
        let verdict = task.record.checks
        if notify, TaskChecks.verdict(verdict) == .failed {
            let text = TaskChecks.failureMessage(verdict)
            if let thread = threads(in: task.id).first(where: { $0.isAlive && $0.deliversEvents }) {
                if case .failed(let why) = deliver(text, to: thread.id, label: "task checks") {
                    problems.warn("The checks of “\(task.record.name)” failed", detail: "\(why)\n\n\(text)", scope: task.scopeID)
                }
            } else {
                problems.warn("The checks of “\(task.record.name)” failed", detail: text, scope: task.scopeID)
            }
        }
        return .success(verdict)
    }

    func verifyFromUI(_ task: TaskState) {
        Task { _ = await verify(task, notify: true) }
    }

    func removeCheckFromUI(_ check: TaskCheck, of task: TaskState) {
        Usage.click("task.remove-check", label: "Remove a check")
        Task {
            do { _ = try await removeCheck(check.id, of: task) } catch {
                problems.error("Could not remove the check", error: error, scope: task.scopeID)
            }
        }
    }
}
