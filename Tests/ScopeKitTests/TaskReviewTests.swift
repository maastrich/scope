import Foundation
import Testing
import ScopeCore
@testable import ScopeControl
@testable import ScopeTasks

/// `scope task review`: the brief a reviewer gets, and how the command line and the tool ask for one.
@Suite struct TaskReviewTests {
    private func record(checks: [TaskCheck] = []) -> TaskRecord {
        TaskRecord(
            scopeID: ScopeID(rawValue: "8d0c1f9e-4b6a-4c62-9c3f-2d1e7a5b9f10"), scopeRoot: "/s/acme", scopeSlug: "acme", scopeName: "Acme",
            name: "Fix login", slug: "fix-login", branch: "fix/login", root: "/h/sandboxes/acme/fix-login",
            repos: [TaskRepo(repoRelativePath: "api", sandboxPath: "/h/sandboxes/acme/fix-login/api", branch: "fix/login")],
            prompt: "Fix the login redirect.", checks: checks
        )
    }

    @Test func theReviewerReadsChangesNothingAndReportsToTheAuthor() {
        let prompt = TaskReview.prompt(task: record(), author: "3f9a2c17be04")
        #expect(prompt.hasPrefix("You are the reviewer of the task “Fix login”, not its author: another agent wrote this change (thread 3f9a2c17be04)."))
        #expect(prompt.contains("`git diff @{upstream}...HEAD`"))
        #expect(prompt.contains("Change nothing: no edit, no commit, no push."))
        #expect(prompt.contains("Skip style"))
        #expect(prompt.contains("`Important`") && prompt.contains("`Nit`"))
        #expect(prompt.contains("A finding neither approves nor blocks the change"))
        #expect(prompt.contains("`scope thread send 3f9a2c17be04 \"<findings>\"`"))
        // No check to run: the reviewer says what would prove the work instead.
        #expect(prompt.contains("The task names no check: say what would prove it."))
        #expect(!prompt.contains("scope task verify"))
        #expect(!prompt.contains("Look first at"))
    }

    @Test func checksAFocusAndAMissingAuthorChangeTheBrief() {
        var checks: [TaskCheck] = []
        _ = try? TaskChecks.add("pnpm test auth", to: &checks)
        let prompt = TaskReview.prompt(task: record(checks: checks), author: nil, focus: "  the token refresh  ")
        #expect(prompt.contains("the brief and *Done when* in your context file"))
        #expect(prompt.contains("Run `scope task verify` and read the verdict"))
        // Nobody to send to: the findings are the answer.
        #expect(!prompt.contains("scope thread send"))
        #expect(!prompt.contains("(thread"))
        #expect(prompt.contains("end with the list of findings as your answer"))
        #expect(prompt.hasSuffix("Look first at: the token refresh"))
        #expect(!TaskReview.prompt(task: record(), author: nil, focus: "  ").contains("Look first at"))
    }

    @Test func theTasksOwnAgentIsToldToAskForOne() {
        let guidance = TaskStage.guidance(task: record()).joined(separator: "\n")
        #expect(guidance.contains("`scope task review`"))
    }

    @Test func theCommandLineAndTheToolOpenAReviewerThread() throws {
        func call(_ arguments: [String]) throws -> ControlCall {
            guard case .call(let call, _) = try ScopeCLI.parse(arguments) else { throw ScopeCLI.UsageError(message: "not a call", usage: "") }
            return call
        }
        #expect(try call(["task", "review"]) == .threadNew(ThreadNewParams(review: true)))
        #expect(try call(["task", "review", "fix-login", "--model", "claude-opus-5-5", "--focus", "the redirect"])
            == .threadNew(ThreadNewParams(task: "fix-login", prompt: "the redirect", model: "claude-opus-5-5", review: true)))
        #expect(throws: ScopeCLI.UsageError.self) { try ScopeCLI.parse(["task", "review", "a", "b"]) }

        func tool(_ json: String) -> Result<ControlCall, ControlError> {
            MCPBridge.call(tool: "scope_task_review", arguments: Data(json.utf8))
        }
        #expect(try tool("{}").get() == .threadNew(ThreadNewParams(review: true)))
        #expect(try tool(#"{"slug":"fix-login","focus":"the redirect","driver":"codex"}"#).get()
            == .threadNew(ThreadNewParams(driver: "codex", task: "fix-login", prompt: "the redirect", review: true)))
        #expect(MCPBridge.tools.contains { $0.name == "scope_task_review" && !$0.readOnly })
        // It is a thread like any other for the budget and the approvals.
        #expect(AutomationPolicy.cost(of: .threadNew(ThreadNewParams(review: true))).threads == 1)
    }

    @Test func anOrdinaryThreadSaysNothingOfReviewAndOlderRequestsStillDecode() throws {
        let plain = try JSONEncoder().encode(ThreadNewParams(task: "fix-login"))
        #expect(!String(decoding: plain, as: UTF8.self).contains("review"))
        let old = try JSONDecoder().decode(ThreadNewParams.self, from: Data(#"{"task":"fix-login"}"#.utf8))
        #expect(old.review == nil)
        let asked = try JSONDecoder().decode(ThreadNewParams.self, from: try JSONEncoder().encode(ThreadNewParams(review: true)))
        #expect(asked.review == true)
    }
}
