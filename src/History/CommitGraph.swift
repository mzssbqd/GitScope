/// Each lane ends at exactly one pending parent. Several children can converge
/// on the same lane when their parent hashes agree.
struct CommitGraphRow: Identifiable, Equatable, Sendable {
    let commit: Commit
    let column: Int
    let incomingCount: Int
    let outgoingCount: Int
    /// Destination columns correspond to commit.parents in Git's original order.
    let parentColumns: [Int]
    let continuesBeyondPage: Bool
    let colorIndex: Int
    fileprivate let incomingColors: LaneColors
    fileprivate let outgoingColors: LaneColors
    fileprivate(set) var batchWidth = 1

    var id: String { commit.hash }
    var hasIncoming: Bool { column < incomingCount }
    var laneCount: Int { max(column + 1, outgoingCount) }

    /// Unrelated lanes pass through this row. Removing the current hash and
    /// inserting fresh parents shifts only the lanes to its right.
    func destination(of lane: Int) -> Int? {
        guard (0..<incomingCount).contains(lane), lane != column else { return nil }
        return lane < column ? lane : lane + outgoingCount - incomingCount
    }

    func incomingColor(_ lane: Int) -> Int {
        if lane == column { return colorIndex }
        if let color = incomingColors[lane] { return color }
        if let end = destination(of: lane), let color = outgoingColors[end] { return color }
        return LaneColors.overflow
    }

    func outgoingColor(_ lane: Int) -> Int {
        if let color = outgoingColors[lane] { return color }
        // A visible track can also move past the last displayed column.
        let origin = lane + incomingCount - outgoingCount
        if origin > column, let color = incomingColors[origin] { return color }
        return LaneColors.overflow
    }
}

fileprivate struct PendingLane {
    var target: String
    let color: Int
}

/// Nine displayed lanes fit in 27 bits, independent of the full history width.
fileprivate struct LaneColors: Equatable, Sendable {
    static let overflow = 7
    private var bits: UInt32 = 0

    init(_ lanes: [PendingLane]) {
        for index in 0..<min(lanes.count, 9) {
            bits |= UInt32(lanes[index].color) << (index * 3)
        }
    }

    subscript(_ lane: Int) -> Int? {
        guard (0..<9).contains(lane) else { return nil }
        return Int((bits >> (lane * 3)) & 7)
    }
}

enum CommitGraph {
    /// Keep zero for the main line. Reuse retired colors before sharing a color
    /// across branches in an unusually wide merge.
    private static func branchColor(uses: [Int], avoiding node: Int) -> Int {
        var best = node == 1 ? 2 : 1
        for color in 1..<uses.count where color != node {
            if uses[color] == 0 { return color }
            if uses[color] < uses[best] { best = color }
        }
        return best
    }

    /// Input is the entire loaded prefix of git log --topo-order, newest first.
    static func rows(for commits: [Commit]) -> [CommitGraphRow] {
        var pending: [PendingLane] = []
        var colors = LaneColors(pending)
        var uses = [Int](repeating: 0, count: 8)
        var rows: [CommitGraphRow] = []
        rows.reserveCapacity(commits.count)
        var width = 1

        for (index, commit) in commits.enumerated() {
            let incoming = pending.count
            let incomingColors = colors
            let column = pending.firstIndex { $0.target == commit.hash } ?? incoming
            let color = column < incoming ? pending[column].color
                : (incoming == 0 ? 0 : branchColor(uses: uses, avoiding: 0))
            var destinations: [Int] = []
            if column < incoming, commit.parents.count == 1, let parent = commit.parents.first,
               incoming == 1 || !pending.contains(where: { $0.target == parent }) {
                // Linear history only changes the target hash. Reuse both boundary colors.
                pending[column].target = parent
                destinations = [column]
            } else {
                if column < incoming {
                    pending.remove(at: column)
                    uses[color] -= 1
                }
                var insertion = column
                destinations.reserveCapacity(commit.parents.count)
                for (offset, parent) in commit.parents.enumerated() {
                    if let existing = pending.firstIndex(where: { $0.target == parent }) {
                        destinations.append(existing)
                        continue
                    }
                    let next = offset == 0 ? color : branchColor(uses: uses, avoiding: color)
                    pending.insert(PendingLane(target: parent, color: next), at: insertion)
                    // New lanes inserted to the left of an existing merge
                    // target move that target and its previously recorded edge.
                    for i in destinations.indices where destinations[i] >= insertion {
                        destinations[i] += 1
                    }
                    destinations.append(insertion)
                    uses[next] += 1
                    insertion += 1
                }
                colors = LaneColors(pending)
            }
            let row = CommitGraphRow(
                commit: commit, column: column, incomingCount: incoming, outgoingCount: pending.count,
                parentColumns: destinations, continuesBeyondPage: index == commits.count - 1 && !pending.isEmpty,
                colorIndex: color, incomingColors: incomingColors, outgoingColors: colors
            )
            width = max(width, row.laneCount)
            rows.append(row)
        }
        for index in rows.indices { rows[index].batchWidth = width }
        return rows
    }
}
