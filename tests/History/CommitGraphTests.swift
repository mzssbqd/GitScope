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
            XCTAssertTrue((0..<8).contains(row.colorIndex))
            if row.hasIncoming {
                XCTAssertEqual(active[row.column], row.id)
                XCTAssertEqual(row.incomingColor(row.column), row.colorIndex)
            }
            if index > 0 {
                for lane in 0..<min(9, row.incomingCount) {
                    XCTAssertEqual(rows[index - 1].outgoingColor(lane), row.incomingColor(lane))
                }
            }
            XCTAssertEqual(row.batchWidth, width)
            XCTAssertEqual(row.parentColumns.count, row.commit.parents.count)
            var next: [Int: String] = [:]
            for (lane, target) in active {
                if target == row.id {
                    XCTAssertNil(row.destination(of: lane))
                } else if let end = row.destination(of: lane) {
                    XCTAssertNil(next.updateValue(target, forKey: end))
                    if min(lane, end) < 9 {
                        XCTAssertEqual(row.incomingColor(lane), row.outgoingColor(end))
                    }
                } else {
                    XCTFail("一条尚未到达父提交的车道丢失")
                }
            }
            for (offset, end) in row.parentColumns.enumerated() {
                let hash = row.commit.parents[offset]
                if offset == 0, next[end] == nil, end < 9 {
                    XCTAssertEqual(row.outgoingColor(end), row.colorIndex)
                }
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
        XCTAssertEqual(rows.map(\.colorIndex), [0, 0, 0, 0])
    }

    func testMergeAndBranchConvergeOnlyAtCommonAncestor() {
        let rows = verify([commit("M", ["A", "B"]), commit("B", ["X"]), commit("X", ["R"]),
                           commit("A", ["R"]), commit("R")])
        XCTAssertEqual(rows.map(\.column), [0, 1, 1, 0, 0])
        XCTAssertEqual(rows[0].parentColumns, [0, 1])
        XCTAssertEqual(rows[3].parentColumns, [0])
        XCTAssertEqual(rows[3].destination(of: 1), 0)
        XCTAssertEqual(rows.last?.outgoingCount, 0)
        // R was already pending on the side branch before A converged on it.
        XCTAssertEqual(rows.map(\.colorIndex), [0, 1, 1, 0, 1])
        XCTAssertEqual(rows[3].outgoingColor(0), rows[3].incomingColor(1))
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
        XCTAssertEqual(rows[1].outgoingColor(3), 2)
        XCTAssertEqual(rows[1].outgoingColor(2), 3)
        XCTAssertEqual(rows[2].outgoingColor(0), 0)
        XCTAssertNotEqual(rows[2].outgoingColor(2), rows[2].colorIndex)
    }

    func testRetiredColorReusedWithoutRecoloringShiftedBranches() {
        let rows = verify([commit("M", ["A", "B", "C"]), commit("B"),
                           commit("A", ["D", "E"]), commit("C", ["D"]),
                           commit("E", ["D"]), commit("D")])
        XCTAssertEqual(rows[1].incomingColor(2), 2)
        XCTAssertEqual(rows[1].outgoingColor(1), 2)
        XCTAssertEqual(rows[2].outgoingColor(2), 2)
        XCTAssertEqual(rows[2].outgoingColor(1), rows[1].colorIndex)
        XCTAssertEqual(rows.map(\.colorIndex), [0, 1, 0, 2, 1, 0])
    }

    func testNewLanesCanPushAnExistingFirstParentToTheRight() {
        let rows = verify([commit("M", ["A", "B", "C"]), commit("B", ["C", "D", "E"]),
                           commit("D", ["C"]), commit("E", ["C"]), commit("A", ["C"]), commit("C")])
        XCTAssertEqual(rows[1].parentColumns, [3, 1, 2])
        XCTAssertEqual(rows[1].outgoingColor(3), rows[1].incomingColor(2))
        XCTAssertEqual(rows.last?.colorIndex, 2)
    }

    func testPageBoundaryPreservesPendingHashesAndLaneCoordinates() {
        let history = [commit("M", ["A", "B"]), commit("B", ["X"]), commit("X"), commit("A", ["R"]), commit("R")]
        let full = verify(history)
        for size in 1..<history.count {
            let prefix = verify(Array(history.prefix(size)))
            XCTAssertEqual(prefix.map(\.column), full.prefix(size).map(\.column))
            XCTAssertEqual(prefix.map(\.parentColumns), full.prefix(size).map(\.parentColumns))
            XCTAssertEqual(prefix.map(\.colorIndex), full.prefix(size).map(\.colorIndex))
            for (partial, complete) in zip(prefix, full) {
                for column in 0..<partial.outgoingCount {
                    XCTAssertEqual(partial.outgoingColor(column), complete.outgoingColor(column))
                }
            }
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
        XCTAssertEqual((0..<8).map(rows[0].outgoingColor), Array(0..<8))
        XCTAssertTrue(rows.dropFirst().dropLast(2).allSatisfy { (1...7).contains($0.colorIndex) })
    }

    func testBranchKeepsColorAcrossClippingAndReentry() {
        let parents = (0..<32).map { "P\($0)" }
        let side = ["S0", "S1", "S2", "S3"]
        let commits = [commit("M", parents), commit("P0", side)]
            + side.map { commit($0) } + parents.dropFirst().map { commit($0) }
        let rows = verify(commits)
        XCTAssertEqual(rows[1].destination(of: 8), 11)
        XCTAssertEqual(rows[1].outgoingColor(11), rows[1].incomingColor(8))
        XCTAssertEqual(rows[4].destination(of: 9), 8)
        XCTAssertEqual(rows[4].outgoingColor(8), rows[1].incomingColor(8))
        XCTAssertEqual(rows[4].incomingColor(9), rows[4].outgoingColor(8))
        XCTAssertEqual(rows[13].colorIndex, rows[1].incomingColor(8))
    }

    func testLongLinearLayoutPerformance() {
        let count = 10_000
        let commits = (0..<count).map { commit(String($0), [String($0 + 1)]) }
        measure {
            let rows = CommitGraph.rows(for: commits)
            XCTAssertEqual(rows.count, count)
            XCTAssertEqual(rows.last?.colorIndex, 0)
            XCTAssertEqual(rows.last?.batchWidth, 1)
        }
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
