import Foundation
import Synchronization
import ScopeCore
import ScopeGit

/// Creates, extends, archives and closes tasks (spec §4.3): one worktree per repo on the task
/// branch (see `TaskProposer`), the task root under `<home>/sandboxes/<scope-slug>/<task-slug>/`, `AGENTS.md`
/// and `<slug>.code-workspace` projected into it, the record in `<home>/tasks/<id>.json`.
///
/// Repo paths are relative to the scope root (`"api"`, `"group/web"`); `"."` means the scope
/// folder itself is the repo (repo scope, spec §2), in which case the task root *is* the sandbox.
public actor TaskManager {
    public nonisolated let home: URL
    private let registry: GitClientRegistry
    private let store: TaskRecordStore
    /// The checkpoints of every task (`TaskCheckpoints`): taken by the app at each turn's end, pruned here at archive.
    public nonisolated let checkpoints: TaskCheckpoints
    private let ports: Range<Int>
    /// Stops the processes left under a task's folders (`ProcessSweep.stop`); a stub in tests that must not kill.
    private let sweep: @Sendable ([URL]) async -> ProcessSweep.Result
    /// Stops the processes the garbage collection found.
    private let sweepProcesses: @Sendable ([ProcessSweep.Match]) async -> ProcessSweep.Result
    private var records: [TaskID: TaskRecord] = [:]
    /// The dismantle running for a task, so a second request joins it instead of racing it (`dismantle`).
    /// A garbage collection is running; another one is skipped rather than queued.
    private var collecting = false
    /// Record files `loadAll` could not read; the garbage collection removes no folder while there are any.
    private var loadProblems = 0
    /// Restores under way (`reopen`).
    private var reopening: [TaskID: Task<TaskRecord, any Error>] = [:]
    private var dismantling: [TaskID: (token: UUID, mode: DismantleMode, run: Task<DismantleOutcome, any Error>)] = [:]
    /// Where Claude Code keeps the task threads' auto memory, for the context file's `## Memory` section; `nil` leaves
    /// the section out (memory sharing off, or the user chose a folder of their own).
    private var claudeMemory: ClaudeMemory.Locator?
    /// Read by the app after a create / addRepo / regenerate so the user hears about it once.

    /// - Parameter ports: where `SCOPE_PORT` blocks come from (`PortAllocator.range(debugBuild:)` in the app).
    public init(home: URL, registry: GitClientRegistry, store: TaskRecordStore,
                ports: Range<Int> = PortAllocator.range,
                sweep: @escaping @Sendable ([URL]) async -> ProcessSweep.Result = { await ProcessSweep.stop(under: $0) },
                sweepProcesses: @escaping @Sendable ([ProcessSweep.Match]) async -> ProcessSweep.Result = { await ProcessSweep.stop($0) }) {
        self.ports = ports
        self.sweep = sweep
        self.sweepProcesses = sweepProcesses
        self.home = home
        self.registry = registry
        self.store = store
        self.checkpoints = TaskCheckpoints(home: home, registry: registry)
    }

    /// Sets `claudeMemory`; context files written from now on follow it.
    public func setClaudeMemory(_ locator: ClaudeMemory.Locator?) {
        claudeMemory = locator
    }

    // MARK: - Records

    /// Loads every record from disk into the manager. Call once at startup.
    ///
    /// A setup still marked running was cut short by a quit and is reported as failed; a setup log holding a
    /// credential is masked; a live task written before ports were handed out gets its block now. All are saved
    /// at once so the answer never changes.
    public func loadAll() async -> [StoreProblem] {
        let loaded = await store.loadAll()
        loadProblems = loaded.problems.count
        records = Dictionary(uniqueKeysWithValues: loaded.records.map { ($0.id, $0) })
        for original in allTasks {
            var record = original
            if let setup = record.setup { record.setup = setup.normalizedAfterRestart }
            if record.portBase == nil, !record.isArchived { record.portBase = allocatePort(excluding: record.id) }
            guard record != original else { continue }
            records[record.id] = record
            try? await persist(record)
        }
        return loaded.problems
    }

    /// Takes in the records somebody changed on disk behind the app (`TaskRecordStore.reloadExternalChanges`):
    /// a topic renamed in an editor, a field fixed by hand, a file removed. The disk wins — every change the app
    /// makes is written before it lands in memory (`mutate`, `save`), so nothing in memory is newer than the
    /// file except a `mutate` in flight, which notices and applies itself again on top of what came in. A task
    /// being dismantled keeps writing its own record as it goes: a hand edit landing meanwhile is overwritten by
    /// the next step, which is the rule for that one case.
    ///
    /// Nothing here writes: no normalisation, no port allocation, no quarantine. The records are taken as they are.
    public func reloadExternalChanges() async -> ExternalReload<TaskRecord, TaskID> {
        let reload = await store.reloadExternalChanges()
        for record in reload.changed { records[record.id] = record }
        for id in reload.removed { records[id] = nil }
        if !reload.isEmpty {
            Log.tasks.info("task records changed on disk: \(reload.changed.count) reloaded, \(reload.removed.count) removed")
        }
        return reload
    }

    /// A free block for a new live task: archived tasks give theirs back.
    private func allocatePort(excluding id: TaskID? = nil) -> Int? {
        PortAllocator.allocate(taken: records.values.filter { !$0.isArchived && $0.id != id }.compactMap(\.portBase),
                               in: ports)
    }

    /// Every known task, oldest first.
    public var allTasks: [TaskRecord] {
        records.values.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
    }

    public func tasks(in scope: ScopeID) -> [TaskRecord] {
        allTasks.filter { $0.scopeID == scope }
    }

    public func task(_ id: TaskID) -> TaskRecord? { records[id] }

    /// `sandboxes/<scope-slug>/`
    public nonisolated func scopeSandboxesURL(scopeSlug: String) -> URL {
        ScopeHome.sandboxesURL(home: home).appending(path: scopeSlug, directoryHint: .isDirectory)
    }

    /// See `TaskRecord.threadCwd`.
    public nonisolated func threadCwd(for task: TaskRecord) -> URL { task.threadCwd }

    /// See `TaskRecord.environment` (`SCOPE_TASK`, `SCOPE_TASK_ROOT`).
    public nonisolated func taskEnvironment(for task: TaskRecord) -> [String: String] { task.environment }

    // MARK: - Create / extend

    /// Creates a task: unique slug in the scope, the given branch, one worktree per repo from
    /// `origin/<default>` (after `fetch`; local `<default>` when there is no origin), the projection
    /// files, and the record. The branch name is the caller's (a `TaskProposal`): no prefix is added.
    ///
    /// - Parameters:
    ///   - name: display name (the proposal title).
    ///   - branch: the branch to create in every sandbox; must be a valid ref name.
    ///   - slug: worktree folder name; derived from `name` when nil. `-2`, `-3`… on collision.
    ///   - initialPrompt: the request the task was created from, stored on the record and shown in `AGENTS.md`.
    ///   - scope: the declaring scope.
    ///   - repos: relative paths of the repos to sandbox (`["."]` for a repo scope).
    ///   - startPoint: what the sandboxes are based on; `.existingBranch` and `.pullRequest` continue work
    ///     that already exists, in which case `branch` must be the branch they name.
    ///   - pullRequest: the pull request to bind the record to (set together with `.pullRequest`).
    ///   - scopeRepos: relative paths of *all* repos of the scope, for the "other repos" section of `AGENTS.md`.
    /// - Throws: `TaskError`. Worktrees and branches created before a failure are removed again.
    public func create(
        name: String, branch: String, slug requestedSlug: String? = nil, initialPrompt: String? = nil,
        in scope: ScopeDeclaration, repos: [String], startPoint: TaskStartPoint = .defaultBranch,
        pullRequest: LinkedPullRequest? = nil, scopeRepos: [String] = [], repoSummaries: [RepoContextSummary] = [],
        contextFiles: [String] = [], createdBy: String? = nil, topic: String? = nil, parentTask: TaskID? = nil,
        origin: ThreadOrigin? = nil, deliverable: String? = nil, issue: LinkedIssue? = nil,
        attempt: TaskAttempt? = nil, mission: Bool = false, checks: [String] = []
    ) async throws -> TaskRecord {
        let requested = repos.map(TaskRepo.normalize)
        guard !requested.isEmpty else { throw TaskError.invalidRepoSelection("a task needs at least one repository") }
        if requested.contains("."), requested.count > 1 {
            throw TaskError.invalidRepoSelection("a repo scope task holds the scope itself only")
        }
        // One branch, one head: a pull request lives in exactly one repository.
        if startPoint.pullRequest != nil, requested.count > 1 {
            throw TaskError.invalidRepoSelection("a task on a pull request sandboxes its repository only")
        }
        guard Set(requested).count == requested.count else { throw TaskError.invalidRepoSelection("duplicate repositories") }

        // The start point dictates the branch when it continues existing work: the branch is not a name to
        // choose, it is the one already carrying the commits.
        let branch = (startPoint.requiredBranch ?? branch).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !branch.isEmpty, !TaskBranch.isReserved(branch) else { throw TaskError.invalidBranch(branch) }
        let slugSource = requestedSlug?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let slug = uniqueSlug(for: slugSource.isEmpty ? name : slugSource, in: scope)
        let root = scopeSandboxesURL(scopeSlug: scope.slug).appending(path: slug, directoryHint: .isDirectory)
        let prompt = initialPrompt?.trimmingCharacters(in: .whitespacesAndNewlines)

        var record = TaskRecord(
            scopeID: scope.id, scopeRoot: scope.path, scopeSlug: scope.slug, scopeName: scope.name,
            name: name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? slug : name,
            slug: slug, branch: branch, root: root.filesystemPath, createdAt: TaskRecord.roundedToMilliseconds(.now),
            pullRequests: pullRequest.map { link in var link = link; if link.repo == nil { link.repo = requested.first }; return [link] } ?? [],
            prompt: (prompt?.isEmpty ?? true) ? nil : prompt, createdBy: createdBy,
            portBase: allocatePort(), topic: topic, parentTask: parentTask, origin: origin,
            deliverable: deliverable?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty, issue: issue,
            attempt: attempt, mission: mission ? Mission() : nil
        )
        for command in checks { _ = TaskChecks.add(command, to: &record.checks) }

        var created: [(TaskRepo, branchWasNew: Bool)] = []
        do {
            for path in requested {
                var (repo, isNew) = try await makeSandbox(repoRelativePath: path, task: record, startPoint: startPoint)
                repo.branchCreated = isNew
                created.append((repo, isNew))
                record.repos.append(repo)
            }
            try await writeProjection(record, scopeContext: scope.context, scopeRepos: scopeRepos, repoSummaries: repoSummaries, contextFiles: contextFiles)
            try await persist(record)
        } catch {
            await rollback(created, task: record)
            throw error
        }
        records[record.id] = record
        return record
    }

    /// Creates a task for an open pull request of `repo`: name `#<n> <title>`, slug `pr-<n>-<slug>`, and one
    /// sandbox on the PR's head.
    ///
    /// - Same-repository PR: the branch is `pr.headRefName`, started from `origin/<headRefName>` (fetched
    ///   first); a local branch of that name is reused as is.
    /// - Cross-repository PR (fork): `pull/<n>/head` is fetched into `refs/remotes/origin/pr/<n>` and the
    ///   local branch is `pr/<n>`. Pushing back goes to the fork, which needs its own remote — out of scope here.
    public func createForPullRequest(
        _ pr: PullRequest, in scope: ScopeDeclaration, repo: String, initialPrompt: String? = nil,
        scopeRepos: [String] = [], repoSummaries: [RepoContextSummary] = [], contextFiles: [String] = []
    ) async throws -> TaskRecord {
        let path = TaskRepo.normalize(repo)
        let name = TaskManager.taskName(forPullRequest: pr)
        let slug = uniqueSlug(for: TaskManager.taskSlug(forPullRequest: pr), in: scope)
        let branch = pr.isCrossRepository ? "pr/\(pr.number)" : pr.headRefName
        let root = scopeSandboxesURL(scopeSlug: scope.slug).appending(path: slug, directoryHint: .isDirectory)
        var record = TaskRecord(
            scopeID: scope.id, scopeRoot: scope.path, scopeSlug: scope.slug, scopeName: scope.name,
            name: name, slug: slug, branch: branch, root: root.filesystemPath,
            createdAt: TaskRecord.roundedToMilliseconds(.now),
            pullRequests: [LinkedPullRequest(pr, repo: path)],
            prompt: initialPrompt?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
            portBase: allocatePort()
        )
        var created: [(TaskRepo, branchWasNew: Bool)] = []
        do {
            var (sandbox, isNew) = try await makeSandbox(repoRelativePath: path, task: record, startPoint: .pullRequest(pr))
            sandbox.branchCreated = isNew
            created.append((sandbox, isNew))
            record.repos.append(sandbox)
            try await writeProjection(record, scopeContext: scope.context, scopeRepos: scopeRepos, repoSummaries: repoSummaries, contextFiles: contextFiles)
            try await persist(record)
        } catch {
            await rollback(created, task: record)
            throw error
        }
        records[record.id] = record
        return record
    }

    /// `#<n> <title>` — the display name both pull-request paths give a task.
    public static func taskName(forPullRequest pr: PullRequest) -> String { "#\(pr.number) \(pr.title)" }

    /// `pr-<n>-<title slug>` — the sandbox folder both pull-request paths give a task.
    public static func taskSlug(forPullRequest pr: PullRequest) -> String {
        "pr-\(pr.number)-\(TaskBranch.slug(for: pr.title))"
    }

    /// The task bound to pull request `number` in `scope` (archived tasks included), if any; in `repo` when given,
    /// since numbers repeat across repositories.
    public func task(forPullRequest number: Int, repo: String? = nil, in scope: ScopeID) -> TaskRecord? {
        tasks(in: scope).first { task in
            task.pullRequests.contains { $0.number == number && (repo == nil || $0.repo == nil || $0.repo == repo.map(TaskRepo.normalize)) }
        }
    }

    /// Binds a pull request to an existing task (after "Create PR" on its branch, or a refresh that found one on a
    /// branch of a sandbox). A link with the same URL is replaced, so a refresh updates in place; the rest keep
    /// their order (`PullRequestSet.ordered`).
    @discardableResult
    public func linkPullRequest(_ link: LinkedPullRequest, to id: TaskID, explicit: Bool = false) async throws -> TaskRecord {
        try await linkPullRequests([link], to: id, explicit: explicit)
    }

    /// `linkPullRequest` for several at once: one write.
    @discardableResult
    ///
    /// A pull request the user forgot (`forgetPullRequest`, a sweep) is dropped from a discovery's `links`, read on the
    /// record as it is when the write lands: a refresh that started before the forget never brings it back. An
    /// `explicit` link — the user created or picked it — takes it off the ignore list instead.
    public func linkPullRequests(_ links: [LinkedPullRequest], to id: TaskID, explicit: Bool = false) async throws -> TaskRecord {
        guard let record = records[id] else { throw TaskError.persistence("unknown task \(id)") }
        let wanted = explicit ? links : record.discovered(links)
        let merged = PullRequestSet.merging(record.pullRequests, with: wanted)
        guard merged != record.pullRequests || (explicit && links.contains { record.ignores($0.url) }) else { return record }
        return try await mutate(id) { current in
            if explicit { current.ignoredPullRequests.removeAll { url in links.contains { $0.url == url } } }
            let wanted = explicit ? links : current.discovered(links)
            current.pullRequests = PullRequestSet.ordered(PullRequestSet.merging(current.pullRequests, with: wanted),
                                                          repoOrder: current.repos.map(\.repoRelativePath))
        }
    }

    /// "Don't rebase automatically": the branch is held, or released, when main moves (`TaskRecord.holdBranch`).
    @discardableResult
    /// Replaces the milestones of a mission (`Mission`): the add, the done and the validation's verdict all land here.
    public func setMission(_ mission: Mission, for id: TaskID) async throws -> TaskRecord {
        try await mutate(id) { $0.mission = mission }
    }

    /// Changes the checks of a task (`TaskChecks`): one added, one removed, a verdict recorded. `change` works on the
    /// list as it is when the write lands, so a check added while another ran is kept.
    @discardableResult
    public func updateChecks(for id: TaskID, _ change: @Sendable (inout [TaskCheck]) -> Void) async throws -> TaskRecord {
        try await mutate(id) { change(&$0.checks) }
    }

    /// Applies `change` to the task's record and saves it. The write suspends this actor; a change that lands on the
    /// record meanwhile (a setup finishing, a milestone added) is kept, and `change` applied again on top of it, so
    /// neither write loses the other.
    private func mutate(_ id: TaskID, _ change: (inout TaskRecord) -> Void) async throws -> TaskRecord {
        guard var before = records[id] else { throw TaskError.persistence("unknown task \(id)") }
        for _ in 0..<4 {
            var record = before
            change(&record)
            try await persist(record)
            guard let fresh = records[id] else { throw TaskError.persistence("task \(id) went away while it was saved") }
            if fresh == before {
                records[id] = record
                return record
            }
            before = fresh
        }
        throw TaskError.persistence("task \(id) kept changing while it was saved")
    }

    public func setHoldBranch(_ hold: Bool, for id: TaskID) async throws -> TaskRecord {
        guard var record = records[id] else { throw TaskError.persistence("unknown task \(id)") }
        guard record.holdBranch != hold else { return record }
        record.holdBranch = hold
        try await save(record)
        return record
    }

    /// Rewrites the try sessions of a task (`TaskRecord.trying`): one begun, refreshed, marked as ending or ended.
    @discardableResult
    public func setTrying(_ sessions: [TrySession], for id: TaskID) async throws -> TaskRecord {
        guard var record = records[id] else { throw TaskError.persistence("unknown task \(id)") }
        guard sessions != record.trying else { return record }
        record.trying = sessions
        try await save(record)
        return record
    }

    /// Remembers the head of main Scope just acted on for the task, so the next refresh does not act again.
    @discardableResult
    public func noteFollowedMain(head: String?, for id: TaskID) async throws -> TaskRecord {
        guard var record = records[id] else { throw TaskError.persistence("unknown task \(id)") }
        guard record.followedMainHead != head else { return record }
        record.followedMainHead = head
        try await save(record)
        return record
    }

    /// Files the tasks `ids` under `topic` (`nil` takes them out of any). Unknown ids are skipped; the records
    /// that changed are returned.
    @discardableResult
    public func setTopic(_ topic: String?, source: TopicSource = .explicit, for ids: [TaskID]) async throws -> [TaskRecord] {
        let topic = TaskTopic.normalize(topic)
        var changed: [TaskRecord] = []
        for id in ids {
            guard var record = records[id], record.topic != topic || record.topicSource != source else { continue }
            record.topic = topic
            record.topicSource = source
            try await persist(record)
            records[id] = record
            changed.append(record)
        }
        return changed
    }

    /// *Keep this one*: the attempt takes the brief's name and branch back — `feat/x-a2` becomes `feat/x` in every
    /// sandbox (`git branch -m`, the worktree's HEAD follows) — and leaves its family. The record remembers the
    /// choice (`attemptsKept`); the siblings are the caller's to archive. Refused when the plain branch already
    /// exists in a repository: that is someone's work, not a name to take over.
    public func keepAttempt(_ id: TaskID, otherBranches: [String], now: Date = .now) async throws -> TaskRecord {
        guard var record = records[id] else { throw TaskError.persistence("unknown task \(id)") }
        guard let attempt = record.attempt else { throw TaskError.persistence("\(record.name) is not an attempt") }
        guard !record.isArchived else { throw TaskError.taskArchived }
        let target = attempt.baseBranch
        for repo in record.activeRepos where repo.branch != target {
            let client = await registry.client(for: repo.sandboxURL)
            do {
                try await client.moveBranch(from: repo.branch, to: target, in: repo.sandboxURL)
            } catch let error as GitError {
                throw TaskError.git(repo: repo.repoRelativePath, error)
            }
        }
        for index in record.repos.indices where record.repos[index].state == .active {
            record.repos[index].branch = target
        }
        record.branch = target
        record.name = attempt.baseName
        record.attempt = nil
        // The topic was the family's; alone under it, the kept task would read as a group of one.
        record.topic = nil
        record.topicSource = nil
        record.attemptsKept = TaskAttemptsKept(count: attempt.count, at: now, otherBranches: otherBranches)
        try await persist(record)
        records[id] = record
        return record
    }

    /// Adds a repo to a running task: creates the missing sandbox, regenerates the projection.
    public func addRepo(_ id: TaskID, repo: String, scopeContext: String? = nil, scopeRepos: [String] = [],
                        repoSummaries: [RepoContextSummary] = [], contextFiles: [String] = []) async throws -> TaskRecord {
        guard var record = records[id] else { throw TaskError.persistence("unknown task \(id)") }
        guard !record.isArchived else { throw TaskError.taskArchived }
        let path = TaskRepo.normalize(repo)
        if path == "." || record.isMonoRepo {
            throw TaskError.invalidRepoSelection("a repo scope task holds the scope itself only")
        }
        guard record.repo(at: path) == nil else { throw TaskError.repoAlreadyInTask(repo: path) }

        var (sandbox, isNew) = try await makeSandbox(repoRelativePath: path, task: record)
        // What a sweep takes away again: the repositories the task was created with stay.
        sandbox.addedAt = TaskRecord.roundedToMilliseconds(.now)
        record.repos.append(sandbox)
        do {
            try await writeProjection(record, scopeContext: scopeContext, scopeRepos: scopeRepos, repoSummaries: repoSummaries, contextFiles: contextFiles)
            try await persist(record)
        } catch {
            await rollback([(sandbox, isNew)], task: record)
            throw error
        }
        records[id] = record
        return record
    }

    /// Rewrites `AGENTS.md` and the `.code-workspace` (after a Graph refresh, or a repo list change).
    public func regenerateProjection(_ id: TaskID, scopeContext: String? = nil, scopeRepos: [String] = [],
                                     repoSummaries: [RepoContextSummary] = [], contextFiles: [String] = []) async throws {
        guard let record = records[id] else { throw TaskError.persistence("unknown task \(id)") }
        try await writeProjection(record, scopeContext: scopeContext, scopeRepos: scopeRepos, repoSummaries: repoSummaries, contextFiles: contextFiles)
    }

    // MARK: - Setup / teardown

    /// Prepares the sandboxes of a task (spec §4.3): copies the base checkouts' untracked files (`.env*`) into
    /// them, then runs each repository's setup command in its sandbox, one after the other. The state and the
    /// output land on the record, which is saved when the run starts and when it ends; `onChange` hears both.
    ///
    /// `runCommands: false` copies the files and marks the setup skipped. `only` limits the run to some
    /// repositories — a repository added to a running task. A failing command does not stop the others: the
    /// repositories are independent, and one log with every failure beats rerunning to find the next.
    @discardableResult
    public func runSetup(
        _ id: TaskID, commands: [String: SandboxCommands], runCommands: Bool, runner: any SandboxCommandRunner,
        only: [String]? = nil, timeout: Duration = .seconds(1800),
        onChange: @escaping @Sendable (TaskRecord) async -> Void = { _ in }
    ) async throws -> TaskRecord {
        guard var record = records[id] else { throw TaskError.persistence("unknown task \(id)") }
        guard !record.isArchived else { throw TaskError.taskArchived }
        // `only` names repositories (every worktree of each) or single sandboxes by key (`api@fix-login`).
        let wanted = only.map { Set($0.map(TaskRepo.normalize)) }
        let repos = record.activeSandboxes.filter { wanted?.contains($0.repoRelativePath) ?? true || wanted?.contains($0.sandboxKey) == true }
        let willRun = runCommands && repos.contains { commands[$0.repoRelativePath]?.setup != nil }
        let started = TaskSetupRecord(state: willRun ? .running : .skipped, startedAt: TaskRecord.roundedToMilliseconds(.now))
        record = try await mutate(id) { $0.setup = started }
        await onChange(record)

        var log = ""
        var ran = false
        var failed = false
        // How each repository's command ended, for `SetupMemory`: the last worktree of a repository has the last word.
        var ended: [(key: String, failure: SetupFailure?)] = []
        for repo in repos {
            let repoCommands = commands[repo.repoRelativePath] ?? SandboxCommands()
            let base = Self.baseURL(scopeRoot: record.scopeRoot, repoRelativePath: repo.repoRelativePath)
            let name = repo.isSecondary ? repo.sandboxLabel(scopeName: record.scopeName) : (repo.isScopeRoot ? record.scopeName : repo.repoRelativePath)
            var plan = SandboxFileCopy.plan(globs: repoCommands.copyFiles, base: base, sandbox: repo.sandboxURL)
            let resources = SandboxFileCopy.planResources(base: base, sandbox: repo.sandboxURL)
            plan.copies += resources.copies
            plan.refusals += resources.refusals
            let (copied, copyFailures) = SandboxFileCopy.apply(plan)
            for path in copied {
                log += "[\(name)] copied \(path) from the base checkout\n"
                // A file the repository does not ignore would otherwise be one `git add -A` away from a commit.
                if let client = try? await baseClient(for: repo.repoRelativePath, task: record),
                   let check = try? await client.run(["-C", repo.sandboxPath, "check-ignore", "-q", path],
                                                     timeout: .seconds(10), allowFailure: true),
                   !check.succeeded {
                    try? await excludeFromGit(path, in: repo, task: record)
                }
            }
            log += SetupLog.refusals(plan.refusals + copyFailures, repo: name)
            guard runCommands, let command = repoCommands.setup else { continue }
            // A command the repository's files rule out is reported rather than run: its failure would only say the
            // same thing later, buried in the tool's output, and mark the whole setup failed.
            if let problem = SetupCommandCheck.problem(command, in: repo.sandboxURL) {
                log += "[\(name)] skipped `\(command)`: \(problem). Fix the Setup field of the repository's graph card.\n"
                continue
            }
            ran = true
            let client = try? await baseClient(for: repo.repoRelativePath, task: record)
            let environment = SandboxEnvironment.variables(task: record, repo: repo, basePath: base.filesystemPath,
                                                           defaultBranch: await client?.defaultBranch())
            // The command is masked too: a token written into the Setup field is as secret as one it prints.
            log += "[\(name)] $ \(SetupLog.redact(command))\n"
            let outcome = await runner.run(command, in: repo.sandboxURL, environment: environment, timeout: timeout)
            // Masked before the log is cut, so a cut never leaves the second half of a secret unrecognisable.
            let output = SetupLog.redact(outcome.output)
            if !output.isEmpty { log += output.hasSuffix("\n") ? output : output + "\n" }
            log += "[\(name)] \(outcome.succeeded ? "done" : "failed: \(outcome.summary)")\n"
            failed = failed || !outcome.succeeded
            ended.append((SetupMemory.key(scopeRoot: record.scopeRoot, repo: repo.repoRelativePath),
                          outcome.succeeded ? nil : SetupFailure(repo: name, command: command, summary: outcome.summary, output: output)))
            log = SetupLog.bounded(log)
        }
        if !ended.isEmpty {
            let store = SetupMemoryStore(home: home)
            var memory = store.load()
            let before = memory
            for (key, failure) in ended { memory.record(failure, key: key, task: record.name) }
            if memory != before { store.save(memory) }
        }

        // The task may have been closed or archived while the commands ran.
        guard records[id] != nil else { throw TaskError.persistence("task \(id) went away during its setup") }
        let finished = TaskSetupRecord(
            state: !ran ? .skipped : (failed ? .failed : .succeeded), log: SetupLog.bounded(log),
            startedAt: record.setup?.startedAt, finishedAt: TaskRecord.roundedToMilliseconds(.now)
        )
        let current = try await mutate(id) { $0.setup = finished }
        await onChange(current)
        return current
    }

    /// What to say before a new task's setup runs in `repos` (`SetupMemory.reminders`).
    public func setupReminders(scopeRoot: String, repos: [String]) -> [SetupReminder] {
        SetupMemoryStore(home: home).load().reminders(scopeRoot: scopeRoot, repos: repos)
    }

    /// How the sandboxes of a task are torn down before they are removed.
    public struct Teardown: Sendable {
        public var commands: [String: SandboxCommands]
        public var runner: any SandboxCommandRunner
        public var timeout: Duration

        public init(commands: [String: SandboxCommands], runner: any SandboxCommandRunner, timeout: Duration = .seconds(600)) {
            self.commands = commands
            self.runner = runner
            self.timeout = timeout
        }
    }

    /// Runs the teardown command of every active sandbox that has one. A failure does not stop the dismantle:
    /// whatever the command was meant to stop is what the process sweep catches next. It comes back as a notice.
    private func runTeardown(_ record: TaskRecord, _ teardown: Teardown?) async -> [DismantleNotice] {
        guard let teardown else { return [] }
        var notices: [DismantleNotice] = []
        for repo in record.activeSandboxes where FileManager.default.fileExists(atPath: repo.sandboxPath) {
            guard let command = teardown.commands[repo.repoRelativePath]?.teardown else { continue }
            let base = Self.baseURL(scopeRoot: record.scopeRoot, repoRelativePath: repo.repoRelativePath)
            let client = try? await baseClient(for: repo.repoRelativePath, task: record)
            let environment = SandboxEnvironment.variables(task: record, repo: repo, basePath: base.filesystemPath,
                                                           defaultBranch: await client?.defaultBranch())
            let outcome = await teardown.runner.run(command, in: repo.sandboxURL, environment: environment, timeout: teardown.timeout)
            if !outcome.succeeded {
                notices.append(.teardownFailed(repo: repo.sandboxKey, summary: outcome.summary,
                                               log: SetupLog.bounded(SetupLog.redact("$ \(command)\n" + outcome.output))))
            }
        }
        return notices
    }

    // MARK: - Archive / close

    /// Removes every sandbox but keeps the branches; the record stays, marked archived. See `dismantle`.
    @discardableResult
    public func archive(_ id: TaskID, teardown: Teardown? = nil) async throws -> TaskRecord {
        guard let record = try await dismantle(id, .archive, teardown: teardown).record else {
            throw TaskError.persistence("unknown task \(id)")
        }
        return record
    }

    /// Removes every sandbox and the record; deletes the local branches when `deleteBranch`. See `dismantle`.
    public func close(_ id: TaskID, deleteBranch: Bool, teardown: Teardown? = nil) async throws {
        try await dismantle(id, .close(deleteBranch: deleteBranch), teardown: teardown)
    }

    /// The one path that takes a task apart — archive, close, a Retry and the GC all come through here.
    ///
    /// One run per task at a time: a second request for the same mode joins the running one (a double click, the
    /// CLI racing the UI), another mode waits for it and starts from what it left. Every step is persisted as it
    /// completes and the record carries `cleanup` until the end, so a run cut short resumes instead of finding
    /// half a task. Running it on a task that is already archived (or already gone, for a close) does nothing.
    ///
    /// Steps: `prepare` (the app hangs up the task's threads and cancels its setup), the teardown commands, the
    /// process sweep, the salvage of uncommitted changes, the worktrees, the task root, then the branches and the
    /// record for a close. Nothing asks and nothing refuses: what could be lost is saved under
    /// `refs/scope/salvage/` first (`DismantleNotice.changesSaved`, `.branchSaved`).
    @discardableResult
    ///
    /// `replies` are the last answers of the task's threads, read by the caller before `prepare` closes them: they
    /// are kept with the task's report file, if it wrote one, before any folder goes (`TaskDeliverable`).
    public func dismantle(_ id: TaskID, _ mode: DismantleMode, teardown: Teardown? = nil,
                          replies: [TaskDeliverable.Reply] = [],
                          prepare: (@Sendable () async -> Void)? = nil) async throws -> DismantleOutcome {
        while let running = dismantling[id] {
            if running.mode == mode { return try await running.run.value }
            _ = try? await running.run.value
        }
        let token = UUID()
        // The run clears its own entry before it completes, so a waiter never sees a finished run still listed.
        let run = Task {
            defer { finishDismantle(id, token: token) }
            return try await runDismantle(id, mode, teardown: teardown, replies: replies, prepare: prepare)
        }
        dismantling[id] = (token, mode, run)
        return try await run.value
    }

    private func finishDismantle(_ id: TaskID, token: UUID) {
        if dismantling[id]?.token == token { dismantling[id] = nil }
    }

    private func runDismantle(_ id: TaskID, _ mode: DismantleMode, teardown: Teardown?, replies: [TaskDeliverable.Reply],
                              prepare: (@Sendable () async -> Void)?) async throws -> DismantleOutcome {
        guard var record = records[id] else {
            if mode.isClose { return DismantleOutcome(record: nil) }
            throw TaskError.persistence("unknown task \(id)")
        }
        if mode == .archive, record.isArchived, record.cleanup == nil { return DismantleOutcome(record: record) }

        record.cleanup = PendingCleanup(mode: mode, since: record.cleanup?.since ?? TaskRecord.roundedToMilliseconds(.now))
        try await save(record)
        do {
            await prepare?()
            var notices = await runTeardown(record, teardown)
            // A repo scope task's secondary worktrees sit beside its root: swept by their own folder.
            let swept = await sweep([record.rootURL] + record.activeSandboxes.filter(\.isSecondary).map(\.sandboxURL))
            if !swept.survivors.isEmpty { notices.append(.processesSurvived(swept.survivors.map(\.description))) }
            // The processes are stopped, so the report is finished; the sandboxes are still there to read it from.
            TaskDeliverableStore.keep(TaskDeliverable(
                taskID: id.rawValue, savedAt: TaskRecord.roundedToMilliseconds(.now), replies: replies,
                files: TaskDeliverable.collectFiles(named: record.deliverableNames, in: record.deliverableFolders)
            ), home: home)
            for index in record.repos.indices {
                // The secondary worktrees first: a repo scope task's root is its primary sandbox, and the others
                // sit beside it. Each one saved and written down before its folder goes, so a failure in between
                // never loses it.
                for position in record.repos[index].worktrees.indices where record.repos[index].worktrees[position].state == .active {
                    let sandbox = record.repos[index].sandbox(record.repos[index].worktrees[position])
                    if let saved = try await salvage(sandbox, task: record) {
                        record.repos[index].worktrees[position].salvageRef = saved.ref
                        try await save(record)
                        notices.append(.changesSaved(repo: sandbox.sandboxKey, ref: saved.ref, skipped: saved.skipped))
                    }
                    try await removeSandbox(sandbox, task: record)
                    record.repos[index].worktrees[position].state = .archived
                    try await save(record)
                }
                guard record.repos[index].state == .active else { continue }
                if let saved = try await salvage(record.repos[index].primarySandbox, task: record) {
                    record.repos[index].salvageRef = saved.ref
                    try await save(record)
                    notices.append(.changesSaved(repo: record.repos[index].repoRelativePath, ref: saved.ref, skipped: saved.skipped))
                }
                try await removeSandbox(record.repos[index].primarySandbox, task: record)
                record.repos[index].state = .archived
                try await save(record)
            }
            // The refs live in the repository, so they outlive the sandboxes: a few stay with an archived record,
            // none with a closed one.
            if mode.isClose { await checkpoints.forget(record) } else { await checkpoints.prune(record, keep: TaskCheckpoints.keepArchived) }
            try removeRoot(record)
            emptyTrashInBackground()

            if case .close(let deleteBranch) = mode {
                if deleteBranch { notices += try await deleteBranches(record) }
                do { try await store.delete(id) } catch { throw TaskError.persistence(String(describing: error)) }
                records[id] = nil
                return DismantleOutcome(record: nil, notices: notices, stoppedProcesses: swept.stopped.map(\.description))
            }
            record.archivedAt = record.archivedAt ?? TaskRecord.roundedToMilliseconds(.now)
            record.cleanup = nil
            try await save(record)
            return DismantleOutcome(record: record, notices: notices, stoppedProcesses: swept.stopped.map(\.description))
        } catch {
            // Whatever was removed is already on the record; the failure goes on it too, for the next attempt.
            record.cleanup?.error = String(describing: error)
            try? await save(record)
            throw error
        }
    }

    /// Deletes the task branch in every repo. A branch git calls unmerged (a squash merge looks like that too)
    /// is deleted all the same once its last commit is kept under `refs/scope/salvage/`.
    private func deleteBranches(_ record: TaskRecord) async throws -> [DismantleNotice] {
        var notices: [DismantleNotice] = []
        // Every worktree's branch: the task's own, and the ones added beside it.
        for repo in record.sandboxes {
            let client = try await baseClient(for: repo.repoRelativePath, task: record)
            do {
                try await client.deleteBranch(name: repo.branch)
            } catch let error as GitError where error.message.contains("not fully merged") {
                // Two unmerged branches of one repository would otherwise write the same ref within a second.
                let ref = Self.salvageRef(for: record, kind: repo.isSecondary ? "branch-\(TaskBranch.slug(for: repo.branch))" : "branch")
                do {
                    try await client.run(["update-ref", ref, "refs/heads/\(repo.branch)"])
                    try await client.deleteBranch(name: repo.branch, force: true)
                } catch let error as GitError {
                    throw TaskError.git(repo: repo.repoRelativePath, error)
                }
                notices.append(.branchSaved(repo: repo.sandboxKey, branch: repo.branch, ref: ref))
            } catch let error as GitError where error.message.contains("not found") {
                continue
            } catch let error as GitError {
                throw TaskError.git(repo: repo.repoRelativePath, error)
            }
        }
        return notices
    }

    /// `refs/scope/salvage/<slug>-<id>/<kind>-<unix time>`: shared by every worktree of the repository, so it outlives the
    /// sandbox, and out of `git branch` and `git stash list`.
    /// The name carries its creation time (`changes-1760000000`): the commit's own date says nothing about when
    /// it was saved, an unmerged branch's tip can be months old.
    static func salvageRef(for record: TaskRecord, kind: String, at date: Date = .now) -> String {
        "\(salvageNamespace)/\(record.slug)-\(record.id.rawValue)/\(kind)-\(Int(date.timeIntervalSince1970))"
    }

    /// When a salvage ref was written, read back from its name.
    static func salvageDate(of ref: String) -> Date? {
        guard let stamp = ref.split(separator: "-").last, let seconds = TimeInterval(stamp) else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    static let salvageNamespace = "refs/scope/salvage"

    /// Commits the sandbox's tracked and untracked changes (ignored files excluded) through a private index — the
    /// sandbox's own index and the shared stash stay untouched — and points a salvage ref at the commit.
    /// `nil` when the sandbox is clean or already gone.
    private func salvage(_ repo: TaskRepo, task: TaskRecord) async throws -> (ref: String, skipped: [String])? {
        do {
            // Two worktrees of one repository saved within the same second would otherwise write the same ref.
            let kind = repo.isSecondary ? "changes-\(TaskBranch.slug(for: repo.branch))" : "changes"
            return try await salvage(sandbox: repo.sandboxURL, ref: Self.salvageRef(for: task, kind: kind),
                                     message: "Scope: uncommitted changes of \(task.name) (\(repo.sandboxKey)) when its sandbox was removed")
                .map { ($0.ref, $0.skipped) }
        } catch let error as GitError {
            throw TaskError.git(repo: repo.repoRelativePath, error)
        }
    }

    /// See `WorkingTreeSnapshot.fileLimit`.
    static let salvageFileLimit = WorkingTreeSnapshot.fileLimit

    private func salvage(sandbox: URL, ref: String, message: String) async throws -> (ref: String, skipped: [String])? {
        guard FileManager.default.fileExists(atPath: sandbox.path) else { return nil }
        let client = await registry.client(for: sandbox)
        guard try await client.hasUncommittedChanges(at: sandbox) else { return nil }
        let tree = try await WorkingTreeSnapshot.writeTree(of: sandbox, using: client)
        try await WorkingTreeSnapshot.commit(tree: tree.hash, message: message, ref: ref, in: sandbox, using: client)
        return (ref, tree.skipped)
    }

    /// The worktrees in a folder no record owns: the folder itself, or its direct subfolders (one per repository).
    private static func worktrees(in folder: URL) -> [URL] {
        let isWorktree = { (url: URL) in FileManager.default.fileExists(atPath: url.appending(path: ".git").path) }
        if isWorktree(folder) { return [folder] }
        return visibleFolders(in: folder).filter(isWorktree)
    }

    /// Brings an archived task back where it was: one worktree per repository on the branch it kept, and the
    /// changes saved when it was archived put back as uncommitted changes. The app rewrites the context files.
    @discardableResult
    /// Whether a restore of `id` is under way.
    public func isReopening(_ id: TaskID) -> Bool { reopening[id] != nil }

    /// One restore per task at a time: a second call while the first runs waits for it and gets its answer. Without
    /// this, every call of a burst passed the archived check while the first was still fetching (the actor lets them
    /// in at each `await`), then failed on the worktrees the others had made, and each failure's rollback removed
    /// the task folder under the one that had succeeded.
    public func reopen(_ id: TaskID) async throws -> TaskRecord {
        if let running = reopening[id] { return try await running.value }
        let run = Task { try await self.reopenOnce(id) }
        reopening[id] = run
        defer { reopening[id] = nil }
        return try await run.value
    }

    private func reopenOnce(_ id: TaskID) async throws -> TaskRecord {
        guard var record = records[id] else { throw TaskError.persistence("unknown task \(id)") }
        guard record.isArchived, record.cleanup == nil else { return record }
        // The folder is this restore's to remove on failure only if this restore made it.
        let rootExisted = FileManager.default.fileExists(atPath: record.rootURL.path(percentEncoded: false))
        var created: [(TaskRepo, branchWasNew: Bool)] = []
        do {
            for index in record.repos.indices {
                let repo = record.repos[index]
                let (sandbox, isNew) = try await makeSandbox(repoRelativePath: repo.repoRelativePath, task: record,
                                                             startPoint: .existingBranch(repo.branch))
                created.append((sandbox, isNew))
                try await restoreSalvage(repo.salvageRef, into: sandbox)
                record.repos[index].state = .active
                record.repos[index].sandboxPath = sandbox.sandboxPath
                record.repos[index].salvageRef = nil
                // The other branches of the repository come back beside it, each with its own saved changes.
                for position in record.repos[index].worktrees.indices {
                    let worktree = record.repos[index].worktrees[position]
                    let folder = URL(fileURLWithPath: worktree.sandboxPath, isDirectory: true)
                    let (extra, extraIsNew) = try await makeSandbox(repoRelativePath: repo.repoRelativePath, task: record,
                                                                    startPoint: .existingBranch(worktree.branch),
                                                                    branch: worktree.branch, sandbox: folder)
                    created.append((extra, extraIsNew))
                    try await restoreSalvage(worktree.salvageRef, into: extra)
                    record.repos[index].worktrees[position].state = .active
                    record.repos[index].worktrees[position].salvageRef = nil
                }
            }
        } catch {
            await rollback(created, task: record, removeRoot: !rootExisted)
            throw error
        }
        record.archivedAt = nil
        // Whoever brings a task with a pull request back wants it open: the merge may have happened while it was
        // archived, unseen, and the next refresh must not archive it again.
        if !record.pullRequests.isEmpty { record.keptOpenAfterMerge = true }
        record.portBase = allocatePort(excluding: id)
        try await save(record)
        return record
    }

    /// Puts the changes saved under `ref` back into `sandbox` as uncommitted changes; nothing without a ref.
    private func restoreSalvage(_ ref: String?, into sandbox: TaskRepo) async throws {
        guard let ref else { return }
        let client = await registry.client(for: sandbox.sandboxURL)
        do {
            try await client.run(["-C", sandbox.sandboxURL.filesystemPath, "restore", "--source=\(ref)", "--worktree", "--", "."],
                                 timeout: .seconds(600))
        } catch let error as GitError {
            throw TaskError.git(repo: sandbox.repoRelativePath, error)
        }
    }

    // MARK: - Garbage collection

    /// What Scope cleans on its own (launch, every 30 minutes, after each archive), confined to its own home:
    ///
    /// - processes of the current user whose working directory or `SCOPE_TASK_ROOT` lies under `sandboxes/` but in
    ///   no live task (archived, closed, unknown, or in the trash) — stopped like `dismantle` stops a task's;
    /// - folders under `sandboxes/<scope>/` no live task owns — moved to the trash, then the trash is emptied;
    /// - stale worktree records in every base checkout tasks used (and `extraBases`) — `git worktree prune`;
    /// - salvage refs older than `retention` that no record points to, and checkpoint refs as old of tasks no record names.
    ///
    /// A folder younger than `grace` is left alone, with whatever runs in it: a task being created has its folder
    /// before its record. Tasks whose archive or close never finished are listed, not resumed — the app resumes
    /// them, since only it can hang up their threads.
    public func collectGarbage(extraBases: [URL] = [], dryRun: Bool = false, now: Date = .now,
                               grace: TimeInterval = 600, retention: TimeInterval = 30 * 86_400) async -> GarbageReport {
        var report = GarbageReport()
        guard !collecting else {
            report.skipped = true
            return report
        }
        collecting = true
        defer { collecting = false }
        let fileManager = FileManager.default
        let sandboxes = ScopeHome.sandboxesURL(home: home)

        // Everything a task still owns or is about to own; the rest of `sandboxes/` is fair game. A repo scope
        // task's secondary worktrees sit beside its root, under the scope folder: owned folders of their own.
        var keep = records.values.filter { !$0.isArchived || $0.cleanup != nil || dismantling[$0.id] != nil }
            .flatMap { record in [record.rootURL] + record.sandboxes.filter(\.isSecondary).map(\.sandboxURL) }
        var orphans: [URL] = []
        // Compared resolved: a listing can spell the same folder differently than a record (`/var` → `/private/var`).
        let owned = Set(keep.map { $0.resolvingSymlinksInPath().path })
        for scopeFolder in Self.visibleFolders(in: sandboxes) {
            for folder in Self.visibleFolders(in: scopeFolder) where !owned.contains(folder.resolvingSymlinksInPath().path) {
                let created = (try? folder.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? now
                if now.timeIntervalSince(created) < grace { keep.append(folder) } else { orphans.append(folder) }
            }
        }

        let kept = keep.flatMap(ProcessSweep.spellings)
        let strays = ProcessSweep.processes(under: [sandboxes]).filter { match in
            ![match.directory, match.taskRoot].contains { $0.map { ProcessSweep.isInside($0, kept) } ?? false }
        }
        if dryRun {
            report.stoppedProcesses = strays.map(\.description)
        } else {
            let result = await sweepProcesses(strays)
            report.stoppedProcesses = result.stopped.map(\.description)
            report.survivors = result.survivors.map(\.description)
        }

        let trash = ScopeHome.trashURL(home: home)
        // A record that could not be read still owns its folder: nothing goes until the store reads cleanly.
        if loadProblems > 0 { orphans = [] }
        for folder in orphans {
            guard !dryRun else { report.removedFolders.append(folder.path); continue }
            // An orphan can still hold work (its record lost, a quit mid-create): saved like a task's before it goes.
            var saved = true
            for worktree in Self.worktrees(in: folder) {
                let ref = "\(Self.salvageNamespace)/orphan-\(folder.lastPathComponent)/changes-\(Int(now.timeIntervalSince1970))"
                do {
                    if let saved = try await salvage(sandbox: worktree, ref: ref,
                                                     message: "Scope: uncommitted changes of \(worktree.path), removed by the cleanup") {
                        let skipped = saved.skipped.isEmpty ? "" : " (too big to keep: \(saved.skipped.joined(separator: ", ")))"
                        report.savedChanges.append("\(worktree.lastPathComponent): \(saved.ref)\(skipped)")
                    }
                } catch {
                    Log.tasks.error("could not save \(worktree.path): \(String(describing: error)); keeping it")
                    report.keptFolders.append("\(folder.path): its uncommitted work could not be saved (\(error))")
                    saved = false
                }
            }
            guard saved else { continue }
            report.removedFolders.append(folder.path)
            try? fileManager.createDirectory(at: trash, withIntermediateDirectories: true)
            do {
                try fileManager.moveItem(at: folder, to: trash.appending(path: "\(UUID().uuidString)-\(folder.lastPathComponent)"))
            } catch {
                Log.tasks.error("could not move \(folder.path) to the trash: \(String(describing: error))")
            }
        }
        report.emptiedTrash = ((try? fileManager.contentsOfDirectory(atPath: trash.path)) ?? []).count
        if !dryRun { emptyTrashInBackground() }

        let referenced = Set(records.values.flatMap { record in
            record.repos.compactMap(\.salvageRef) + record.repos.flatMap { $0.worktrees.compactMap(\.salvageRef) }
                + (record.lastSweep?.sandboxes.map(\.ref) ?? [])
        })
        let knownTasks = Set(records.keys.map(\.rawValue))
        for base in baseCheckouts(extra: extraBases) {
            let client = await registry.client(for: base)
            let stale = await staleSandboxWorktrees(in: client)
            if !stale.isEmpty {
                report.prunedWorktrees.append("\(base.path): \(stale.count)")
                if !dryRun { for admin in stale { try? fileManager.removeItem(at: admin) } }
            }
            let refs = (try? await client.output(["for-each-ref", "--format=%(refname)", Self.salvageNamespace])) ?? ""
            for ref in refs.split(separator: "\n").map(String.init) where !referenced.contains(ref) {
                guard let date = Self.salvageDate(of: ref), now.timeIntervalSince(date) > retention else { continue }
                report.deletedRefs.append("\(base.lastPathComponent): \(ref)")
                if !dryRun { _ = try? await client.run(["update-ref", "-d", ref]) }
            }
            for ref in await TaskCheckpoints.orphanRefs(in: client, knownTasks: knownTasks, olderThan: retention, now: now) {
                report.deletedRefs.append("\(base.lastPathComponent): \(ref)")
                if !dryRun { _ = try? await client.run(["update-ref", "-d", ref]) }
            }
        }

        report.pendingTasks = records.values.filter { $0.cleanup != nil && dismantling[$0.id] == nil }.map(\.id).sorted()
        if dryRun {
            // What the live tasks weigh, biggest first: a preview is when one asks how much the sandboxes take.
            let live = records.values.filter { !$0.isArchived }
            report.sandboxSizes = live.map { SandboxSize.bytes(under: $0.rootURL) }
            var sizes: [String: Int64] = [:]
            for (record, bytes) in zip(live, report.sandboxSizes) { sizes["\(record.scopeSlug)/\(record.slug)", default: 0] += bytes }
            report.largestSandboxes = SandboxSize.largest(sizes, count: 3).map { "\($0.key): \(SandboxSize.text($0.bytes))" }
        }
        return report
    }

    /// The base checkout of every repository a record names, plus `extra`, once each and only when it exists.
    private func baseCheckouts(extra: [URL]) -> [URL] {
        let fromRecords = records.values.flatMap { record in
            record.repos.map { Self.baseURL(scopeRoot: record.scopeRoot, repoRelativePath: $0.repoRelativePath) }
        }
        var seen = Set<String>()
        return (fromRecords + extra).filter { url in
            let path = url.standardizedFileURL.path
            return seen.insert(path).inserted && RepoDiscovery.gitKind(at: url) != nil
        }.sorted { $0.path < $1.path }
    }

    private static func visibleFolders(in directory: URL) -> [URL] {
        let items = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []
        return items.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
    }

    // MARK: - Internals

    /// `<root>/<slug>` plus `-2`, `-3`… while a record of the scope or a folder under `sandboxes/<scope>/` uses it.
    private func uniqueSlug(for name: String, in scope: ScopeDeclaration) -> String {
        var taken = Set(tasks(in: scope.id).map(\.slug))
        if let folders = try? FileManager.default.contentsOfDirectory(atPath: scopeSandboxesURL(scopeSlug: scope.slug).path) {
            taken.formUnion(folders)
        }
        return SlugAllocator.unique(base: TaskBranch.slug(for: name), taken: taken)
    }

    static func baseURL(scopeRoot: String, repoRelativePath: String) -> URL {
        let root = URL(fileURLWithPath: scopeRoot, isDirectory: true)
        return repoRelativePath == "." ? root : root.appending(path: repoRelativePath, directoryHint: .isDirectory)
    }

    private func baseClient(for repoRelativePath: String, task: TaskRecord) async throws -> GitClient {
        let base = Self.baseURL(scopeRoot: task.scopeRoot, repoRelativePath: repoRelativePath)
        guard RepoDiscovery.gitKind(at: base) != nil else { throw TaskError.repoNotFound(repo: repoRelativePath) }
        return await registry.client(for: base)
    }

    /// Fetch, resolve the start point, add the worktree. Returns the repo entry and whether the branch was created.
    ///
    /// `startPoint` decides what the worktree is based on: a new branch off the repository's base
    /// (`.defaultBranch`), an existing branch, or a pull request's head (see `createForPullRequest`).
    ///
    /// `branch` and `sandbox` default to the task's branch and the primary sandbox folder; a secondary worktree
    /// (`addBranch`) names its own.
    private func makeSandbox(
        repoRelativePath path: String, task: TaskRecord, startPoint requested: TaskStartPoint = .defaultBranch,
        branch: String? = nil, sandbox: URL? = nil
    ) async throws -> (TaskRepo, Bool) {
        let client = try await baseClient(for: path, task: task)
        let branch = branch ?? task.branch
        let sandbox = sandbox ?? Self.primarySandboxURL(task: task, repoRelativePath: path)

        let hasOrigin = await client.hasRemote("origin")
        if hasOrigin {
            do { try await client.fetch(remote: "origin") } catch {
                // Continuing existing work needs origin's refs. A plain task falls back to the local ones.
                guard !requested.continuesExistingWork else {
                    if let error = error as? GitError { throw TaskError.git(repo: path, error) }
                    throw TaskError.persistence("fetch failed in \(path): \(String(describing: error))")
                }
                Log.tasks.warning("fetch failed in \(path): \(String(describing: error)); using the local origin/<default>")
            }
        }
        let startPoint: String
        switch requested {
        case .pullRequest(let pullRequest):
            let ref: String
            if pullRequest.isCrossRepository {
                ref = "origin/pr/\(pullRequest.number)"
                do {
                    try await client.fetch(remote: "origin", refspecs: ["+pull/\(pullRequest.number)/head:refs/remotes/\(ref)"])
                } catch let error as GitError {
                    throw TaskError.git(repo: path, error)
                }
            } else {
                ref = "origin/\(pullRequest.headRefName)"
            }
            guard await client.refExists(ref) else { throw TaskError.pullRequestHeadMissing(repo: path, ref: ref) }
            startPoint = ref
        case .existingBranch(let name):
            // The local branch wins (that is the work being continued); origin's copy is the fallback.
            if await client.branchExists(name) {
                startPoint = name
            } else if await client.refExists("origin/\(name)") {
                startPoint = "origin/\(name)"
            } else {
                throw TaskError.branchNotFound(repo: path, branch: name)
            }
        case .startRef(let ref):
            // A local branch first (the work being built on), then origin's copy, then anything git resolves.
            if await client.branchExists(ref) {
                startPoint = ref
            } else if await client.refExists("origin/\(ref)") {
                startPoint = "origin/\(ref)"
            } else if await client.refExists(ref) {
                startPoint = ref
            } else {
                throw TaskError.branchNotFound(repo: path, branch: ref)
            }
        case .defaultBranch:
            startPoint = try await defaultStartPoint(client, repo: path)
        }
        let branchWasNew = !(await client.branchExists(branch))
        if !branchWasNew, let checkout = await client.worktreePath(ofBranch: branch) {
            throw TaskError.branchAlreadyCheckedOut(repo: path, branch: branch, path: checkout)
        }

        do {
            try await client.createWorktree(at: sandbox, branch: branch, from: startPoint)
        } catch let error as GitError {
            throw TaskError.git(repo: path, error)
        } catch let error as WorktreeError {
            throw TaskError.worktree(repo: path, error)
        }
        let repo = TaskRepo(repoRelativePath: path, sandboxPath: sandbox.filesystemPath, branch: branch)
        return (repo, branchWasNew)
    }

    /// `<root>/<repo>`, or the root itself for a repo scope.
    static func primarySandboxURL(task: TaskRecord, repoRelativePath path: String) -> URL {
        path == "." ? task.rootURL : task.rootURL.appending(path: path, directoryHint: .isDirectory)
    }

    // MARK: - Several branches

    /// Adds a worktree on `branch` to a repository of a running task (spec §4.3, *Several branches in one task*):
    /// the branch is created from `startPoint` — the repository's base by default, an existing branch, a pull
    /// request's head — and checked out at `TaskRepo.secondarySandboxURL`, beside the primary sandbox. The
    /// projection is rewritten so the new worktree gets the task's context file too. `repo` may be omitted on a
    /// task of one repository.
    ///
    /// Refused when the branch is the task's own, already a worktree of the task, checked out somewhere else, or
    /// reserved. The branch and the folder are removed again when anything after them fails.
    public func addBranch(_ id: TaskID, branch requestedBranch: String, repo: String? = nil, startPoint: TaskStartPoint = .defaultBranch,
                          scopeContext: String? = nil, scopeRepos: [String] = [], repoSummaries: [RepoContextSummary] = [],
                          contextFiles: [String] = [], now: Date = .now) async throws -> TaskRecord {
        guard var record = records[id] else { throw TaskError.persistence("unknown task \(id)") }
        guard !record.isArchived else { throw TaskError.taskArchived }
        let path: String
        if let repo {
            path = TaskRepo.normalize(repo)
        } else if record.activeRepos.count == 1 {
            path = record.activeRepos[0].repoRelativePath
        } else {
            throw TaskError.invalidRepoSelection("the task holds \(record.activeRepos.count) repositories: say which one with --repo")
        }
        guard let index = record.repos.firstIndex(where: { $0.repoRelativePath == path && $0.state == .active }) else {
            throw TaskError.repoNotFound(repo: path)
        }
        let branch = (startPoint.requiredBranch ?? requestedBranch).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !branch.isEmpty, !TaskBranch.isReserved(branch) else { throw TaskError.invalidBranch(branch) }
        guard !record.repos[index].branches.contains(branch) else { throw TaskError.branchAlreadyInTask(repo: path, branch: branch) }

        let primary = record.repos[index].sandboxURL
        var taken = Set(record.repos[index].worktrees.map { $0.sandboxURL.lastPathComponent })
        if let siblings = try? FileManager.default.contentsOfDirectory(atPath: primary.deletingLastPathComponent().path) {
            taken.formUnion(siblings)
        }
        let folder = TaskRepo.secondarySandboxURL(primary: primary, branch: branch, taken: taken)
        let (sandbox, isNew) = try await makeSandbox(repoRelativePath: path, task: record, startPoint: startPoint,
                                                     branch: branch, sandbox: folder)
        let base: String? = switch startPoint {
        case .defaultBranch: nil
        case .existingBranch(let name): name
        case .startRef(let ref): ref
        case .pullRequest(let pr): "#\(pr.number)"
        }
        record.repos[index].worktrees.append(TaskWorktree(branch: branch, sandboxPath: sandbox.sandboxPath, base: base,
                                                          branchCreated: isNew, createdAt: now))
        do {
            try await writeProjection(record, scopeContext: scopeContext, scopeRepos: scopeRepos, repoSummaries: repoSummaries, contextFiles: contextFiles)
            try await persist(record)
        } catch {
            await rollback([(sandbox, isNew)], task: record)
            throw error
        }
        records[id] = record
        return record
    }

    /// Removes a secondary worktree from a running task: its uncommitted changes are saved under
    /// `refs/scope/salvage/` first (`DismantleNotice.changesSaved`), the folder goes to the trash, the branch
    /// stays — exactly what an archive does to a sandbox. The task branch itself cannot be removed this way.
    public func removeBranch(_ id: TaskID, branch: String, repo: String? = nil) async throws -> (record: TaskRecord, notices: [DismantleNotice]) {
        guard var record = records[id] else { throw TaskError.persistence("unknown task \(id)") }
        guard !record.isArchived else { throw TaskError.taskArchived }
        let wantedRepo = repo.map(TaskRepo.normalize)
        let matches = record.repos.indices.filter { index in
            (wantedRepo.map { $0 == record.repos[index].repoRelativePath } ?? true)
                && record.repos[index].worktree(onBranch: branch) != nil
        }
        guard let index = matches.first else {
            let primaries = record.activeRepos.filter { entry in wantedRepo.map { $0 == entry.repoRelativePath } ?? true }
            if primaries.contains(where: { $0.branch == branch }) {
                throw TaskError.invalidRepoSelection("\(branch) is the task's own branch; archive or close the task to remove it")
            }
            throw TaskError.branchNotInTask(branch: branch)
        }
        guard matches.count == 1 else {
            throw TaskError.invalidRepoSelection("\(branch) is a worktree of \(matches.count) repositories of the task: say which one with --repo")
        }
        guard let worktree = record.repos[index].worktree(onBranch: branch) else { throw TaskError.branchNotInTask(branch: branch) }
        let sandbox = record.repos[index].sandbox(worktree)
        var notices: [DismantleNotice] = []
        // Whatever still runs in the folder (a dev server a thread left) goes before the folder does.
        let swept = await sweep([sandbox.sandboxURL])
        if !swept.survivors.isEmpty { notices.append(.processesSurvived(swept.survivors.map(\.description))) }
        if let saved = try await salvage(sandbox, task: record) {
            notices.append(.changesSaved(repo: sandbox.sandboxKey, ref: saved.ref, skipped: saved.skipped))
        }
        try await removeSandbox(sandbox, task: record)
        record.repos[index].worktrees.removeAll { $0.branch == branch }
        try await save(record)
        emptyTrashInBackground()
        return (record, notices)
    }

    // MARK: - Removing what was added

    /// Takes a repository out of a running task: every worktree of it (the primary and its secondaries) has its
    /// processes stopped and its uncommitted changes saved under `refs/scope/salvage/`, then goes to the trash. Its
    /// branches stay in the user's repository, its pull requests leave the task, the context file is rewritten (a
    /// task down to one repository starts its threads in that sandbox). The user's checkout is never touched. Refused
    /// for the last repository and for a repo scope task (`TaskSweep.removingRepo`).
    public func removeRepo(_ id: TaskID, repo: String, scopeContext: String? = nil, scopeRepos: [String] = [],
                           repoSummaries: [RepoContextSummary] = [], contextFiles: [String] = []) async throws -> (record: TaskRecord, notices: [DismantleNotice]) {
        guard let record = records[id] else { throw TaskError.persistence("unknown task \(id)") }
        guard !record.isArchived else { throw TaskError.taskArchived }
        let path = TaskRepo.normalize(repo)
        var updated = try TaskSweep.removingRepo(path, from: record)
        guard let entry = record.repo(at: path) else { throw TaskError.repoNotFound(repo: path) }
        var notices: [DismantleNotice] = []
        let leaving = entry.sandboxes.filter { $0.state == .active }
        let swept = await sweep(leaving.map(\.sandboxURL))
        if !swept.survivors.isEmpty { notices.append(.processesSurvived(swept.survivors.map(\.description))) }
        for sandbox in leaving {
            if let saved = try await salvage(sandbox, task: record) {
                notices.append(.changesSaved(repo: sandbox.sandboxKey, ref: saved.ref, skipped: saved.skipped))
            }
            try await removeSandbox(sandbox, task: record)
        }
        try await writeProjection(updated, scopeContext: scopeContext, scopeRepos: scopeRepos, repoSummaries: repoSummaries, contextFiles: contextFiles)
        updated = try await mutate(id) { current in
            if let without = try? TaskSweep.removingRepo(path, from: current) { current = without }
        }
        emptyTrashInBackground()
        return (updated, notices)
    }

    /// Forgets a pull request: it leaves the task and the discovery never binds it again (`TaskRecord.ignoredPullRequests`).
    /// Nothing is said to GitHub.
    @discardableResult
    public func forgetPullRequest(_ id: TaskID, url: URL) async throws -> TaskRecord {
        guard let record = records[id] else { throw TaskError.persistence("unknown task \(id)") }
        guard record.pullRequests.contains(where: { $0.url == url }) || !record.ignores(url) else { return record }
        return try await mutate(id) { $0.forgetPullRequest(url) }
    }

    /// The task no longer names the issue it was opened from. Its brief keeps what the issue said.
    @discardableResult
    public func unlinkIssue(_ id: TaskID) async throws -> TaskRecord {
        guard let record = records[id] else { throw TaskError.persistence("unknown task \(id)") }
        guard record.issue != nil else { return record }
        return try await mutate(id) { $0.issue = nil }
    }

    /// One milestone of a mission removed (by id, or by its number in the list).
    public func removeMilestone(_ id: TaskID, milestone: String) async throws -> (record: TaskRecord, removed: Milestone) {
        guard let record = records[id] else { throw TaskError.persistence("unknown task \(id)") }
        let updated = try TaskSweep.removingMilestone(milestone, from: record)
        guard let removed = record.mission?.milestones.first(where: { gone in !(updated.mission?.milestones.contains(gone) ?? false) }) else {
            throw TaskError.persistence("no milestone \(milestone) on \(record.name)")
        }
        let saved = try await mutate(id) { $0.mission?.milestones.removeAll { $0.id == removed.id } }
        return (saved, removed)
    }

    // MARK: - Sweep

    /// What git says about each active sandbox: unpushed commits and changed files, what the confirmation lists.
    public func sandboxFacts(_ record: TaskRecord) async -> [String: SandboxFacts] {
        var facts: [String: SandboxFacts] = [:]
        for sandbox in record.activeSandboxes where FileManager.default.fileExists(atPath: sandbox.sandboxPath) {
            let client = await registry.client(for: sandbox.sandboxURL)
            let heads = record.pullRequests.filter { ($0.headRefName ?? sandbox.branch) == sandbox.branch }.compactMap(\.headRefOid)
            let unpushed = await client.unpushedCommits(at: sandbox.sandboxURL, pullRequestHeads: heads)
            let status = (try? await client.run(["-C", sandbox.sandboxURL.filesystemPath, "status", "--porcelain", "-z", "--untracked-files=all"],
                                                timeout: .seconds(60), allowFailure: true))?.stdoutText ?? ""
            facts[sandbox.sandboxKey] = SandboxFacts(unpushedCommits: unpushed, changedFiles: SandboxFacts.changedFiles(porcelainZ: status))
        }
        return facts
    }

    /// The sweep `sweepTask` would carry out now, with what each sandbox would lose.
    public func planSweep(_ id: TaskID, options: TaskSweepOptions = .init()) async throws -> TaskSweepPlan {
        guard let record = records[id] else { throw TaskError.persistence("unknown task \(id)") }
        return TaskSweepPlan.make(record, facts: await sandboxFacts(record), options: options)
    }

    /// What a sweep did, beside the record: the notes the answer and the notice read.
    public struct SweepOutcome: Sendable, Equatable {
        public var record: TaskRecord
        public var plan: TaskSweepPlan
        /// One line per thing worth saying: where the work went, what failed on the way.
        public var notes: [String]
    }

    /// Brings the task back to a fresh state (`TaskSweepPlan`): every sandbox touched is first preserved under
    /// `refs/scope/salvage/` (its working tree, or its tip when clean), then the secondary worktrees and the
    /// repositories added later go, and with `resetBranches` the primary worktrees go back to the base — `reset
    /// --hard`, `clean -fd` (ignored files such as `.env` and `node_modules` stay), upstream unset. The pull
    /// requests are forgotten and ignored. `lastSweep` keeps what `undoSweep` needs. With `deleteRemoteBranches` the
    /// task's branches are deleted on `origin`; closing pull requests on GitHub is the app's (`gh`).
    public func sweepTask(_ id: TaskID, options: TaskSweepOptions = .init(), checkpoint: Int? = nil, scopeContext: String? = nil,
                          scopeRepos: [String] = [], repoSummaries: [RepoContextSummary] = [], contextFiles: [String] = [],
                          now: Date = .now) async throws -> SweepOutcome {
        guard let record = records[id] else { throw TaskError.persistence("unknown task \(id)") }
        let plan = TaskSweepPlan.make(record, facts: await sandboxFacts(record), options: options)
        if let blocked = plan.blocked { throw TaskError.invalidRepoSelection(blocked) }
        var notes: [String] = []
        // Everything the sweep moves is kept first: nothing it changes may hang on the reflog alone.
        var kept: [TaskSweepUndo.Sandbox] = []
        for entry in plan.sandboxes where entry.action != .keep {
            guard let sandbox = record.sandbox(key: entry.key), FileManager.default.fileExists(atPath: sandbox.sandboxPath) else { continue }
            let client = await registry.client(for: sandbox.sandboxURL)
            let path = sandbox.sandboxURL.filesystemPath
            do {
                let head = try await client.output(["-C", path, "rev-parse", "HEAD"])
                let upstream = try? await client.output(["-C", path, "rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{upstream}"], timeout: .seconds(10))
                let ref = Self.salvageRef(for: record, kind: "sweep-\(TaskBranch.slug(for: entry.key))", at: now)
                let saved = try await salvage(sandbox: sandbox.sandboxURL, ref: ref,
                                              message: "Scope: \(record.name) (\(entry.key)) before it was swept")
                if saved == nil { try await client.run(["-C", path, "update-ref", ref, head]) }
                if let skipped = saved?.skipped, !skipped.isEmpty {
                    notes.append("\(entry.key): too big to keep, deleted: \(skipped.joined(separator: ", "))")
                }
                kept.append(TaskSweepUndo.Sandbox(key: entry.key, repo: entry.repo, branch: entry.branch, path: entry.path,
                                                  isSecondary: entry.isSecondary, action: entry.action, head: head,
                                                  upstream: upstream?.isEmpty == false ? upstream : nil, ref: ref))
            } catch let error as GitError {
                throw TaskError.git(repo: entry.key, error)
            }
        }
        // Whatever still runs in the folders that go (a dev server a thread left) goes before them.
        let leaving = plan.removed.compactMap { record.sandbox(key: $0.key) }
        let swept = await sweep(leaving.map(\.sandboxURL))
        if !swept.survivors.isEmpty { notes.append("still running: " + swept.survivors.map(\.description).joined(separator: ", ")) }
        for sandbox in leaving { try await removeSandbox(sandbox, task: record) }
        for entry in plan.reset {
            guard let sandbox = record.sandbox(key: entry.key), FileManager.default.fileExists(atPath: sandbox.sandboxPath) else { continue }
            try await resetToBase(sandbox, task: record)
        }
        if options.deleteRemoteBranches {
            notes += await deleteRemoteBranches(kept, task: record)
        }
        let undo = TaskSweepUndo(
            at: now, options: options, sandboxes: kept,
            removedRepos: record.repos.filter { plan.removedRepos.contains($0.repoRelativePath) },
            removedWorktrees: Dictionary(grouping: plan.removed.filter { $0.isSecondary && !plan.removedRepos.contains($0.repo) }, by: \.repo)
                .compactMapValues { entries in
                    let worktrees = entries.compactMap { entry in record.repo(at: entry.repo)?.worktree(onBranch: entry.branch) }
                    return worktrees.isEmpty ? nil : worktrees
                },
            pullRequests: record.pullRequests, ignoredPullRequests: record.ignoredPullRequests, checkpoint: checkpoint
        )
        let swept2 = try await mutate(id) { current in current = TaskSweep.apply(plan, to: current, undo: undo) }
        try await writeProjection(swept2, scopeContext: scopeContext, scopeRepos: scopeRepos, repoSummaries: repoSummaries, contextFiles: contextFiles)
        emptyTrashInBackground()
        return SweepOutcome(record: swept2, plan: plan, notes: notes)
    }

    /// Takes the last sweep back (`TaskRecord.lastSweep`): the removed worktrees and repositories rebuilt on their
    /// branches, every branch put back on its old tip with its upstream, the changes it had put back uncommitted, the
    /// pull requests bound again. What a reset sandbox gained since the sweep is saved under `refs/scope/salvage/`
    /// first. Pull requests closed and remote branches deleted on GitHub stay so.
    public func undoSweep(_ id: TaskID, scopeContext: String? = nil, scopeRepos: [String] = [], repoSummaries: [RepoContextSummary] = [],
                          contextFiles: [String] = []) async throws -> (record: TaskRecord, notes: [String]) {
        guard let record = records[id] else { throw TaskError.persistence("unknown task \(id)") }
        guard !record.isArchived else { throw TaskError.taskArchived }
        guard let undo = record.lastSweep else { throw TaskError.persistence("\(record.name) has no sweep to undo") }
        var notes: [String] = []
        let rebuilt = TaskSweep.revert(undo, on: record)
        for entry in undo.sandboxes {
            let folder = URL(fileURLWithPath: entry.path, isDirectory: true)
            guard let sandbox = rebuilt.sandbox(key: entry.key) else { continue }
            switch entry.action {
            case .remove:
                if !FileManager.default.fileExists(atPath: entry.path) {
                    _ = try await makeSandbox(repoRelativePath: entry.repo, task: rebuilt, startPoint: .existingBranch(entry.branch),
                                              branch: entry.branch, sandbox: folder)
                }
            case .reset:
                // Whatever the sandbox did since the sweep is kept before the old tip comes back.
                if let saved = try await salvage(sandbox, task: rebuilt) {
                    notes.append("\(entry.key): changes made since the sweep saved under \(saved.ref)")
                }
            case .keep:
                continue
            }
            let client = await registry.client(for: folder)
            let path = folder.filesystemPath
            do {
                try await client.run(["-C", path, "reset", "--hard", entry.head], timeout: .seconds(600))
                try await client.run(["-C", path, "clean", "-fd"], timeout: .seconds(600))
                if let upstream = entry.upstream {
                    _ = try? await client.run(["-C", path, "branch", "--set-upstream-to=\(upstream)", entry.branch], allowFailure: true)
                }
                if try await client.output(["-C", path, "rev-parse", entry.ref]) != entry.head {
                    try await client.run(["-C", path, "restore", "--source=\(entry.ref)", "--worktree", "--no-overlay", "--", "."],
                                         timeout: .seconds(600))
                }
            } catch let error as GitError {
                throw TaskError.git(repo: entry.key, error)
            }
        }
        let saved = try await mutate(id) { current in current = TaskSweep.revert(undo, on: current) }
        try await writeProjection(saved, scopeContext: scopeContext, scopeRepos: scopeRepos, repoSummaries: repoSummaries, contextFiles: contextFiles)
        return (saved, notes)
    }

    /// Whether a sweep may delete `branch` on a remote: never the default branch, never a reserved or empty name.
    static func mayDeleteRemote(branch: String, defaultBranch: String?) -> Bool {
        let protected: Set<String> = ["main", "master", "develop", "HEAD"]
        return !branch.isEmpty && branch != defaultBranch && !protected.contains(branch) && !TaskBranch.isReserved(branch)
    }

    /// The start point a new task branch gets in `client`'s repository: `origin/<default>` when there is one, else the
    /// local default branch.
    private func defaultStartPoint(_ client: GitClient, repo path: String) async throws -> String {
        guard let defaultBranch = await client.defaultBranch() else { throw TaskError.noDefaultBranch(repo: path) }
        return await client.refExists("origin/\(defaultBranch)") ? "origin/\(defaultBranch)" : defaultBranch
    }

    /// The sandbox's branch recreated on the repository's base, its local changes discarded — the caller saved them.
    /// Ignored files stay: they are the setup's (`.env`, dependencies), not the task's work.
    private func resetToBase(_ sandbox: TaskRepo, task: TaskRecord) async throws {
        let base = try await baseClient(for: sandbox.repoRelativePath, task: task)
        if await base.hasRemote("origin") {
            do { try await base.fetch(remote: "origin") } catch {
                Log.tasks.warning("fetch failed in \(sandbox.repoRelativePath): \(String(describing: error)); resetting on the local base")
            }
        }
        let start = try await defaultStartPoint(base, repo: sandbox.repoRelativePath)
        let client = await registry.client(for: sandbox.sandboxURL)
        let path = sandbox.sandboxURL.filesystemPath
        do {
            try await client.run(["-C", path, "reset", "--hard", start], timeout: .seconds(600))
            try await client.run(["-C", path, "clean", "-fd"], timeout: .seconds(600))
            _ = try? await client.run(["-C", path, "branch", "--unset-upstream"], allowFailure: true)
        } catch let error as GitError {
            throw TaskError.git(repo: sandbox.sandboxKey, error)
        }
    }

    /// `git push <remote> --delete <branch>` for each swept branch the remote has under its own name. Never the
    /// upstream's name as such — a task branch starts tracking `origin/main` — and never the repository's default
    /// branch. A failure is a note, not an error: the local side of the sweep is done.
    private func deleteRemoteBranches(_ sandboxes: [TaskSweepUndo.Sandbox], task: TaskRecord) async -> [String] {
        var notes: [String] = []
        var done = Set<String>()
        for entry in sandboxes {
            let remote = entry.upstream?.split(separator: "/", maxSplits: 1).first.map(String.init) ?? "origin"
            let branch = entry.branch
            guard done.insert("\(entry.repo)\0\(remote)/\(branch)").inserted,
                  let client = try? await baseClient(for: entry.repo, task: task),
                  Self.mayDeleteRemote(branch: branch, defaultBranch: await client.defaultBranch()),
                  await client.refExists("\(remote)/\(branch)") else { continue }
            let result = try? await client.run(["push", remote, "--delete", branch], timeout: .seconds(120), allowFailure: true)
            notes.append(result?.succeeded == true ? "\(entry.repo): deleted \(branch) on \(remote)"
                         : "\(entry.repo): could not delete \(branch) on \(remote)")
        }
        return notes
    }

    private func rollback(_ created: [(TaskRepo, branchWasNew: Bool)], task: TaskRecord, removeRoot: Bool = true) async {
        for (repo, branchWasNew) in created {
            guard let client = try? await baseClient(for: repo.repoRelativePath, task: task) else { continue }
            try? await client.removeWorktree(at: repo.sandboxURL, force: true)
            if branchWasNew { try? await client.deleteBranch(name: repo.branch, force: true) }
        }
        if removeRoot { removeRootIfNotSandbox(task) }
    }

    /// Moves the worktree into the trash and drops git's record of it. A rename never trips on what git
    /// refuses to remove (submodules, a lock, files a process wrote a moment ago) and never times out on a
    /// sandbox of several gigabytes; its uncommitted work has been saved just before.
    private func removeSandbox(_ repo: TaskRepo, task: TaskRecord) async throws {
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: repo.sandboxPath) {
            let admin = Self.worktreeAdminDirectory(of: repo.sandboxURL)
            let trash = ScopeHome.trashURL(home: home)
            let destination = trash.appending(path: "\(UUID().uuidString)-\(repo.sandboxURL.lastPathComponent)")
            do {
                try fileManager.createDirectory(at: trash, withIntermediateDirectories: true)
                try fileManager.moveItem(at: repo.sandboxURL, to: destination)
            } catch {
                throw TaskError.persistence("could not remove \(repo.sandboxPath): \(error.localizedDescription)")
            }
            // Git's record of this worktree and nothing else: `git worktree prune` would also drop the user's own
            // worktrees that happen to be unreachable (an unmounted volume, a moved folder).
            if let admin { try? fileManager.removeItem(at: admin) }
        }
    }

    /// The admin folders (`<common dir>/worktrees/<name>`) of worktrees git lists as prunable *and* that lived
    /// under `sandboxes/` — Scope's own, never the user's.
    private func staleSandboxWorktrees(in client: GitClient) async -> [URL] {
        guard let list = try? await client.output(["worktree", "list", "--porcelain"]),
              let common = try? await client.output(["rev-parse", "--path-format=absolute", "--git-common-dir"]) else { return [] }
        let sandboxes = ProcessSweep.spellings(ScopeHome.sandboxesURL(home: home))
        let stale = list.components(separatedBy: "\n\n").compactMap { entry -> String? in
            let lines = entry.split(separator: "\n").map(String.init)
            guard lines.contains(where: { $0.hasPrefix("prunable") }),
                  let path = lines.first(where: { $0.hasPrefix("worktree ") })?.dropFirst("worktree ".count) else { return nil }
            return ProcessSweep.isInside(String(path), sandboxes) ? String(path) : nil
        }
        guard !stale.isEmpty else { return [] }
        let admins = URL(fileURLWithPath: common, isDirectory: true).appending(path: "worktrees", directoryHint: .isDirectory)
        return Self.visibleFolders(in: admins).filter { admin in
            guard let gitdir = try? String(contentsOf: admin.appending(path: "gitdir"), encoding: .utf8) else { return false }
            let checkout = (gitdir.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).deletingLastPathComponent
            return stale.contains(checkout)
        }
    }

    /// `<base>/.git/worktrees/<name>`, read from the worktree's `.git` file (`gitdir: …`) — only when that folder
    /// points back at this worktree, so a hand-edited `.git` file can never send a deletion elsewhere.
    static func worktreeAdminDirectory(of sandbox: URL) -> URL? {
        guard let text = try? String(contentsOf: sandbox.appending(path: ".git"), encoding: .utf8),
              let line = text.split(separator: "\n").first(where: { $0.hasPrefix("gitdir:") }) else { return nil }
        let path = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
        let admin = path.hasPrefix("/") ? URL(fileURLWithPath: path, isDirectory: true)
            : sandbox.appending(path: path, directoryHint: .isDirectory).standardizedFileURL
        guard admin.deletingLastPathComponent().lastPathComponent == "worktrees",
              let back = try? String(contentsOf: admin.appending(path: "gitdir"), encoding: .utf8),
              URL(fileURLWithPath: back.trimmingCharacters(in: .whitespacesAndNewlines)).deletingLastPathComponent()
                .resolvingSymlinksInPath().path == sandbox.resolvingSymlinksInPath().path else { return nil }
        return admin
    }

    /// Deletes everything in the trash and returns once it is empty, or holds only what cannot be deleted. One
    /// deleter at a time per home: a call while one runs joins it, and the running one goes round again for
    /// whatever that call may have added — returning at once instead would leave it there until the next cleanup.
    /// Never on the actor — deleting gigabytes there would hold every archive and create behind it.
    public nonisolated func emptyTrash() async {
        let trash = ScopeHome.trashURL(home: home)
        let pass = Self.emptying.withLock { running -> Task<Void, Never> in
            if let current = running[trash.path] {
                running[trash.path]?.again = true
                return current.pass
            }
            let pass = Task.detached(priority: .background) { Self.deleteTrash(at: trash) }
            running[trash.path] = EmptyingPass(pass: pass)
            return pass
        }
        await pass.value
    }

    private static func deleteTrash(at trash: URL) {
        repeat {
            emptying.withLock { $0[trash.path]?.again = false }
            let fileManager = FileManager.default
            while let items = try? fileManager.contentsOfDirectory(at: trash, includingPropertiesForKeys: nil), !items.isEmpty {
                var removed = 0
                for item in items {
                    do { try fileManager.removeItem(at: item); removed += 1 } catch {
                        Log.tasks.error("could not empty \(item.path): \(String(describing: error))")
                    }
                }
                if removed == 0 { break }
            }
        } while emptying.withLock { running in
            if running[trash.path]?.again == true { return true }
            running[trash.path] = nil
            return false
        }
    }

    private struct EmptyingPass {
        let pass: Task<Void, Never>
        /// Someone joined while this pass ran: it lists the trash once more before it ends.
        var again = false
    }

    /// The trash folders being emptied right now, by path.
    private static let emptying = Mutex<[String: EmptyingPass]>([:])

    private nonisolated func emptyTrashInBackground() {
        Task.detached(priority: .background) { [self] in await emptyTrash() }
    }

    /// Deletes the task root (projection files, empty folders) — for a one-repository scope the root is the
    /// sandbox and is already gone. Something left behind (a process that wrote into it) is a failure, not a shrug.
    private func removeRoot(_ record: TaskRecord) throws {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: record.rootURL.path) else { return }
        do { try fileManager.removeItem(at: record.rootURL) } catch {
            throw TaskError.persistence("could not remove \(record.root): \(error.localizedDescription)")
        }
    }

    /// Rollback after a failed create: best effort, the create's own error is the one reported.
    private func removeRootIfNotSandbox(_ record: TaskRecord) {
        guard !record.isMonoRepo else { return }
        try? FileManager.default.removeItem(at: record.rootURL)
    }

    /// `persist`, and the in-memory copy with it.
    private func save(_ record: TaskRecord) async throws {
        try await persist(record)
        records[record.id] = record
    }

    private func persist(_ record: TaskRecord) async throws {
        do { try await store.save(record) } catch { throw TaskError.persistence(String(describing: error)) }
    }

    /// Writes the context file under every name the drivers read, where the task's threads start, plus
    /// `<slug>.code-workspace` in the task root.
    ///
    /// The name is a property of the *driver*, not of the task — a task's threads can run Claude Code
    /// (`CLAUDE.md`) and Codex (`AGENTS.md`) side by side — so every declared name is written, all with the
    /// same content. A file Scope did not generate is the repository's own and is never touched: where the
    /// driver reads a companion alongside it (`CLAUDE.local.md` next to `CLAUDE.md`), the context goes there
    /// instead, and otherwise the agent starts from the repository's file and its prompt alone.
    ///
    /// Inside a sandbox the file is listed in `.git/info/exclude`, so the delta stays clean (spec §4.6).
    /// Adding a second repository moves the thread cwd from the sandbox up to the task root: the copies
    /// left behind are removed, so the agent can never read a stale one.
    private func writeProjection(_ record: TaskRecord, scopeContext: String?, scopeRepos: [String],
                                 repoSummaries: [RepoContextSummary], contextFiles: [String]) async throws {
        let others = scopeRepos.map(TaskRepo.normalize).filter { $0 != "." }
        let memory = claudeMemory.map { locator in
            ClaudeMemory.contextSection(task: record, locator: locator) { try? String(contentsOf: $0, encoding: .utf8) }
        } ?? []
        let markdown = TaskProjection.agentsMarkdown(task: record, otherRepos: others, scopeName: record.scopeName, scopeContext: scopeContext,
                                                     repoSummaries: repoSummaries, memorySection: memory)
        let names = Self.contextFileNames(contextFiles)
        // Where the threads start, and every secondary worktree: a thread opened on one of the task's other
        // branches starts there, and must find the same context.
        let secondary = record.activeSandboxes.filter(\.isSecondary)
        let directories = [record.threadCwd] + secondary.map(\.sandboxURL)
        do {
            for directory in directories {
                // The thread starts inside a worktree whenever the cwd is a sandbox (always, for a repo scope).
                let sandbox = record.activeSandboxes.first { $0.sandboxURL.filesystemPath == directory.filesystemPath }
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                for name in names {
                    let file = directory.appending(path: name, directoryHint: .notDirectory)
                    let companion = Self.companionContextFile[name].map { directory.appending(path: $0, directoryHint: .notDirectory) }
                    guard Self.isRepositoryOwned(file) else {
                        try markdown.write(to: file, atomically: true, encoding: .utf8)
                        if let sandbox { try await excludeFromGit(name, in: sandbox, task: record) }
                        // The repository's own file is gone: a companion left from before would load the context twice.
                        if let companion, Self.isGenerated(companion) { try? FileManager.default.removeItem(at: companion) }
                        continue
                    }
                    guard let companion, !Self.isRepositoryOwned(companion) else { continue }
                    try markdown.write(to: companion, atomically: true, encoding: .utf8)
                    if let sandbox { try await excludeFromGit(companion.lastPathComponent, in: sandbox, task: record) }
                }
            }
            try await removeGeneratedContextFiles(names + names.compactMap { Self.companionContextFile[$0] },
                                                  outside: directories, task: record)
            if !record.isMonoRepo {
                try TaskProjection.workspaceJSON(task: record).write(to: record.workspaceURL, options: [.atomic])
            }
        } catch let error as TaskError {
            throw error
        } catch {
            throw TaskError.persistence("projection write failed: \(String(describing: error))")
        }
    }

    /// Files a driver reads *in addition to* a context file, so the task context can sit beside a repository's
    /// own. Only additive ones belong here: a file read instead (Codex's `AGENTS.override.md`) would shadow the
    /// repository's rules.
    static let companionContextFile = ["CLAUDE.md": "CLAUDE.local.md"]

    /// A file that exists and was not written by Scope.
    static func isRepositoryOwned(_ file: URL) -> Bool {
        guard let existing = try? String(contentsOf: file, encoding: .utf8) else { return false }
        return !existing.hasPrefix(TaskProjection.generatedMarker)
    }

    static func isGenerated(_ file: URL) -> Bool {
        (try? String(contentsOf: file, encoding: .utf8))?.hasPrefix(TaskProjection.generatedMarker) == true
    }

    /// `AGENTS.md` first, then the other names the drivers declare, deduplicated: the pivot file is written
    /// even when no profile mentions it, so a driver Scope knows nothing about still finds something.
    static func contextFileNames(_ declared: [String]) -> [String] {
        var names = [TaskRecord.pivotContextFile]
        for raw in declared {
            let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            // A name is a file in the task's own directory, never a path out of it.
            guard !name.isEmpty, !name.contains("/"), name != "." , name != "..", !names.contains(name) else { continue }
            names.append(name)
        }
        return names
    }

    /// Deletes the generated context files of a task that sit somewhere the threads no longer start.
    private func removeGeneratedContextFiles(_ names: [String], outside directories: [URL], task: TaskRecord) async throws {
        var stale: [URL] = [task.rootURL]
        stale.append(contentsOf: task.sandboxes.map(\.sandboxURL))
        let kept = Set(directories.map(\.filesystemPath))
        for base in stale where !kept.contains(base.filesystemPath) {
            for name in names {
                let file = base.appending(path: name, directoryHint: .notDirectory)
                guard let existing = try? String(contentsOf: file, encoding: .utf8),
                      existing.hasPrefix(TaskProjection.generatedMarker) else { continue }
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    /// Appends `name` to the repo's `info/exclude` (resolved with `git rev-parse --git-path`, so it
    /// works from a worktree where `.git` is a file) unless already listed.
    private func excludeFromGit(_ name: String, in repo: TaskRepo, task: TaskRecord) async throws {
        let client = try await baseClient(for: repo.repoRelativePath, task: task)
        let sandbox = repo.sandboxPath
        let raw: String
        do { raw = try await client.output(["-C", sandbox, "rev-parse", "--git-path", "info/exclude"]) }
        catch let error as GitError { throw TaskError.git(repo: repo.repoRelativePath, error) }
        let exclude = raw.hasPrefix("/")
            ? URL(fileURLWithPath: raw)
            : URL(fileURLWithPath: sandbox, isDirectory: true).appending(path: raw, directoryHint: .notDirectory)
        try FileManager.default.createDirectory(at: exclude.deletingLastPathComponent(), withIntermediateDirectories: true)
        let existing = (try? String(contentsOf: exclude, encoding: .utf8)) ?? ""
        let listed = existing.split(separator: "\n").contains { $0.trimmingCharacters(in: .whitespaces) == name || $0.trimmingCharacters(in: .whitespaces) == "/\(name)" }
        guard !listed else { return }
        var updated = existing
        if !updated.isEmpty, !updated.hasSuffix("\n") { updated += "\n" }
        updated += "/\(name)\n"
        try updated.write(to: exclude, atomically: true, encoding: .utf8)
    }
}
