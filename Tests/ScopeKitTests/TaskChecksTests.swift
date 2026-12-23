import Foundation
import Testing
import ScopeCore
@testable import ScopeControl
@testable import ScopeTasks

/// A task's checks and its stage: the commands that prove the work, the verdict Scope keeps of them, the stage read
/// from what the task holds, and what the record, the context file, the CLI, the MCP and the policy say of them.
@Suite struct TaskChecksTests {
    private let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func record(checks: [TaskCheck] = [], mission: Mission? = nil) -> TaskRecord {
        TaskRecord(
            scopeID: ScopeID(rawValue: "8d0c1f9e-4b6a-4c62-9c3f-2d1e7a5b9f10"), scopeRoot: "/s/acme", scopeSlug: "acme", scopeName: "Acme",
            name: "Fix login", slug: "fix-login", branch: "fix/login", root: "/h/sandboxes/acme/fix-login",
            repos: [TaskRepo(repoRelativePath: "api", sandboxPath: "/h/sandboxes/acme/fix-login/api", branch: "fix/login")],
            prompt: "Fix the login redirect.", mission: mission, checks: checks
        )
    }

    @Test func checksAreAddedOnceAndFoundByNumberIdOrCommand() throws {
        var checks: [TaskCheck] = []
        let first = try TaskChecks.add("  pnpm test ", to: &checks).get()
        _ = try TaskChecks.add("pnpm build", to: &checks).get()
        // Named again (the brief, then the agent): the same line, its verdict kept.
        TaskChecks.apply(to: &checks, id: first.id, succeeded: true, exit: "exit 0", output: "", at: t0)
        let again = try TaskChecks.add("pnpm test", to: &checks).get()
        #expect(checks.map(\.command) == ["pnpm test", "pnpm build"])
        #expect(again.id == first.id && again.state == .passed)
        #expect(TaskChecks.add("  ", to: &checks) == .failure(.emptyCommand))
        #expect(TaskChecks.index(of: "2", in: checks) == 1)
        #expect(TaskChecks.index(of: first.id, in: checks) == 0)
        #expect(TaskChecks.index(of: "pnpm build", in: checks) == 1)
        #expect(TaskChecks.index(of: "3", in: checks) == nil && TaskChecks.index(of: "0", in: checks) == nil)
    }

    @Test func theVerdictIsTheWorstOfTheChecksAndTheCaptionCountsThem() {
        var checks = [TaskCheck(command: "pnpm test"), TaskCheck(command: "pnpm build")]
        #expect(TaskChecks.verdict([]) == .none && TaskChecks.caption([]) == nil)
        #expect(TaskChecks.verdict(checks) == .pending && TaskChecks.caption(checks) == "2 checks, not run yet")
        #expect(TaskChecks.caption([checks[0]]) == "1 check, not run yet")

        TaskChecks.apply(to: &checks, id: checks[0].id, succeeded: true, exit: "exit 0", output: "ok", at: t0)
        #expect(TaskChecks.verdict(checks) == .pending && TaskChecks.caption(checks) == "1/2 checks passing")
        TaskChecks.apply(to: &checks, id: checks[1].id, succeeded: false, exit: "exit 2", output: "error TS2345", at: t0)
        #expect(TaskChecks.verdict(checks) == .failed)
        #expect(checks[1].state == .failed && checks[1].ranAt == t0 && checks[1].log == "error TS2345")
        TaskChecks.apply(to: &checks, id: checks[1].id, succeeded: true, exit: "exit 0", output: "", at: t0)
        #expect(TaskChecks.verdict(checks) == .passed && TaskChecks.caption(checks) == "2/2 checks passing")
        #expect(checks[1].log == nil)
        // A check removed while its command ran changes nothing.
        let before = checks
        TaskChecks.apply(to: &checks, id: "gone", succeeded: false, exit: "exit 1", output: "x", at: t0)
        #expect(checks == before)
    }

    @Test func theReportCarriesTheLogOfAFailureOnly() {
        var checks = [TaskCheck(command: "pnpm test"), TaskCheck(command: "pnpm build")]
        TaskChecks.apply(to: &checks, id: checks[0].id, succeeded: true, exit: "exit 0", output: "42 passed", at: t0)
        TaskChecks.apply(to: &checks, id: checks[1].id, succeeded: false, exit: "exit 2", output: "error TS2345", at: t0)
        let report = TaskChecks.report(checks)
        #expect(report == "1. [passed] `pnpm test` (exit 0)\n2. [failed] `pnpm build` (exit 2)\n```\nerror TS2345\n```\n1/2 checks passing")
        let message = TaskChecks.failureMessage(checks)
        #expect(message.hasPrefix("[Scope: the checks of this task were run and did not all pass.]"))
        #expect(message.contains("`scope task verify`") && message.contains("error TS2345") && !message.contains("42 passed"))
    }

    @Test func theStageIsTheFurthestOneTheFactsReach() {
        typealias Facts = TaskStage.Facts
        #expect(TaskStage.derive(Facts()) == .plan)
        #expect(TaskStage.derive(Facts(hasPlan: true)) == .design)
        // Checks named with the brief prove nothing until there is work to run them on.
        #expect(TaskStage.derive(Facts(hasPlan: true, verdict: .pending)) == .design)
        #expect(TaskStage.derive(Facts(hasChanges: true)) == .build)
        #expect(TaskStage.derive(Facts(hasPlan: true, hasChanges: true, verdict: .pending)) == .build)
        #expect(TaskStage.derive(Facts(hasChanges: true, verdict: .failed)) == .test)
        #expect(TaskStage.derive(Facts(hasChanges: true, verdict: .passed)) == .test)
        #expect(TaskStage.derive(Facts(hasChanges: true, verdict: .failed, pullRequestState: "open")) == .deploy)
        #expect(TaskStage.derive(Facts(pullRequestState: "merged")) == .maintain)
        // A pull request closed without a merge delivered nothing: back to what the sandbox says.
        #expect(TaskStage.derive(Facts(hasChanges: true, pullRequestState: "closed")) == .build)
        #expect(TaskStage.allCases.map(\.title) == ["Plan", "Design", "Build", "Test", "Deploy", "Maintain"])
        #expect(TaskStage.plan < .design && TaskStage.test < .deploy && !(TaskStage.maintain < .build))
    }

    @Test func theRecordKeepsItsChecksAndAnOlderOneHasNone() throws {
        var checks = [TaskCheck(command: "swift test --filter SlugTests")]
        TaskChecks.apply(to: &checks, id: checks[0].id, succeeded: false, exit: "exit 1", output: "1 failed", at: t0)
        let encoder = JSONEncoder()
        let data = try encoder.encode(record(checks: checks))
        #expect(try JSONDecoder().decode(TaskRecord.self, from: data).checks == checks)

        // A record that never had checks does not gain the key: an older build reads it untouched.
        let plain = try JSONSerialization.jsonObject(with: try encoder.encode(record())) as! [String: Any]
        #expect(plain["checks"] == nil)
        #expect(try JSONDecoder().decode(TaskRecord.self, from: JSONSerialization.data(withJSONObject: plain)).checks.isEmpty)
        // A check with an unknown state is pending, not a refused record.
        let odd = #"[{"command":"make test","state":"flaky"}]"#
        #expect(try JSONDecoder().decode([TaskCheck].self, from: Data(odd.utf8)).first?.state == .pending)
    }

    @Test func theContextFileNamesTheStagesAndTheChecks() {
        var checks = [TaskCheck(command: "pnpm test"), TaskCheck(command: "pnpm build")]
        TaskChecks.apply(to: &checks, id: checks[0].id, succeeded: true, exit: "exit 0", output: "", at: t0)
        let md = TaskProjection.agentsMarkdown(task: record(checks: checks), otherRepos: [], scopeName: "Acme")
        #expect(md.contains("## How to work"))
        for stage in TaskStage.allCases { #expect(md.contains("**\(stage.title)**")) }
        #expect(md.contains("Run `scope task verify`: it runs the checks under *Done when*"))
        #expect(md.contains("## Done when\n\nThese commands exit 0 in the sandbox (1/2 checks passing):\n\n1. [passed] `pnpm test`\n2. [pending] `pnpm build`"))
        // The goal comes first, the method after it.
        #expect(md.range(of: "## Goal")!.lowerBound < md.range(of: "## How to work")!.lowerBound)

        // Without checks the agent is asked to name its own; no empty section.
        let bare = TaskProjection.agentsMarkdown(task: record(), otherRepos: [], scopeName: "Acme")
        #expect(bare.contains("Register each one with `scope task verify --add \"<command>\"`"))
        #expect(!bare.contains("## Done when"))
        // A mission's agent orchestrates: it gets the mission protocol, not the stages.
        let mission = TaskProjection.agentsMarkdown(task: record(mission: Mission()), otherRepos: [], scopeName: "Acme")
        #expect(mission.contains("## Mission") && !mission.contains("## How to work"))
    }

    @Test func theCommandLineNamesAndRunsChecks() throws {
        func call(_ arguments: [String]) throws -> ControlCall {
            guard case .call(let call, _) = try ScopeCLI.parse(arguments) else { throw ScopeCLI.UsageError(message: "not a call", usage: "") }
            return call
        }
        #expect(try call(["task", "new", "fix login", "--verify", "pnpm test", "--verify", "pnpm build"])
            == .taskNew(TaskNewParams(prompt: "fix login", checks: ["pnpm test", "pnpm build"])))
        #expect(try call(["task", "verify"]) == .taskVerify(TaskVerifyParams()))
        #expect(try call(["task", "verify", "fix-login", "--add", "pnpm test"])
            == .taskVerify(TaskVerifyParams(task: "fix-login", add: ["pnpm test"])))
        #expect(try call(["task", "verify", "--add", "pnpm test", "--no-run"]) == .taskVerify(TaskVerifyParams(add: ["pnpm test"], run: false)))
        #expect(try call(["task", "remove", "check", "2"]) == .taskRemove(TaskRemoveParams(element: .check, target: "2")))
        #expect(throws: ScopeCLI.UsageError.self) { try ScopeCLI.parse(["task", "verify", "--no-run"]) }
        #expect(throws: ScopeCLI.UsageError.self) { try ScopeCLI.parse(["task", "verify", "a", "b"]) }
        #expect(throws: ScopeCLI.UsageError.self) { try ScopeCLI.parse(["task", "verify", "--add", " "]) }
        #expect(throws: ScopeCLI.UsageError.self) { try ScopeCLI.parse(["task", "remove", "check"]) }
    }

    @Test func theToolMapsOntoTheCallAndRoundTrips() throws {
        func tool(_ name: String, _ json: String) -> Result<ControlCall, ControlError> {
            MCPBridge.call(tool: name, arguments: Data(json.utf8))
        }
        #expect(try tool("scope_task_verify", "{}").get() == .taskVerify(TaskVerifyParams()))
        #expect(try tool("scope_task_verify", #"{"slug":"fix-login","command":"pnpm test","run":false}"#).get()
            == .taskVerify(TaskVerifyParams(task: "fix-login", add: ["pnpm test"], run: false)))
        guard case .taskNew(let params) = try tool("scope_task_new", #"{"prompt":"fix login","verify":["pnpm test"]}"#).get() else {
            Issue.record("a task with checks is a task"); return
        }
        #expect(params.checks == ["pnpm test"])
        #expect(MCPBridge.tools.contains { $0.name == "scope_task_verify" && !$0.readOnly })

        let caller = ControlCaller(client: "scope-cli/test")
        for call in [ControlCall.taskVerify(TaskVerifyParams(task: "fix-login", add: ["pnpm test"], run: false)), .taskVerify(TaskVerifyParams()),
                     .taskNew(TaskNewParams(prompt: "fix login", checks: ["pnpm test"])),
                     .taskRemove(TaskRemoveParams(element: .check, target: "1"))] {
            let request = ControlRequest(id: "abcd1234", caller: caller, call: call)
            #expect(try ControlRequest.decode(try request.encoded()).get() == request)
        }
        let verdict = ControlResponse.result(id: "7", .action(ActionResult(message: "every check passes"), .taskVerify))
        #expect(try ControlResponse.decode(try verdict.encoded(), method: .taskVerify) == verdict)
        // Recording a check answers at once; running them waits for the commands.
        #expect(ControlCall.taskVerify(TaskVerifyParams(add: ["x"], run: false)).timeout < ControlCall.taskVerify(TaskVerifyParams()).timeout)
    }

    @Test func verifyingAndRemovingACheckNeedNoApproval() {
        let external = ControlOrigin.externalAgent(client: "scope-mcp/0.4.3")
        let ask = AutomationPolicy(settings: AutomationSettings(tasks: .ask))
        #expect(ask.decide(.taskVerify(TaskVerifyParams()), from: external) == .allow)
        #expect(ask.decide(.taskRemove(TaskRemoveParams(element: .check, target: "1")), from: external) == .allow)
        #expect(AutomationPolicy(settings: AutomationSettings(agentsMayDrive: false)).decide(.taskVerify(TaskVerifyParams()), from: external) != .allow)
    }

    @Test func showPrintsTheStageAndTheChecks() {
        let task = SummaryResult.Task(id: "aaaaaaaaaaa1", slug: "fix-login", name: "Fix login", branch: "fix/login", repos: ["api"],
                                      outcome: .active, createdAt: t0, lastActivity: t0, pullRequests: [], createdByAgent: false, threads: [])
        var result = TaskShowResult(scope: "acme", task: task, prompt: "Fix the login redirect.", deliverable: nil, notes: [])
        #expect(!CLIRenderer.taskShow(result).contains("done when:"))
        result.stage = "Test"
        result.checks = [.init(command: "pnpm test", state: "passed", exit: "exit 0", ranAt: t0), .init(command: "pnpm build", state: "pending")]
        let text = CLIRenderer.taskShow(result)
        #expect(text.contains("stage       Test"))
        #expect(text.contains("done when:\n  1. [passed] pnpm test — exit 0, "))
        #expect(text.contains("  2. [pending] pnpm build\n"))
    }
}
