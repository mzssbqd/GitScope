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

    func testCalendarAndHourTotalsMatchTheAcceptedDeltasForEachScope() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 8 * 3600))
        let root = TokenSession(id: "main", cwd: main.root, tree: main, name: "原会话", archived: false)
        let child = TokenSession(id: "linked", cwd: linked.root, tree: linked, name: "派生", archived: true)
        let missing = TokenSession(id: "none", cwd: linked.root, tree: linked, name: "缺失", archived: false)
        let logs = [
            root.id: TokenLog(samples: [sample(-4_000_000, 2), sample(-7200, 5), sample(-3600, 7),
                                        sample(-90, 10), sample(-80, 11, cache: 0), sample(-60, 13), sample(0, 1)]),
            child.id: TokenLog(created: end.addingTimeInterval(-100), parent: root.id,
                               samples: [sample(-80, 2), sample(-79, 5), sample(-78, 7), sample(-40, 9),
                                         sample(1, 1000)])
        ]
        for period in TokenPeriod.allCases {
            let report = try TokenReport(sessions: [root, root, child, missing], logs: logs,
                                         period: period, now: end, calendar: calendar)
            XCTAssertEqual(report.project.measurement?.lifetime.total, 16 * 12)
            XCTAssertEqual(report.project.measurement?.resets, 1)
            XCTAssertEqual(report.project.measurement?.partial, true)
            XCTAssertEqual(report.project.covered, 2)
            for group in [report.project] + Array(report.worktrees.values) {
                let distribution = group.distribution
                var lifetime = TokenCounts()
                var ranged = TokenCounts()
                for day in distribution.activeDays {
                    let keys = report.dates.hours(on: day).indices.map { TokenSlice.hour(day, $0) }
                    let hourly = try keys.reduce(into: TokenCounts()) { try $0.add(distribution[$1]) }
                    XCTAssertEqual(hourly, group.counts(in: .day(day)))
                    try lifetime.add(hourly)
                    let ranking = UsageRanking(sessions: group.sessions, search: "", slice: .day(day))
                    XCTAssertEqual(ranking.ranked.compactMap(\.total).reduce(0, +), hourly.total)
                    if group.sessions.contains(where: { $0.id == missing.id }) {
                        XCTAssertNil(ranking.entry(missing.id)?.total)
                    }
                }
                for index in report.timeline.values.indices { try ranged.add(distribution[.interval(index)]) }
                XCTAssertEqual(lifetime, group.measurement?.lifetime)
                XCTAssertEqual(ranged, group.measurement?.period)
                XCTAssertEqual(distribution.timeOfDay(in: calendar).reduce(0, +), lifetime.total)
            }
        }
    }

    func testLocalMidnightSplitsTheRollingWindowAndCalendarKeepsFullDays() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 8 * 3600))
        let first = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 1)))
        let last = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 31)))
        let now = last.addingTimeInterval(8 * 3600)
        let session = TokenSession(id: "local", cwd: main.root, tree: main, name: "测试", archived: false)
        let log = TokenLog(samples: [first, first.addingTimeInterval(8 * 3600), last.addingTimeInterval(-1), last, now]
            .enumerated().map { TokenSample(time: $0.element, counts: sample(0, Int64($0.offset + 1)).counts) })
        let report = try TokenReport(sessions: [session], logs: [session.id: log], period: .month,
                                     now: now, calendar: calendar)
        XCTAssertEqual(report.timeline.values.count, 31)
        XCTAssertEqual(report.timeline.values.first, 12)
        XCTAssertEqual(report.timeline.values.last, 24)
        XCTAssertEqual(report.timeline.boundary(30), last)
        XCTAssertEqual(report.project.counts(in: .day(first))?.total, 24)
        XCTAssertEqual(report.project.counts(in: .day(last))?.total, 24)
        XCTAssertEqual(report.project.counts(in: .hour(last, 0))?.total, 12)
        XCTAssertEqual(report.project.counts(in: .hour(last, 8))?.total, 12)
        XCTAssertEqual(report.project.counts(in: .hour(last, 2))?.total, 0)
        XCTAssertEqual(report.project.measurement?.period.total, 48)
        XCTAssertEqual(report.project.measurement?.lifetime.total, 60)
    }

    func testCalendarAccountsForLeapDayAndRepeatedAutumnHour() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        func date(_ month: Int, _ day: Int) throws -> Date {
            try XCTUnwrap(calendar.date(from: DateComponents(year: 2024, month: month, day: day)))
        }
        let spring = try date(3, 10)
        let fall = try date(11, 3)
        let now = try date(11, 4)
        let dates = TokenCalendar(calendar: calendar, now: now)
        XCTAssertEqual(dates.hours(on: spring).count, 23)
        XCTAssertEqual(dates.hours(on: fall).count, 25)
        XCTAssertEqual(dates.weekday(now), 0)
        XCTAssertEqual(try dates.days(inMonth: date(2, 1)).count, 29)
        let first = fall.addingTimeInterval(1.5 * 3600)
        let second = fall.addingTimeInterval(2.5 * 3600)
        XCTAssertEqual(calendar.component(.hour, from: first), 1)
        XCTAssertEqual(calendar.component(.hour, from: second), 1)
        let session = TokenSession(id: "dst", cwd: main.root, tree: main, name: "本地时间", archived: false)
        let log = TokenLog(samples: [TokenSample(time: first, counts: sample(0, 3).counts),
                                     TokenSample(time: second, counts: sample(0, 5).counts)])
        let report = try TokenReport(sessions: [session], logs: [session.id: log], period: .week,
                                     now: now, calendar: calendar)
        let series = report.project
        XCTAssertEqual(series.counts(in: .hour(fall, 1))?.total, 36)
        XCTAssertEqual(series.counts(in: .hour(fall, 2))?.total, 24)
        XCTAssertEqual(series.counts(in: .day(fall))?.total, 60)
        XCTAssertEqual(series.distribution.timeOfDay(in: calendar)[1], 60)
        XCTAssertEqual(report.timeline.values.reduce(0, +), 60)
        XCTAssertEqual(report.timeline.values.last, 0)
        XCTAssertEqual(report.timeline.boundary(report.timeline.values.count - 2), fall)
    }

    func testCalendarPagingChangesTheHourProfileWithoutChangingThePeriod() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 8 * 3600))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2027, month: 1, day: 12, hour: 18)))
        let old = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 10, day: 31, hour: 9)))
        let current = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 11, day: 1, hour: 15)))
        let log = TokenLog(samples: [TokenSample(time: old, counts: sample(0, 2).counts),
                                     TokenSample(time: current, counts: sample(0, 5).counts),
                                     TokenSample(time: now, counts: sample(0, 9).counts)])
        let session = TokenSession(id: "dates", cwd: main.root, tree: main, name: "一月", archived: false)
        let report = try TokenReport(sessions: [session], logs: [session.id: log], period: .month,
                                     now: now, calendar: calendar)
        func profile(_ offset: Int) throws -> [Int64] {
            let grid = CalendarGrid(dates: report.dates, offset: offset, size: CGSize(width: 420, height: 142))
            let first = try XCTUnwrap(grid.marks.first?.id)
            let last = try XCTUnwrap(grid.marks.last?.id)
            return report.project.distribution.timeOfDay(in: calendar, days: first...last)
        }
        let previous = try profile(-3)
        let latest = try profile(0)
        XCTAssertEqual(previous[9], 24)
        XCTAssertEqual(latest[9], 0)
        XCTAssertEqual(latest[15], 36)
        XCTAssertEqual(latest[18], 48)
        XCTAssertEqual(previous.reduce(0, +) + latest.reduce(0, +), report.project.measurement?.lifetime.total)
        XCTAssertEqual(report.project.measurement?.period.total, 48)
        XCTAssertEqual(report.project.measurement(in: .day(report.dates.day(current)))?.period.total, 36)
        XCTAssertEqual(report.project.measurement(in: .day(report.dates.day(current)))?.lifetime.total, 108)
    }

    func testShortHistoryTrimsOnlyUnknownDaysAndRetainsZeroDays() throws {
        let session = TokenSession(id: "s", cwd: main.root, tree: main, name: "新增", archived: false)
        let log = TokenLog(samples: [sample(-2 * 86400, 1), sample(-30, 3)])
        let report = try TokenReport(sessions: [session], logs: ["s": log], period: .month, now: end)
        let visible = report.visibleIntervals(for: report.project)
        XCTAssertEqual(visible.count, 7)
        XCTAssertEqual(visible.upperBound, report.timeline.values.count)
        XCTAssertEqual(visible.map { report.project.distribution[.interval($0)].total }.reduce(0, +), 36)
        XCTAssertEqual(report.timeline.values[visible.upperBound - 2], 0)
    }
}

extension TokenUsageTests {
    func testOneSessionAcrossEightWorktreesBalancesEveryPeriodAndTimeSlice() throws {
        let trees = [main] + (1...7).map {
            Worktree(root: "/linked-\($0)", gitDir: "/main/.git/worktrees/\($0)", commonDir: main.commonDir)
        }
        let session = TokenSession(id: "shared", cwd: main.root, tree: main, name: "跨工作树", archived: false)
        let offsets: [Double] = [-40 * 86400, -14 * 86400, -3 * 86400, -86000, -4000, -3600, -60, -5]
        var samples = [TokenSample]()
        for (i, offset) in offsets.enumerated() {
            var reading = sample(offset, Int64(i + 1))
            reading.tree = trees[i]
            samples.append(reading)
        }
        // Return to the launch tree after a counter reset.
        samples.append(sample(0, 2))
        let logs = [session.id: TokenLog(samples: samples)]
        for period in TokenPeriod.allCases {
            let report = try TokenReport(sessions: [session, session], logs: logs, period: period, now: end)
            XCTAssertEqual(report.project.covered, 1)
            XCTAssertEqual(report.worktrees.count, trees.count)
            XCTAssertEqual(report.project.measurement?.lifetime.total, 120)
            XCTAssertEqual(report.worktrees[main]?.measurement?.resets, 1)
            for tree in trees {
                let group = try XCTUnwrap(report.worktrees[tree])
                XCTAssertEqual(group.sessions.map(\.id), [session.id])
                XCTAssertEqual(group.measurement?.lifetime.total, tree == main ? 36 : 12)
            }
            var slices = report.timeline.values.indices.map(TokenSlice.interval)
            for day in report.project.distribution.activeDays {
                slices.append(.day(day))
                slices += report.dates.hours(on: day).indices.map { .hour(day, $0) }
            }
            for slice in [nil] + slices.map(Optional.some) {
                let merged = try report.worktrees.values.reduce(into: TokenCounts()) { sum, group in
                    try sum.add(XCTUnwrap(group.counts(in: slice)))
                }
                XCTAssertEqual(merged, report.project.counts(in: slice), period.rawValue)
            }
        }
    }
}
