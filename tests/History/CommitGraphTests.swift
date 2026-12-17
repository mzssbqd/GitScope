import Foundation
import XCTest

final class CommitGraphTests: XCTestCase {
    private func commit(_ id: String, _ parents: [String] = []) -> Commit {
        Commit(hash: id, parents: parents, author: "Fixture", date: Date(timeIntervalSince1970: 0), subject: id)
    }

    /// Replay every line independently. A line may join an existing lane only
    /// if both routes lead to exactly the same parent, including beyond the page.
    @discardableResult
    private func verify(_ commits: [Commit]) -> [CommitGraphRow] {
        let rows = CommitGraph.rows(for: commits)
        XCTAssertEqual(rows.map(\.id), commits.map(\.hash))
        var active: [Int: String] = [:]
        let width = rows.map(\.laneCount).max()
        for (index, row) in rows.enumerated() {
            XCTAssertEqual(row.incomingCount, active.count)
            XCTAssertEqual(row.hasIncoming, active.values.contains(row.id))
            if row.hasIncoming { XCTAssertEqual(active[row.column], row.id) }
            XCTAssertEqual(row.batchWidth, width)
            XCTAssertEqual(row.parentColumns.count, row.commit.parents.count)
            var next: [Int: String] = [:]
            for (lane, target) in active {
                if target == row.id {
                    XCTAssertNil(row.destination(of: lane))
                } else if let end = row.destination(of: lane) {
                    XCTAssertNil(next.updateValue(target, forKey: end))
                } else {
                    XCTFail("一条尚未到达父提交的车道丢失")
                }
            }
            for (end, hash) in zip(row.parentColumns, row.commit.parents) {
                if let known = next[end] { XCTAssertEqual(known, hash) }
                next[end] = hash
            }
            XCTAssertEqual(Set(next.keys), Set(0..<row.outgoingCount))
            XCTAssertEqual(Set(next.values).count, next.count)
            XCTAssertEqual(row.continuesBeyondPage, index == rows.count - 1 && !next.isEmpty)
            active = next
        }
        let missing = Set(commits.flatMap(\.parents)).subtracting(commits.map(\.hash))
        XCTAssertEqual(Set(active.values), missing)
        return rows
    }

    func testLinearAndDisconnectedRootsHaveNoInventedEdges() {
        XCTAssertTrue(verify([]).isEmpty)
        let rows = verify([commit("C", ["B"]), commit("B", ["A"]), commit("A"), commit("D")])
        XCTAssertEqual(rows.map(\.hasIncoming), [false, true, true, false])
        XCTAssertEqual(rows.map(\.parentColumns), [[0], [0], [], []])
        XCTAssertEqual(rows.map(\.batchWidth), [1, 1, 1, 1])
    }

    func testMergeAndBranchConvergeOnlyAtCommonAncestor() {
        let rows = verify([commit("M", ["A", "B"]), commit("B", ["X"]), commit("X", ["R"]),
                           commit("A", ["R"]), commit("R")])
        XCTAssertEqual(rows.map(\.column), [0, 1, 1, 0, 0])
        XCTAssertEqual(rows[0].parentColumns, [0, 1])
        XCTAssertEqual(rows[3].parentColumns, [0])
        XCTAssertEqual(rows[3].destination(of: 1), 0)
        XCTAssertEqual(rows.last?.outgoingCount, 0)
    }

    func testNestedMergeShiftsOnlyUnrelatedLanes() {
        let rows = verify([
            commit("M", ["A", "B", "C"]), commit("B", ["D", "E"]),
            commit("E", ["A", "R"]), commit("C", ["D"]), commit("A", ["D"]),
            commit("D", ["R"]), commit("R")
        ])
        XCTAssertEqual(rows[1].parentColumns, [1, 2])
        XCTAssertEqual(rows[1].destination(of: 0), 0)
        XCTAssertEqual(rows[1].destination(of: 2), 3)
        XCTAssertEqual(rows[2].parentColumns, [0, 2])
    }

    func testPageBoundaryPreservesPendingHashesAndLaneCoordinates() {
        let history = [commit("M", ["A", "B"]), commit("B", ["X"]), commit("X"), commit("A", ["R"]), commit("R")]
        let full = verify(history)
        for size in 1..<history.count {
            let prefix = verify(Array(history.prefix(size)))
            XCTAssertEqual(prefix.map(\.column), full.prefix(size).map(\.column))
            XCTAssertEqual(prefix.map(\.parentColumns), full.prefix(size).map(\.parentColumns))
            XCTAssertEqual(prefix.last?.continuesBeyondPage, true)
        }
        XCTAssertEqual(full.last?.continuesBeyondPage, false)
    }

    func testOctopusKeepsOffscreenBranchesDistinct() {
        let parents = (0..<14).map { "P\($0)" }
        let history = [commit("M", parents)] + parents.reversed().map { commit($0, ["R"]) } + [commit("R")]
        let rows = verify(history)
        XCTAssertEqual(rows.first?.parentColumns, Array(0..<parents.count))
        XCTAssertEqual(rows[1].column, parents.count - 1)
        XCTAssertEqual(rows.last?.batchWidth, parents.count)
    }

    func testManyInterleavedPendingAncestors() {
        let count = 512
        let history = (0..<count).map { index -> Commit in
            var parents = [index + 1]
            if index.isMultiple(of: 3) { parents.append(index + 3 + index % 7) }
            if index.isMultiple(of: 7) { parents.append(index + 30) }
            return commit(String(index), parents.filter { $0 < count }.map(String.init))
        }
        verify(history)
    }
}
