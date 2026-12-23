import Foundation
import ScopeCore
import ScopeDrivers
import ScopeTasks

/// Turns a `(ThreadRecord, DriverProfile, mode)` into a `LaunchPlan`: waits for the login-shell
/// environment (cached after the first probe), prepares the profile's event adapter (the Claude Code
/// hooks settings file, see `ClaudeHooksAdapter`), then lets `LaunchPlanner` expand placeholders, resolve
/// the executable, verify the cwd and build the child environment.
@MainActor
struct ThreadLauncher {
    let env: AppEnvironment

    /// `Scope.app/Contents/Helpers/scope-hook`, or `scope-hook` from the login-shell PATH.
    func scopeHookPath(searchPATH: String) -> String {
        ScopeHookLocator.locate(bundleURL: Bundle.main.bundleURL, searchPATH: searchPATH)
    }

    /// `Scope.app/Contents/Helpers`, put first on the thread's PATH so `scope` and `scope-hook` are there
    /// without the user installing anything.
    var helpersDirectory: String? {
        ScopeCLILocator.helpersDirectory(in: Bundle.main.bundleURL)
    }

    /// `initialPrompt` fills `{prompt}` so the profile's `prompt` argv is appended (fresh launch only).
    /// `claudeUsesTerminalPalette` is the preference: on, Claude Code gets the terminal's theme in its settings file.
    /// `readLimits` is the meter's: on, the same file relays Claude Code's status line so the limits reach the app.
    /// `sharedClaudeMemory` is the preference: on, a task's thread keeps its auto memory with its repository or scope
    /// (`ClaudeMemory`).
    func plan(record: ThreadRecord, profile: DriverProfile, scope: ScopeDeclaration, task: TaskRecord? = nil, mode: LaunchMode,
              initialPrompt: String? = nil, claudeUsesTerminalPalette: Bool = true,
              readLimits: Bool = true, sharedClaudeMemory: Bool = true) async throws(LaunchError) -> LaunchPlan {
        let shell = await env.shell.environment()
        let memory = sharedClaudeMemory ? task.flatMap { Self.memorySettings(cwd: record.cwd, task: $0, environment: shell.variables) } : nil
        let scopeHook = scopeHookPath(searchPATH: shell.path)
        let theme: TerminalTheme = TerminalAppearance.palette().isDark ? .dark : .light
        let adapterArguments = try AdapterInstaller.prepare(
            profile: profile, threadID: record.id, home: env.home, scopeHookPath: scopeHook,
            theme: claudeUsesTerminalPalette ? theme : nil, statusline: readLimits, memory: memory)
        let values = PlaceholderValues(
            threadID: record.id.rawValue,
            resumeID: record.resumeID,
            cwd: record.cwd,
            scope: scope.path,
            task: task?.root,
            home: env.home.path,
            prompt: initialPrompt,
            scopeHook: scopeHook,
            theme: theme,
            model: record.model
        )
        let variables = TerminalEnvironment.ScopeVariables(
            thread: record.id.rawValue,
            scope: scope.slug,
            scopeRoot: scope.path,
            task: task?.slug,   // SCOPE_TASK = slug (spec §4.3); SCOPE_TASK_ROOT is merged below
            sock: env.socketPath,
            home: env.home.path
        )
        var plan = try LaunchPlanner.plan(
            profile: profile,
            mode: mode,
            values: values,
            shellEnvironment: shell,
            scopeVariables: variables,
            appVersion: env.appVersion,
            adapterArguments: adapterArguments,
            additionalDirectories: task?.additionalDirectories(forCwd: record.cwd) ?? [],
            planFirst: record.planFirst == true,
            helpers: helpersDirectory
        )
        if let task {
            plan.environment.merge(env.tasks.taskEnvironment(for: task)) { $1 }
            // A missing guardrail must not cost the user their thread: launch without it and say so in the log.
            do {
                let hooks = try SandboxGitHooks.install(home: env.home)
                plan.environment = SandboxGitHooks.environment(adding: hooks.path, to: plan.environment)
            } catch {
                Log.threads.error("could not install the sandbox git hooks: \(String(describing: error), privacy: .public)")
            }
        }
        return plan
    }

    /// Where a thread of `task` started at `cwd` keeps its auto memory, and what else it may read; `nil` when the
    /// user's own Claude Code settings already decide (`ClaudeMemory.Locator.resolve`).
    nonisolated static func memorySettings(cwd: String, task: TaskRecord, environment: [String: String]) -> ThreadMemorySettings? {
        guard let locator = ClaudeMemory.Locator.resolve(environment: environment, userHome: NSHomeDirectory()) else { return nil }
        let own = ClaudeMemory.placement(cwd: cwd, task: task, locator: locator)
        return ClaudeMemory.settings(own: own, companions: ClaudeMemory.companions(of: own, task: task, locator: locator))
    }
}
