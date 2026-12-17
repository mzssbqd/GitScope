import XCTest

private actor ControlledReads {
    var active = 0
    var maximum = 0
    var order: [String] = []
    func read(_ tree: Worktree) async throws -> GitSnapshot {
        active += 1
        maximum = max(maximum, active)
        order.append(tree.root)
        defer { active -= 1 }
        try await Task.sleep(for: .milliseconds(80))
        return GitSnapshot(tree: tree, branch: "main", head: nil, upstream: .unborn, files: [], stash: 0, commits: [])
    }
}

final class RefreshTests: XCTestCase {
    private func tree(_ label: String) -> Worktree {
        Worktree(root: "/" + label, gitDir: "/repo/.git/" + label, commonDir: "/repo/.git")
    }

    func testOldResultsCannotWinEvenAfterAtoBtoA() {
        var ledger = RequestLedger()
        let a = tree("A"), b = tree("B")
        let oldA = ledger.begin(a)
        ledger.nextSelection()
        let oldB = ledger.begin(b)
        ledger.nextSelection()
        let preemptedA = ledger.begin(a)
        let newA = ledger.begin(a)
        XCTAssertFalse(ledger.accept(oldB, tree: b))
        XCTAssertFalse(ledger.accept(oldA, tree: a))
        XCTAssertFalse(ledger.accept(preemptedA, tree: a))
        XCTAssertFalse(ledger.accept(newA, tree: b))
        XCTAssertTrue(ledger.accept(newA, tree: a))
        XCTAssertFalse(ledger.accept(newA, tree: a))
    }

    func testSharedJobSurvivesCancelledSubscriberAndIsCachedByTree() async throws {
        let reader = ControlledReads()
        let coordinator = RefreshCoordinator { try await reader.read($0) }
        let a = tree("A")
        let first = Task { try await coordinator.snapshot(a, priority: false) }
        let second = Task { try await coordinator.snapshot(a, priority: true) }
        try await Task.sleep(for: .milliseconds(25))
        first.cancel()
        do {
            _ = try await first.value
            XCTFail("Cancelled subscriber resumed successfully")
        } catch is CancellationError {}
        let latest = try await second.value
        let cached = try await coordinator.snapshot(a, priority: true, validFor: 3)
        XCTAssertEqual(latest.readAt, cached.readAt)
        _ = try await coordinator.snapshot(tree("B"), priority: true, validFor: 3)
        await coordinator.invalidate(a)
        _ = try await coordinator.snapshot(a, priority: true, validFor: 3)
        let order = await reader.order
        XCTAssertEqual(order, ["/A", "/B", "/A"])
    }

    func testBoundedJobsAndForegroundOvertakesQueue() async throws {
        let reader = ControlledReads()
        let coordinator = RefreshCoordinator { try await reader.read($0) }
        let first = ["A", "B"].map { item in
            let target = tree(item)
            return Task { try await coordinator.snapshot(target, priority: false) }
        }
        try await Task.sleep(for: .milliseconds(20))
        let remaining = ["C", "D", "E"].map { item in
            let target = tree(item)
            return Task { try await coordinator.snapshot(target, priority: item == "E") }
        }
        for request in first + remaining { _ = try await request.value }
        let maximum = await reader.maximum
        let order = await reader.order
        XCTAssertEqual(maximum, 2)
        XCTAssertEqual(order[2], "/E")
    }

    func testCrossTreeSnapshotIsRejected() async throws {
        let unrelated = tree("B")
        let coordinator = RefreshCoordinator { _ in
            GitSnapshot(tree: unrelated, branch: "other", head: nil, upstream: .unborn, files: [], stash: 0, commits: [])
        }
        do {
            _ = try await coordinator.snapshot(tree("A"), priority: true)
            XCTFail("Mismatched snapshot published")
        } catch RefreshError.mismatchedTree {}
    }
}
