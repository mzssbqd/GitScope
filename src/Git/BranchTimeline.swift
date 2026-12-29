import Foundation

/// A checkout can change branches during a single Codex turn. An edit predating
/// the retained HEAD log has a known worktree but no reliable branch.
enum ActivityBranch: Hashable, Sendable {
    case named(String)
    case detached
    case unknown

    init(_ branch: String?) {
        self = branch.map(Self.named) ?? .detached
    }
}

struct BranchTimeline: Equatable, Sendable {
    private struct Interval: Equatable, Sendable {
        let start: Int64
        let branch: ActivityBranch
    }

    private var intervals: [Interval] = []
    private var transitions = Set<Int64>()

    init() {}

    /// Git writes the HEAD reflog in seconds. Work backwards from a verified
    /// checkout, keeping the exact second of any switch unassigned.
    init(log: Data, head: String, current: ActivityBranch) {
        let fields = log.split(separator: 0, omittingEmptySubsequences: false)
        guard fields.last?.isEmpty == true, fields.count % 3 == 1,
              fields.first?.elementsEqual(head.utf8) == true else { return }
        var branch = current
        var oldest: Int64?
        for offset in stride(from: 0, to: fields.count - 1, by: 3) {
            let selector = fields[offset + 1]
            guard selector.starts(with: "HEAD@{".utf8), selector.last == 125,
                  let time = Int64(String(decoding: selector.dropFirst(6).dropLast(), as: UTF8.self)),
                  time > 0, time <= oldest ?? Int64.max else {
                self = Self()
                return
            }
            oldest = time
            let message = String(decoding: fields[offset + 2], as: UTF8.self)
            let previous: ActivityBranch
            if message.hasPrefix("checkout: moving from ") {
                let parts = message.dropFirst("checkout: moving from ".count).components(separatedBy: " to ")
                guard parts.count == 2 else { break }
                previous = Self.source(parts[0])
            } else if message.lowercased().hasPrefix("branch: renamed refs/heads/") {
                let parts = message.dropFirst("branch: renamed refs/heads/".count)
                    .components(separatedBy: " to refs/heads/")
                guard parts.count == 2 else { break }
                previous = .named(parts[0])
            } else if message.hasPrefix("rebase") || message.hasPrefix("bisect:") ||
                        message.hasPrefix("checkout:") || message.lowercased().hasPrefix("branch:") {
                previous = .unknown
            } else {
                continue
            }
            intervals.append(Interval(start: time, branch: branch))
            transitions.insert(time)
            branch = previous
        }
        if let oldest { intervals.append(Interval(start: oldest, branch: branch)) }
    }

    private static func source(_ name: String) -> ActivityBranch {
        if GitParser.validHash(name) { return .detached }
        guard !name.isEmpty, name != "HEAD", !name.contains(" "), !name.contains("~"), !name.contains("^")
        else { return .unknown }
        return .named(name)
    }

    func branch(at milliseconds: Int64, through completion: Int64? = nil) -> ActivityBranch {
        let second = milliseconds / 1_000
        let last = (completion ?? milliseconds) / 1_000
        guard second <= last, !transitions.contains(second),
              second == last || !transitions.contains(where: { $0 > second && $0 <= last })
        else { return .unknown }
        return intervals.first { $0.start <= second }?.branch ?? .unknown
    }
}
