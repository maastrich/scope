import Foundation
import Testing
@testable import ScopeControl
@testable import ScopeCore
@testable import ScopeDrivers

/// A task whose agent plans first: how a profile says its driver starts in plan mode, when a launch uses it, and
/// what the record, the CLI and the MCP carry of the request.
@Suite struct PlanFirstTests {
    private let shell = ResolvedShellEnvironment(shell: "/bin/zsh", variables: ["PATH": "/usr/bin:/bin"], source: .login)
    private let scope = TerminalEnvironment.ScopeVariables(thread: "3f9a2c17be04", scope: "acme", scopeRoot: "/tmp", sock: "/tmp/s", home: "/tmp")

    private func arguments(_ profile: DriverProfile, mode: LaunchMode = .launch, planFirst: Bool, model: String? = nil) throws -> [String] {
        let values = PlaceholderValues(threadID: "3f9a2c17be04", resumeID: "sess-1", cwd: "/tmp", scope: "/tmp", home: "/tmp",
                                       prompt: "Add login", model: model)
        return try LaunchPlanner.plan(profile: profile, mode: mode, values: values, shellEnvironment: shell, scopeVariables: scope,
                                      appVersion: "0.1.0", adapterArguments: ["--settings", "s.json"], planFirst: planFirst).arguments
    }

    @Test func thePlanArgvStandsInForTheProfilesOwnOnAFreshLaunchOnly() throws {
        // `--skip` would contradict the plan mode: the plan argv replaces the arguments, it is not added to them.
        let profile = DriverProfile(id: "x", name: "X", command: "/bin/echo", args: ["--skip"],
                                    resume: ["/bin/echo", "--resume", "{resume_id}", "--skip"], prompt: ["{prompt}"],
                                    modelArgs: ["--model", "{model}"], planFirst: ["/bin/echo", "--mode", "plan"])
        #expect(throws: Never.self) { try profile.validate() }
        #expect(profile.acceptsPlanFirst)
        #expect(try arguments(profile, planFirst: false) == ["--skip", "Add login", "--settings", "s.json"])
        #expect(try arguments(profile, planFirst: true) == ["--mode", "plan", "Add login", "--settings", "s.json"])
        #expect(try arguments(profile, planFirst: true, model: "m1") == ["--mode", "plan", "--model", "m1", "Add login", "--settings", "s.json"])
        // A resumed session keeps the mode it reached.
        #expect(try arguments(profile, mode: .resume, planFirst: true) == ["--resume", "sess-1", "--skip", "--settings", "s.json"])
    }

    @Test func aDriverWithoutAPlanModeLaunchesAsUsual() throws {
        let profile = DriverProfile(id: "x", name: "X", command: "/bin/echo", args: ["--verbose"], planFirst: [])
        #expect(!profile.acceptsPlanFirst)
        #expect(try arguments(profile, planFirst: true) == ["--verbose", "--settings", "s.json"])
        #expect(throws: DriverProfileError.badPlaceholder("nope", in: "planFirst")) {
            try DriverProfile(id: "x", name: "X", command: "x", planFirst: ["x", "{nope}"]).validate()
        }
    }

    @Test func theBundledClaudeProfilesPlanFirstAndTheOthersDoNot() throws {
        let profiles = try DriverRegistry.bundledProfiles()
        func profile(_ id: String) throws -> DriverProfile { try #require(profiles.first { $0.id == id }) }
        #expect(try profile("claude-code").planFirst == ["claude", "--permission-mode", "plan"])
        // Bypass stays on offer once the plan is approved, without deciding the mode the session starts in:
        // `--dangerously-skip-permissions` would win over `--permission-mode plan`.
        let bypass = try profile("claude-code-bypass").planFirst ?? []
        #expect(bypass == ["claude", "--allow-dangerously-skip-permissions", "--permission-mode", "plan"])
        #expect(!bypass.contains("--dangerously-skip-permissions"))
        for id in ["shell", "codex", "cursor"] { #expect(try !profile(id).acceptsPlanFirst) }
    }

    @Test func theRecordKeepsTheRequestAndOlderRecordsHaveNone() throws {
        func record(planFirst: Bool) -> ThreadRecord {
            ThreadRecord(scopeID: ScopeID(rawValue: "s1"), scopeRoot: "/tmp", driverID: "claude-code", title: "t", cwd: "/tmp",
                         cwdKind: .scopeRoot, planFirst: planFirst)
        }
        let asked = try JSONEncoder().encode(record(planFirst: true))
        #expect(try JSONDecoder().decode(ThreadRecord.self, from: asked).planFirst == true)
        // Not written when nobody asked: an older build reads the record untouched.
        let plain = try JSONEncoder().encode(record(planFirst: false))
        #expect(!String(decoding: plain, as: UTF8.self).contains("planFirst"))
        #expect(try JSONDecoder().decode(ThreadRecord.self, from: plain).planFirst == nil)
    }

    @Test func theCommandLineAndTheToolAskForIt() throws {
        func call(_ arguments: [String]) throws -> ControlCall {
            guard case .call(let call, _) = try ScopeCLI.parse(arguments) else { throw ScopeCLI.UsageError(message: "not a call", usage: "") }
            return call
        }
        #expect(try call(["task", "new", "fix login", "--plan"]) == .taskNew(TaskNewParams(prompt: "fix login", plan: true)))
        #expect(try call(["task", "new", "fix login"]) == .taskNew(TaskNewParams(prompt: "fix login")))
        #expect(try MCPBridge.call(tool: "scope_task_new", arguments: Data(#"{"prompt":"fix login","plan":true}"#.utf8)).get()
            == .taskNew(TaskNewParams(prompt: "fix login", plan: true)))
        // A `scope` binary older than the field never sends it.
        let old = try JSONDecoder().decode(TaskNewParams.self, from: Data(#"{"prompt":"fix login"}"#.utf8))
        #expect(!old.plan)
    }
}
