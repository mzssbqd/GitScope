import Foundation

enum TokenSlice: Hashable, Sendable {
    case interval(Int)
    case day(Date)
    case hour(Date, Int)

    var day: Date? {
        switch self {
        case .interval: nil
        case .day(let date), .hour(let date, _): date
        }
    }
}

/// Calendar navigation is independent of the rolling range. A day is keyed by its
/// local midnight. The elapsed hour also distinguishes the two fall-back hours.
struct TokenCalendar: Sendable {
    let calendar: Calendar
    let now: Date

    func day(_ date: Date) -> Date { calendar.startOfDay(for: date) }

    func hours(on date: Date) -> [Date] {
        guard let interval = calendar.dateInterval(of: .day, for: date) else { return [] }
        return stride(from: interval.start, to: interval.end, by: 3600).map { $0 }
    }

    func days(inMonth month: Date) -> [Date] {
        guard let start = calendar.dateInterval(of: .month, for: month)?.start,
              let days = calendar.range(of: .day, in: .month, for: start) else { return [] }
        return days.compactMap { calendar.date(byAdding: .day, value: $0 - 1, to: start) }
    }

    func months(endingAt offset: Int, count: Int) -> [Date] {
        guard let current = calendar.dateInterval(of: .month, for: now)?.start else { return [] }
        return (0..<count).compactMap {
            calendar.date(byAdding: .month, value: $0 - count + 1 + offset, to: current)
        }
    }

    func weekday(_ date: Date) -> Int { (calendar.component(.weekday, from: date) + 5) % 7 }
}

/// Sparse counters let a day, an hour or a chart interval filter the same sessions
/// without reopening files. Only positive, accepted deltas occupy buckets.
struct TokenDistribution: Sendable {
    private var buckets: [TokenSlice: TokenCounts] = [:]

    subscript(_ slice: TokenSlice) -> TokenCounts {
        buckets[slice] ?? TokenCounts()
    }

    /// Summing only the hourly keys avoids counting the day and the chart totals again.
    func timeOfDay(in calendar: Calendar, days: ClosedRange<Date>? = nil) -> [Int64] {
        var values = Array(repeating: Int64(0), count: 24)
        for (key, counts) in buckets {
            guard case .hour(let day, let hour) = key, days?.contains(day) != false else { continue }
            let time = day.addingTimeInterval(Double(hour) * 3600)
            values[calendar.component(.hour, from: time)] += counts.total
        }
        return values
    }

    var activeDays: [Date] {
        buckets.keys.compactMap {
            if case .day(let date) = $0 { return date }
            return nil
        }
    }

    mutating func record(_ counts: TokenCounts, at date: Date, day: Date, interval: Int?) throws {
        let hour = Int(date.timeIntervalSince(day) / 3600)
        try buckets[.day(day), default: TokenCounts()].add(counts)
        try buckets[.hour(day, hour), default: TokenCounts()].add(counts)
        if let interval {
            try buckets[.interval(interval), default: TokenCounts()].add(counts)
        }
    }

    mutating func merge(_ other: Self) throws {
        for (key, counts) in other.buckets {
            try buckets[key, default: TokenCounts()].add(counts)
        }
    }
}

protocol TokenSeries {
    var measurement: TokenMeasurement? { get }
    var distribution: TokenDistribution { get }
}

extension TokenSeries {
    func measurement(in slice: TokenSlice?) -> TokenMeasurement? {
        guard var measurement else { return nil }
        if let slice { measurement.period = distribution[slice] }
        return measurement
    }

    /// Missing logs must remain distinguishable from measured zero in every slice.
    func counts(in slice: TokenSlice?) -> TokenCounts? {
        guard let measurement else { return nil }
        return slice.map { distribution[$0] } ?? measurement.period
    }
}

extension TokenReport {
    /// Omit days before a project's first local evidence, while keeping real gaps
    /// and the trailing quiet days visible on a stable axis.
    func visibleIntervals(for group: TokenGroup) -> Range<Int> {
        let all = timeline.values.indices
        guard period == .month, let first = group.measurement?.first, first > timeline.start,
              let index = all.last(where: { timeline.boundary($0) <= first }) else { return all }
        let from = min(index, max(0, all.count - 7))
        return from..<all.upperBound
    }
}
