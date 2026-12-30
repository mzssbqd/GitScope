import XCTest

final class TokenUsageTests: XCTestCase {
    private let end = Date(timeIntervalSince1970: 1_800_000_000)
    private let main = Worktree(root: "/main", gitDir: "/main/.git", commonDir: "/main/.git")
    private let linked = Worktree(root: "/linked", gitDir: "/main/.git/worktrees/linked", commonDir: "/main/.git")

    private func sample(_ offset: Double, _ n: Int64, cache: Int64? = nil) -> TokenSample {
        TokenSample(time: end.addingTimeInterval(offset),
                    counts: TokenCounts(input: 10 * n, cached: cache ?? (7 * n),
                                        output: 2 * n, reasoning: n, total: 12 * n))
    }

    private func measure(_ samples: [TokenSample]) throws -> TokenMeasurement? {
        try TokenLog(samples: samples).measure(from: end.addingTimeInterval(-60), through: end, parentLog: nil)
    }

    func testRecordedZeroAndMissingAreDistinct() throws {
        XCTAssertNil(try measure([]))
        let zero = try XCTUnwrap(measure([sample(-1, 0)]))
        XCTAssertEqual(zero.period, TokenCounts())
        XCTAssertNil(zero.period.cacheRate)
        XCTAssertNil(try measure([sample(1, 1)]))
    }

    func testWindowUsesPriorCumulativeReadingAndBothBoundaryEvents() throws {
        let result = try XCTUnwrap(measure([sample(-120, 3), sample(-60, 4), sample(-5, 4),
                                            sample(0, 5), sample(1, 9)]))
        XCTAssertEqual(result.lifetime, sample(0, 5).counts)
        XCTAssertEqual(result.period, sample(0, 2).counts)
        XCTAssertEqual(result.period.uncached, 6)
        XCTAssertEqual(result.period.cacheRate, 0.7)
        XCTAssertEqual(result.period.reasoning, 2)
        XCTAssertEqual(result.first, end.addingTimeInterval(-120))
        XCTAssertEqual(result.last, end)
    }

    func testResetStartsNewSeriesEvenAcrossPeriodBoundary() throws {
        let result = try XCTUnwrap(measure([sample(-61, 80), sample(-59, 1), sample(-10, 3),
                                            sample(-4, 0), sample(-1, 4)]))
        XCTAssertEqual(result.lifetime, sample(0, 87).counts)
        XCTAssertEqual(result.period, sample(0, 7).counts)
        XCTAssertEqual(result.resets, 2)
    }

    func testInconsistentCounterDoesNotDuplicatePreviousUsage() throws {
        let result = try XCTUnwrap(measure([sample(-80, 5), sample(-20, 6, cache: 0), sample(-10, 8)]))
        XCTAssertTrue(result.partial)
        XCTAssertEqual(result.period, sample(0, 3).counts)
        XCTAssertFalse(TokenCounts(input: 1, cached: 2, total: 1).valid)
        XCTAssertFalse(TokenCounts(output: 1, reasoning: 2, total: 1).valid)
        XCTAssertFalse(TokenCounts(input: 3, total: 1).valid)
        XCTAssertFalse(TokenCounts(input: -1).valid)
        var large = TokenCounts(input: .max, total: .max)
        XCTAssertThrowsError(try large.add(sample(0, 1).counts))
    }

    func testForkReplayedAtNewTimesExcludesParentAndGrandparent() throws {
        let parent = TokenLog(samples: [sample(-300, 1), sample(-200, 7), sample(-20, 12)])
        let child = TokenLog(created: end.addingTimeInterval(-90), parent: "p",
                             samples: [sample(-89, 1), sample(-88, 7), sample(-30, 10)])
        let result = try XCTUnwrap(child.measure(from: .distantPast, through: end, parentLog: parent))
        XCTAssertEqual(result.period, sample(0, 3).counts)
        XCTAssertFalse(result.estimatedBaseline)
        XCTAssertEqual(result.first, end.addingTimeInterval(-30))
        let grandchild = TokenLog(created: end.addingTimeInterval(-25), parent: "child",
                                  samples: [sample(-23, 10), sample(-1, 12)])
        let next = try XCTUnwrap(grandchild.measure(from: .distantPast, through: end, parentLog: child))
        XCTAssertEqual(next.lifetime, sample(0, 2).counts)
    }

    func testForkFallbackAndExplicitIndependentCounter() throws {
        let child = TokenLog(created: end.addingTimeInterval(-80), parent: "outside",
                             samples: [sample(-40, 5), sample(-20, 8)])
        let estimated = try XCTUnwrap(child.measure(from: .distantPast, through: end, parentLog: nil))
        XCTAssertEqual(estimated.period, sample(0, 3).counts)
        XCTAssertTrue(estimated.estimatedBaseline)
        let parent = TokenLog(samples: [sample(-120, 100)])
        let fresh = try XCTUnwrap(child.measure(from: .distantPast, through: end, parentLog: parent))
        XCTAssertEqual(fresh.lifetime, sample(0, 8).counts)
        XCTAssertFalse(fresh.estimatedBaseline)
        let historical = TokenLog(created: end.addingTimeInterval(-30), parent: "elsewhere",
                                  samples: [sample(-80, 1), sample(-40, 5), sample(-20, 2)])
        let reset = try XCTUnwrap(historical.measure(from: .distantPast, through: end, parentLog: nil))
        XCTAssertEqual(reset.lifetime, sample(0, 2).counts)
        XCTAssertEqual(reset.resets, 1)
    }

    func testLaterParentSamplesCannotEstablishTheForkBaseline() throws {
        // The parent exists, but its records before the fork are missing.
        let parent = TokenLog(samples: [sample(-10, 24)])
        let child = TokenLog(created: end.addingTimeInterval(-90), parent: "parent",
                             samples: [sample(-80, 15), sample(-30, 18), sample(-20, 19)])
        let result = try XCTUnwrap(child.measure(from: end.addingTimeInterval(-60), through: end, parentLog: parent))
        XCTAssertTrue(result.estimatedBaseline)
        XCTAssertEqual(result.lifetime, sample(0, 4).counts)
        XCTAssertEqual(result.period, sample(0, 4).counts)
        XCTAssertEqual(result.first, end.addingTimeInterval(-30))
    }

    func testOneIDOneCheckoutAndWeightedCacheRate() throws {
        let a = TokenSession(id: "a", cwd: main.root, tree: main, name: "相同名称", archived: true)
        let b = TokenSession(id: "b", cwd: linked.root, tree: linked, name: "相同名称", archived: false)
        let c = TokenSession(id: "c", cwd: linked.root, tree: linked, name: "缺失", archived: false)
        let report = try TokenReport(sessions: [a, b, c, a], logs: [
            "a": TokenLog(samples: [sample(-3700, 1, cache: 0), sample(-1, 2, cache: 0)]),
            "b": TokenLog(samples: [sample(-1, 3, cache: 30)])
        ], period: .hour, now: end)
        XCTAssertEqual(report.project.sessions.count, 3)
        XCTAssertEqual(report.project.covered, 2)
        XCTAssertEqual(report.project.measurement?.lifetime.total, 60)
        XCTAssertEqual(report.project.measurement?.period.total, 48)
        XCTAssertEqual(report.project.measurement?.period.cacheRate, 0.75)
        XCTAssertEqual(report.worktrees[main]?.measurement?.period.total, 12)
        XCTAssertEqual(report.worktrees[linked]?.measurement?.period.total, 36)
        XCTAssertEqual(report.worktrees[linked]?.covered, 1)
    }

    func testHistogramUsesAcceptedDeltasIncludingBothPeriodBoundaries() throws {
        let session = TokenSession(id: "a", cwd: main.root, tree: main, name: "调整布局", archived: false)
        let log = TokenLog(samples: [
            sample(-4000, 10), sample(-3600, 12), sample(-3300, 13), sample(-3200, 14, cache: 0),
            sample(-3100, 15), sample(-300, 1), sample(0, 3), sample(1, 100)
        ])
        let report = try TokenReport(sessions: [session, session], logs: ["a": log], period: .hour, now: end)
        let chart = report.timeline
        XCTAssertEqual(chart.values, [24, 36, 0, 0, 0, 0, 0, 0, 0, 0, 0, 36])
        XCTAssertEqual(chart.boundary(0), end.addingTimeInterval(-3600))
        XCTAssertEqual(chart.boundary(1), end.addingTimeInterval(-3300))
        XCTAssertEqual(chart.boundary(12), end)
        XCTAssertEqual(chart.values.reduce(0, +), report.project.measurement?.period.total)
        XCTAssertEqual(report.project.measurement?.resets, 1)
        XCTAssertEqual(report.project.measurement?.partial, true)
    }

    func testTimelineMatchesAllPeriodsForReplayedForksAndMultipleCheckouts() throws {
        let parent = TokenSession(id: "p", cwd: main.root, tree: main, name: "原会话", archived: true)
        let fork = TokenSession(id: "f", cwd: linked.root, tree: linked, name: "新会话", archived: false)
        let logs = [
            "p": TokenLog(samples: [sample(-4_000_000, 2), sample(-90_000, 5), sample(-800, 7), sample(-10, 12)]),
            "f": TokenLog(created: end.addingTimeInterval(-100), parent: "p",
                          samples: [sample(-90, 2), sample(-89, 5), sample(-88, 7), sample(-8, 9)])
        ]
        for period in TokenPeriod.allCases {
            let report = try TokenReport(sessions: [parent, fork, parent], logs: logs, period: period, now: end)
            let chart = report.timeline
            XCTAssertEqual(chart.end, end)
            XCTAssertEqual(chart.values.reduce(0, +), report.project.measurement?.period.total, period.rawValue)
            XCTAssertEqual(report.project.measurement?.lifetime.total, 14 * 12)
            if period == .all {
                XCTAssertEqual(chart.start, logs["p"]?.samples.first?.time)
                XCTAssertLessThanOrEqual(chart.values.count, 24)
            } else {
                XCTAssertEqual(chart.start, period.start(at: end))
            }
        }
    }

    func testTimelineDistinguishesZeroFromMissingDataAndRejectsOverflow() throws {
        let session = TokenSession(id: "a", cwd: main.root, tree: main, name: "新会话", archived: false)
        let missing = try TokenReport(sessions: [session], logs: [:], period: .all, now: end)
        XCTAssertNil(missing.project.measurement)
        XCTAssertEqual(missing.timeline.values, [0])
        let recorded = try TokenReport(sessions: [session], logs: ["a": TokenLog(samples: [sample(0, 0)])],
                                       period: .all, now: end)
        XCTAssertEqual(recorded.project.measurement?.period.total, 0)
        var chart = recorded.timeline
        try chart.record(end.addingTimeInterval(-1), total: 1)
        try chart.record(end.addingTimeInterval(1), total: 1)
        XCTAssertEqual(chart.values, [0])
        try chart.record(end, total: .max)
        XCTAssertThrowsError(try chart.record(end, total: 1))
        XCTAssertEqual(chart.values, [.max])
    }

    func testTodayKeepsHalfHourlyBoundariesAsTheLastColumnGrows() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 8 * 3600))
        let midnight = calendar.startOfDay(for: end)
        func chart(_ time: TimeInterval) -> TokenTimeline {
            TokenTimeline(period: .today, through: midnight.addingTimeInterval(time), earliest: nil, calendar: calendar)
        }
        let early = chart(12 * 3600 + 10)
        let late = chart(12 * 3600 + 2200)
        XCTAssertEqual(early.start, midnight)
        XCTAssertEqual(early.values.count, 25)
        XCTAssertEqual(late.values.count, 26)
        XCTAssertEqual(early.boundary(24), late.boundary(24))
        XCTAssertEqual(early.boundary(25), early.end)
        XCTAssertEqual(late.boundary(25), midnight.addingTimeInterval(12.5 * 3600))
        XCTAssertEqual(chart(0).values, [0])
    }

    func testTodayUsesLocalCalendarAndRollingWindowsUseRealHours() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 8 * 3600))
        XCTAssertEqual(TokenPeriod.today.start(at: end, calendar: calendar), calendar.startOfDay(for: end))
        XCTAssertEqual(end.timeIntervalSince(TokenPeriod.day.start(at: end)), 86_400)
        XCTAssertEqual(end.timeIntervalSince(TokenPeriod.week.start(at: end)), 604_800)
        XCTAssertEqual(end.timeIntervalSince(TokenPeriod.month.start(at: end)), 2_592_000)
        XCTAssertEqual(TokenPeriod.all.start(at: end), .distantPast)
    }
}
