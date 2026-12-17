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
}

enum CommitGraph {
    /// Input is the entire loaded prefix of git log --topo-order, newest first.
    static func rows(for commits: [Commit]) -> [CommitGraphRow] {
        var pending: [String] = []
        var rows: [CommitGraphRow] = []
        rows.reserveCapacity(commits.count)
        var width = 1

        for (index, commit) in commits.enumerated() {
            let incoming = pending.count
            let column = pending.firstIndex(of: commit.hash) ?? incoming
            if column < incoming { pending.remove(at: column) }

            // Keep the first fresh parent on the current lane. Existing targets
            // keep their lane identities even across merges and page boundaries.
            var insertion = column
            for parent in commit.parents where !pending.contains(parent) {
                pending.insert(parent, at: insertion)
                insertion += 1
            }
            let row = CommitGraphRow(
                commit: commit, column: column, incomingCount: incoming, outgoingCount: pending.count,
                parentColumns: commit.parents.map { pending.firstIndex(of: $0)! },
                continuesBeyondPage: index == commits.count - 1 && !pending.isEmpty
            )
            width = max(width, row.laneCount)
            rows.append(row)
        }
        for index in rows.indices { rows[index].batchWidth = width }
        return rows
    }
}
