import Foundation

/// Cumulative counters. Cached input and reasoning output are subsets of input and output.
struct TokenCounts: Equatable, Hashable, Sendable, Decodable {
    var input: Int64 = 0
    var cached: Int64 = 0
    var output: Int64 = 0
    var reasoning: Int64 = 0
    var total: Int64 = 0

    enum CodingKeys: String, CodingKey {
        case input = "input_tokens"
        case cached = "cached_input_tokens"
        case output = "output_tokens"
        case reasoning = "reasoning_output_tokens"
        case total = "total_tokens"
    }

    var uncached: Int64 { input - cached }
    var cacheRate: Double? { input == 0 ? nil : Double(cached) / Double(input) }

    var valid: Bool {
        input >= 0 && output >= 0 && cached >= 0 && cached <= input &&
            reasoning >= 0 && reasoning <= output && input <= total && output == total - input
    }

    func subtracting(_ prior: Self) -> Self {
        Self(input: input - prior.input, cached: cached - prior.cached, output: output - prior.output,
             reasoning: reasoning - prior.reasoning, total: total - prior.total)
    }

    mutating func add(_ delta: Self) throws {
        guard delta.valid, total <= Int64.max - delta.total else { throw CodexReadError.invalid }
        input += delta.input
        cached += delta.cached
        output += delta.output
        reasoning += delta.reasoning
        total += delta.total
    }
}

enum TokenPeriod: String, CaseIterable, Sendable {
    case hour = "近 1 小时"
    case today = "今天"
    case day = "近 24 小时"
    case week = "近 7 天"
    case month = "近 30 天"
    case all = "全部记录"

    func start(at end: Date, calendar: Calendar = .current) -> Date {
        switch self {
        case .hour: return end.addingTimeInterval(-3600)
        case .today: return calendar.startOfDay(for: end)
        case .day: return end.addingTimeInterval(-86400)
        case .week: return end.addingTimeInterval(-7 * 86400)
        case .month: return end.addingTimeInterval(-30 * 86400)
        case .all: return .distantPast
        }
    }
}

struct TokenSession: Equatable, Identifiable, Sendable {
    let id: String
    let cwd: String
    let tree: Worktree
    let name: String
    let archived: Bool
}

struct TokenSample: Equatable, Sendable {
    let time: Date
    let counts: TokenCounts
}

/// One bounded histogram for the project, built from the same accepted deltas as its total.
/// A reading on the right boundary belongs to the final interval.
struct TokenTimeline: Equatable, Sendable {
    let start: Date
    let end: Date
    private let step: TimeInterval
    private(set) var values: [Int64]

    init(period: TokenPeriod, through end: Date, earliest: Date?, calendar: Calendar = .current) {
        self.end = end
        start = period == .all ? min(earliest ?? end, end) : period.start(at: end, calendar: calendar)
        let duration = end.timeIntervalSince(start)
        switch period {
        case .hour: step = 300
        case .day: step = 3600
        case .week: step = 12 * 3600
        case .month: step = 24 * 3600
        case .today:
            // Keep earlier columns fixed as the day progresses. Only the last bucket can be partial.
            step = duration <= 7200 ? 300 : duration <= 21600 ? 900 : 1800
        case .all:
            step = max(300, ceil(duration / 24 / 60) * 60)
        }
        values = Array(repeating: 0, count: max(1, Int(ceil(duration / step))))
    }

    func boundary(_ index: Int) -> Date {
        if index <= 0 { return start }
        if index >= values.count { return end }
        return start.addingTimeInterval(step * Double(index))
    }

    mutating func record(_ time: Date, total: Int64) throws {
        guard time >= start, time <= end, total > 0 else { return }
        let index = min(values.count - 1, Int(time.timeIntervalSince(start) / step))
        guard values[index] <= Int64.max - total else { throw CodexReadError.invalid }
        values[index] += total
    }
}

struct TokenLog: Sendable {
    var created: Date?
    var parent: String?
    var samples: [TokenSample] = []
    var partial = false

    /// Some forks copy the parent's events with new timestamps. Only compare parents
    /// already in this project's verified set. Never fetch a parent by an untrusted ID.
    func measure(from start: Date, through end: Date, parentLog: TokenLog?,
                 onDelta: (Date, Int64) throws -> Void = { _, _ in }) throws -> TokenMeasurement? {
        let eligible = samples.prefix { $0.time <= end }
        guard let first = eligible.first else { return nil }
        var result = TokenMeasurement(partial: partial)
        var inherited = 0
        if parent != nil {
            let cutoff = created ?? first.time
            let previous = parentLog?.samples.prefix { $0.time <= cutoff }
            let known = Set(previous?.map(\.counts) ?? [])
            inherited = eligible.prefix { $0.time < cutoff || known.contains($0.counts) }.count
            if inherited == 0, first.counts.total > 0 {
                // A component below the parent's last reading proves an independent start.
                // With no clear evidence, include only growth beyond the first reading.
                let shared = previous?.last?.counts
                // Later parent events cannot establish the value at fork time.
                if shared.map({ first.counts.subtracting($0).valid }) ?? true {
                    inherited = 1
                    result.estimatedBaseline = true
                }
            }
        }
        var prior = inherited == 0 ? TokenCounts() : eligible[inherited - 1].counts
        for sample in eligible.dropFirst(inherited) {
            var delta = sample.counts.subtracting(prior)
            if sample.counts.total < prior.total {
                delta = sample.counts
                result.resets += 1
            }
            guard delta.valid else {
                result.partial = true
                continue
            }
            prior = sample.counts
            try result.lifetime.add(delta)
            if sample.time >= start {
                try result.period.add(delta)
                try onDelta(sample.time, delta.total)
            }
            if result.first == nil { result.first = sample.time }
            result.last = sample.time
        }
        if result.first == nil, let last = eligible.last {
            result.first = last.time
            result.last = last.time
        }
        return result
    }
}

/// A nil measurement means there is no usable evidence. A measured zero is meaningful.
struct TokenMeasurement: Equatable, Sendable {
    var lifetime = TokenCounts()
    var period = TokenCounts()
    var first: Date?
    var last: Date?
    var resets = 0
    var estimatedBaseline = false
    var partial = false

    mutating func merge(_ other: Self) throws {
        try lifetime.add(other.lifetime)
        try period.add(other.period)
        if let start = other.first { first = min(first ?? start, start) }
        if let end = other.last { last = max(last ?? end, end) }
        resets += other.resets
        estimatedBaseline = estimatedBaseline || other.estimatedBaseline
        partial = partial || other.partial
    }
}

struct SessionTokens: Identifiable, Sendable {
    let session: TokenSession
    let measurement: TokenMeasurement?
    var id: String { session.id }
}

struct TokenGroup: Sendable {
    let sessions: [SessionTokens]
    let measurement: TokenMeasurement?
    let covered: Int

    init(_ sessions: [SessionTokens]) throws {
        self.sessions = sessions
        let observed = sessions.compactMap(\.measurement)
        covered = observed.count
        measurement = observed.isEmpty ? nil : try observed.reduce(into: TokenMeasurement()) {
            try $0.merge($1)
        }
    }
}

struct TokenReport: Sendable {
    let period: TokenPeriod
    let asOf: Date
    let project: TokenGroup
    let worktrees: [Worktree: TokenGroup]
    let timeline: TokenTimeline
    let incompleteScan: Bool

    init(sessions: [TokenSession], logs: [String: TokenLog], period: TokenPeriod, now: Date,
         incompleteScan: Bool = false) throws {
        self.period = period
        asOf = now
        self.incompleteScan = incompleteScan
        let start = period.start(at: now)
        let earliest = period == .all ? sessions.lazy.compactMap { logs[$0.id]?.samples.first?.time }.min() : nil
        var chart = TokenTimeline(period: period, through: now, earliest: earliest)
        var seen = Set<String>()
        var rows = [SessionTokens]()
        for session in sessions where seen.insert(session.id).inserted {
            try Task.checkCancellation()
            let log = logs[session.id]
            let measurement = try log?.measure(from: start, through: now, parentLog: log?.parent.flatMap { logs[$0] }) {
                try chart.record($0, total: $1)
            }
            rows.append(SessionTokens(session: session, measurement: measurement))
        }
        rows.sort {
            let left = $0.measurement?.last ?? .distantPast
            let right = $1.measurement?.last ?? .distantPast
            return left == right ? $0.id < $1.id : left > right
        }
        project = try TokenGroup(rows)
        timeline = chart
        worktrees = try Dictionary(grouping: rows, by: { $0.session.tree }).mapValues(TokenGroup.init)
    }
}
