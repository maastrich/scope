import Foundation
import Testing
@testable import ScopeControl
@testable import ScopeCore
@testable import ScopeTasks

/// The two delivery figures of `scope summary`: how long merged work took from its creation, and how often its
/// checks failed on the way.
@Suite struct SummaryDeliveryTests {
    private static let zone = TimeZone(identifier: "Europe/Paris")!
    private static func date(_ day: Int, _ hour: Int = 12) -> Date {
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = zone
        return calendar.date(from: DateComponents(year: 2026, month: 10, day: day, hour: hour))!
    }
    private static let week = ActivityPeriod(label: "last week", since: date(5, 0), until: date(12, 0))
    private static let acme = ActivitySummary.ScopeRef(id: "A1", slug: "acme", name: "Acme", root: "/work/acme")

    private static func link(_ number: Int, merged: Date?) -> LinkedPullRequest {
        LinkedPullRequest(number: number, url: URL(string: "https://github.com/acme/api/pull/\(number)")!, title: "PR \(number)",
                          state: merged == nil ? "open" : "merged", mergedAt: merged)
    }

    private static func record(prs: [LinkedPullRequest]) -> TaskRecord {
        TaskRecord(
            scopeID: ScopeID(rawValue: "A1"), scopeRoot: "/work/acme", scopeSlug: "acme", scopeName: "Acme",
            name: "Fix login", slug: "fix-login", branch: "fix/login", root: "/h/sandboxes/acme/fix-login",
            repos: [TaskRepo(repoRelativePath: "api", sandboxPath: "/h/sandboxes/acme/fix-login/api", branch: "fix/login")],
            createdAt: date(6, 9), pullRequests: prs
        )
    }

    private static func snapshot(_ slug: String, state: String?, lead: Double? = nil, failures: Int? = nil) -> TaskSnapshot {
        var task = TaskSnapshot(id: slug, name: slug.capitalized, slug: slug, scopeID: "A1", scopeSlug: "acme", scopeName: "Acme",
                                branch: "feat/\(slug)", repos: ["api"], createdAt: date(6),
                                pullRequests: state.map { [.init(number: 1, url: URL(string: "https://github.com/acme/api/pull/1")!, title: "PR", state: $0)] } ?? [])
        task.leadSeconds = lead
        task.checkFailures = failures
        return task
    }

    @Test func theLeadTimeEndsAtTheLastMergeAndWaitsForEveryPullRequest() {
        #expect(Self.record(prs: []).leadSeconds == nil)
        #expect(Self.record(prs: [Self.link(1, merged: Self.date(6, 12))]).leadSeconds == 10_800.0)
        // Two pull requests: the work is delivered when the last one merges.
        #expect(Self.record(prs: [Self.link(1, merged: Self.date(6, 12)), Self.link(2, merged: Self.date(7, 9))]).leadSeconds == 86_400.0)
        #expect(Self.record(prs: [Self.link(1, merged: Self.date(6, 12)), Self.link(2, merged: nil)]).leadSeconds == nil)
        #expect(Self.record(prs: [Self.link(1, merged: Self.date(6, 12))]).snapshot.leadSeconds == 10_800.0)
    }

    @Test func aFailureIsEachTimeTheChecksTurnedRed() {
        func marks(_ states: [String]) -> [TaskCheckMark] {
            states.enumerated().map { TaskCheckMark(state: $1, at: Self.date(6, 9 + $0), number: 1) }
        }
        // Never a verdict: nothing to say, which is not the same as no failure.
        #expect(TaskTimelineLog.failures(in: []) == nil)
        #expect(TaskTimelineLog.failures(in: marks(["pending"])) == nil)
        #expect(TaskTimelineLog.failures(in: marks(["pending", "passing"])) == 0)
        #expect(TaskTimelineLog.failures(in: marks(["pending", "failing", "pending", "failing", "pending", "passing"])) == 2)
        let record = Self.record(prs: [Self.link(1, merged: Self.date(6, 12))])
        #expect(record.snapshot(lanes: [], checks: marks(["failing", "passing"])).checkFailures == 1)
        #expect(record.snapshot(lanes: []).checkFailures == nil)
    }

    @Test func theHistoryKeepsBothAndOlderEntriesHaveNeither() throws {
        let kept = Self.snapshot("kept", state: "merged", lead: 7200, failures: 1)
        let back = try JSONDecoder().decode(TaskSnapshot.self, from: try JSONEncoder().encode(kept))
        #expect(back.leadSeconds == 7200)
        #expect(back.checkFailures == 1)
        let plain = try JSONEncoder().encode(Self.snapshot("plain", state: nil))
        #expect(!String(decoding: plain, as: UTF8.self).contains("leadSeconds"))
        #expect(!String(decoding: plain, as: UTF8.self).contains("checkFailures"))
        #expect(try JSONDecoder().decode(TaskSnapshot.self, from: plain).checkFailures == nil)
    }

    @Test func aScopeGetsOneFigureForSpeedAndOneForQualityFromItsMergedTasks() throws {
        let tasks = [
            Self.snapshot("a", state: "merged", lead: 3600, failures: 0),
            Self.snapshot("b", state: "merged", lead: 3 * 3600, failures: 2),
            Self.snapshot("c", state: "merged", lead: 10 * 3600),
            // Open work has no lead time yet, and what its checks did so far says nothing about delivered work.
            Self.snapshot("d", state: "open", lead: 99, failures: 5),
        ]
        let result = ActivitySummary.build(period: Self.week, timeZone: Self.zone, scopes: [Self.acme], tasks: tasks, threads: [], history: [])
        let scope = try #require(result.scopes.first)
        #expect(scope.delivery == SummaryResult.Delivery(merged: 3, medianLeadSeconds: 3 * 3600, checked: 2, greenFirstTime: 1, checkFailures: 2))
        let byslug = Dictionary(uniqueKeysWithValues: scope.tasks.map { ($0.slug, $0) })
        #expect(byslug["a"]?.leadSeconds == 3600)
        #expect(byslug["d"]?.leadSeconds == nil)
        #expect(byslug["d"]?.checkFailures == 5)

        let text = CLIRenderer.text(.summary(result))
        #expect(text.contains("  delivery: 3 h from creation to merge (median of 3) · checks green the first time on 1 of 2, 2 failures in all"))
        #expect(text.contains("merged 1 h after its creation · checks green the first time"))
        #expect(text.contains("merged 3 h after its creation · checks failed 2×"))
        #expect(result.limits.contains { $0.hasPrefix("Lead time runs from") })
    }

    @Test func theMedianOfAnEvenCountIsBetweenTheTwoInTheMiddleAndNothingMergedSaysNothing() {
        func task(_ lead: Double?, outcome: TaskOutcome = .merged) -> SummaryResult.Task {
            SummaryResult.Task(id: UUID().uuidString, slug: "s", name: "S", branch: "b", repos: [], outcome: outcome, createdAt: Self.date(6),
                               lastActivity: Self.date(6), pullRequests: [], createdByAgent: false, threads: [], leadSeconds: lead)
        }
        #expect(ActivitySummary.delivery(of: [task(100), task(300), task(200), task(1000)])?.medianLeadSeconds == 250)
        #expect(ActivitySummary.delivery(of: [task(nil), task(500, outcome: .active)]) == nil)
        #expect(ActivitySummary.delivery(of: []) == nil)
        let empty = ActivitySummary.build(period: Self.week, timeZone: Self.zone, scopes: [Self.acme],
                                          tasks: [Self.snapshot("x", state: "open")], threads: [], history: [])
        #expect(empty.scopes.first?.delivery == nil)
        #expect(!CLIRenderer.text(.summary(empty)).contains("delivery:"))
    }
}
