import Foundation

/// What the thread's working directory refers to. Serialised as `{ "scopeRoot" : {} }`,
/// `{ "repoBase" : { "relativePath" : "api" } }` or `{ "task" : { "slug" : "auth-refresh" } }`.
public enum ThreadCwdKind: Codable, Sendable, Equatable, Hashable {
    case scopeRoot
    /// "Open a shell here" on a base (spec §4.5).
    case repoBase(relativePath: String)
    /// A task sandbox root (M2).
    case task(slug: String)
}

/// One `threads/<id>.json` document: everything needed to show, relaunch or resume a thread
/// after an app restart.
///
/// Written on create, on every launch, on every exit and when `resumeID` changes; deleted when the
/// thread is closed. While the app quits nothing more is written, so the processes it hangs up keep
/// `processAlive` and come back at the next launch (`AutoRelaunchPlanner`).
public struct ThreadRecord: Codable, Sendable, Equatable, Identifiable {
    /// Schema version written by this build. Newer documents are refused, never overwritten.
    public static let currentVersion = 1

    public var version: Int
    public var id: ThreadID
    public var scopeID: ScopeID
    /// Scope root path at creation; lets `ThreadRestorer` rebind the record by realpath when the
    /// scope was removed and declared again with a new id.
    public var scopeRoot: String
    public var driverID: String
    /// The model the thread was opened with, passed through the profile's `modelArgs` on every launch and resume
    /// so Relaunch keeps it; `nil` leaves the driver to its own default.
    public var model: String?
    /// The thread starts in its driver's plan mode (`DriverProfile.planFirst`): it plans, and edits nothing until the
    /// user approved the plan. Only a fresh launch reads it; a resumed session keeps the mode it reached.
    public var planFirst: Bool?
    /// Row label, without the driver name: `"acme"`, `"oauth-refresh"`. The icon carries the driver.
    public var title: String
    /// Absolute path used at launch.
    public var cwd: String
    public var cwdKind: ThreadCwdKind
    /// Raw id of the task the thread belongs to (M2); `nil` for scope-level threads. Kept as a string so
    /// `ScopeCore` does not depend on `ScopeTasks`; old records without the key still decode.
    public var taskID: String?
    public var createdAt: Date
    public var lastLaunchedAt: Date?
    public var lastExit: ExitStatus?
    public var launchCount: Int
    /// Driver session id captured by an adapter (M1/M4); `nil` = cannot resume.
    public var resumeID: String?
    /// Last known state; normalized to `.idle` when loaded after a restart (see `ThreadRecordStore.loadAll`).
    public var lastState: ThreadState?
    /// Path of the thread's output log (M1); unused in M0.
    public var log: String?
    /// Who opened the thread and how deep in the agent chain it sits; `nil` on records written before
    /// the control socket existed, which means "the user opened it".
    public var origin: ThreadOrigin?
    /// A process of this thread is running — or was when the app last went down. Set on every start,
    /// cleared by an exit; hanging the processes up on quit does not clear it, and neither does a crash, which
    /// is how the next launch knows which threads to bring back. Records written before the field existed
    /// derive it from `lastState`.
    public var processAlive: Bool
    /// The per-thread opt-out of auto-relaunch: `false` leaves the thread stopped when the app starts again,
    /// whatever it was doing. `true` by default.
    public var relaunchesAtStartup: Bool
    /// Set on the two threads Scope keeps in every scope (`ResidentRole`); `nil` for a thread someone opened.
    /// An unknown value — a role a newer build added — decodes as `nil`, so the thread becomes an ordinary one.
    public var resident: ResidentRole?
    /// When the app went down with this thread's turn in progress (`InterruptedTurn`): stamped while quitting, or
    /// at the next load when the record still says a process was alive and mid-turn. Cleared once the relaunched
    /// thread has been asked to go on — or not, for a reason — so one interruption asks once.
    public var interruptedTurn: Date?
    /// The topic this thread orchestrates (`TopicOrchestration`): one per topic of a scope, opened on demand from the
    /// topic's row, filed under it, there until someone closes it. `nil` for every other thread.
    public var topic: String?

    /// A thread that drives other work — a topic's orchestrator, or the scope's own. Scope never closes one on its
    /// own, whatever happens to its tasks or its process: only the user, or an agent asking for it, does.
    public var isOrchestrator: Bool { topic != nil || resident == .orchestrator }

    public init(
        id: ThreadID = .generate(),
        scopeID: ScopeID,
        scopeRoot: String,
        driverID: String,
        title: String,
        cwd: String,
        cwdKind: ThreadCwdKind,
        taskID: String? = nil,
        createdAt: Date = .now,
        origin: ThreadOrigin? = nil,
        resident: ResidentRole? = nil,
        model: String? = nil,
        topic: String? = nil,
        planFirst: Bool = false
    ) {
        version = ThreadRecord.currentVersion
        self.id = id
        self.scopeID = scopeID
        self.scopeRoot = scopeRoot
        self.driverID = driverID
        self.model = model
        self.title = title
        self.cwd = cwd
        self.cwdKind = cwdKind
        self.taskID = taskID
        self.createdAt = createdAt
        lastLaunchedAt = nil
        lastExit = nil
        launchCount = 0
        resumeID = nil
        lastState = nil
        log = nil
        self.origin = origin
        processAlive = false
        relaunchesAtStartup = true
        self.resident = resident
        interruptedTurn = nil
        self.topic = topic
        self.planFirst = planFirst ? true : nil
    }

    /// The origin to reason about, defaulting to the user for records that predate the field.
    public var resolvedOrigin: ThreadOrigin { origin ?? .unknown }

    /// `"<id>.json"`
    public var fileName: String { "\(id.rawValue).json" }

    private enum CodingKeys: String, CodingKey {
        case version, id, scopeID, scopeRoot, driverID, model, title, cwd, cwdKind, taskID, createdAt
        case lastLaunchedAt, lastExit, launchCount, resumeID, lastState, log, origin
        case processAlive, relaunchesAtStartup, resident, interruptedTurn, topic, planFirst
    }

    // Lenient decoding: only identity, driver and cwd are required.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(Int.self, forKey: .version)
        id = try container.decode(ThreadID.self, forKey: .id)
        scopeID = try container.decode(ScopeID.self, forKey: .scopeID)
        scopeRoot = try container.decodeIfPresent(String.self, forKey: .scopeRoot) ?? ""
        driverID = try container.decode(String.self, forKey: .driverID)
        model = try container.decodeIfPresent(String.self, forKey: .model).flatMap { $0.isEmpty ? nil : $0 }
        cwd = try container.decode(String.self, forKey: .cwd)
        title = try container.decodeIfPresent(String.self, forKey: .title) ?? driverID
        cwdKind = try container.decodeIfPresent(ThreadCwdKind.self, forKey: .cwdKind) ?? .scopeRoot
        taskID = try container.decodeIfPresent(String.self, forKey: .taskID)
        createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? .now
        lastLaunchedAt = try container.decodeIfPresent(Date.self, forKey: .lastLaunchedAt)
        lastExit = try container.decodeIfPresent(ExitStatus.self, forKey: .lastExit)
        launchCount = try container.decodeIfPresent(Int.self, forKey: .launchCount) ?? 0
        resumeID = try container.decodeIfPresent(String.self, forKey: .resumeID)
        lastState = try container.decodeIfPresent(ThreadState.self, forKey: .lastState)
        log = try container.decodeIfPresent(String.self, forKey: .log)
        origin = try container.decodeIfPresent(ThreadOrigin.self, forKey: .origin)
        processAlive = try container.decodeIfPresent(Bool.self, forKey: .processAlive) ?? (lastState.map(\.isAlive) ?? false)
        relaunchesAtStartup = try container.decodeIfPresent(Bool.self, forKey: .relaunchesAtStartup) ?? true
        resident = (try? container.decodeIfPresent(ResidentRole.self, forKey: .resident)) ?? nil
        interruptedTurn = try container.decodeIfPresent(Date.self, forKey: .interruptedTurn)
        topic = (try? container.decodeIfPresent(String.self, forKey: .topic)) ?? nil
        planFirst = (try? container.decodeIfPresent(Bool.self, forKey: .planFirst)) ?? nil
    }
}

/// Where a thread sits: its scope, its task, its resident role. The part of a record the sidebar files threads by,
/// kept apart from the rest so that filing a thread does not depend on its state, its launches or its session id —
/// fields a running thread rewrites on every turn.
public struct ThreadPlacement: Sendable, Equatable, Hashable {
    public var scopeID: ScopeID
    public var taskID: String?
    public var resident: ResidentRole?
    /// The topic it orchestrates, as `TaskTopic.key` spells it.
    public var topicKey: String?

    public init(scopeID: ScopeID, taskID: String?, resident: ResidentRole?, topicKey: String? = nil) {
        self.scopeID = scopeID
        self.taskID = taskID
        self.resident = resident
        self.topicKey = topicKey
    }

    public init(_ record: ThreadRecord) {
        self.init(scopeID: record.scopeID, taskID: record.taskID, resident: record.resident,
                  topicKey: record.topic.map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased() })
    }

    /// A thread opened in the scope rather than in a task, and not one the scope keeps for itself or a topic's.
    public var isLoose: Bool { taskID == nil && resident == nil && topicKey == nil }
}
