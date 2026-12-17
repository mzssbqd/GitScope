import Foundation
import XCTest

@MainActor
final class RepositoryEventsTests: XCTestCase {
    private func tree(_ path: String) -> Worktree {
        Worktree(root: path, gitDir: path + "/.git", commonDir: path + "/.git")
    }

    private func linked(_ path: String, main: Worktree, name: String) -> Worktree {
        Worktree(root: path, gitDir: main.commonDir + "/worktrees/" + name, commonDir: main.commonDir)
    }

    func testDirectoryBoundariesAndPrivateMetadata() {
        let main = tree("/tmp/project")
        let sibling = tree("/tmp/project-2")
        let first = linked("/tmp/first", main: main, name: "first")
        let second = linked("/tmp/second", main: main, name: "second")
        let index = RepositoryWatchIndex([main, sibling, first, second])
        XCTAssertEqual(index.affected(by: "/private/tmp/project/src/ui/"), [main])
        XCTAssertEqual(index.affected(by: "/tmp/project-2"), [sibling])
        XCTAssertEqual(index.affected(by: "/tmp/project-unrelated"), [])
        XCTAssertEqual(index.affected(by: "/tmp/first/code"), [first])
        XCTAssertEqual(index.affected(by: second.gitDir + "/logs"), [second])
        XCTAssertEqual(index.affected(by: main.commonDir + "/refs/heads"), [main, first, second])
        XCTAssertEqual(index.affected(by: main.commonDir + "/refs/remotes/origin"), [main, first, second])
        XCTAssertEqual(index.affected(by: main.commonDir), [main, first, second])
    }

    func testNestedRepositoriesAndDirectoryAlias() {
        let root = tree("/var/folders/demo/root")
        let nested = Worktree(root: root.root + "/deps/sub", gitDir: root.gitDir + "/modules/sub",
                              commonDir: root.gitDir + "/modules/sub")
        let index = RepositoryWatchIndex([root, nested])
        XCTAssertEqual(index.affected(by: "/private/var/folders/demo/root/deps/sub/src"), [root, nested])
        XCTAssertEqual(index.affected(by: nested.gitDir + "/refs"), [root, nested])
        XCTAssertEqual(index.affected(by: root.root + "/deps/submarine"), [root])
    }

    func testRealEventsCoalesceAndDoNotRefreshAnUnrelatedRepository() async throws {
        let (main, other, detached) = try fixtures()
        let events = RepositoryEvents()
        defer { events.stop() }
        var updates: [RepositoryChange] = []
        guard events.follow([main, other, detached], changed: { updates.append($0) }) else {
            throw XCTSkip("测试进程无法启动本机目录监听。")
        }
        try touch((0..<20).map { main.root + "/file-\($0)" })
        try await waitForUpdate { !updates.isEmpty }
        XCTAssertEqual(updates, [.refresh([main])])
        updates.removeAll()
        try touch([main.commonDir + "/refs/heads/first"])
        try await waitForUpdate { !updates.isEmpty }
        XCTAssertEqual(updates, [.refresh([main, detached])])
    }

    func testChangingTargetsDropsQueuedEventsAndReleasesTheStream() async throws {
        let (main, other, _) = try fixtures()
        var updates: [RepositoryChange] = []
        weak var released: RepositoryEvents?
        do {
            let events = RepositoryEvents()
            released = events
            guard events.follow([main], changed: { updates.append($0) }) else {
                throw XCTSkip("测试进程无法启动本机目录监听。")
            }
            try touch([main.root + "/old"])
            XCTAssertTrue(events.follow([other], changed: { updates.append($0) }))
            try touch([other.root + "/new"])
            try await waitForUpdate { !updates.isEmpty }
            XCTAssertEqual(updates, [.refresh([other])])
            events.stop()
            try touch([other.root + "/after-stop"])
        }
        XCTAssertNil(released)
        try await Task.sleep(for: .milliseconds(450))
        XCTAssertEqual(updates, [.refresh([other])])
    }

    private func waitForUpdate(_ ready: () -> Bool) async throws {
        for _ in 0..<150 {
            if ready() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("没有收到 FSEvents 目录变更通知")
    }

    private func fixtures() throws -> (Worktree, Worktree, Worktree) {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("GitScopeEvents-\(UUID())", isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let main = tree(root.path + "/主仓库")
        let other = tree(root.path + "/无关仓库")
        let detached = linked(root.path + "/独立工作树", main: main, name: "worktree")
        for path in [main.gitDir + "/refs/heads", other.gitDir, detached.root, detached.gitDir] {
            try manager.createDirectory(atPath: path, withIntermediateDirectories: true)
        }
        return (main, other, detached)
    }

    /// The production stream ignores writes from its own process.
    private func touch(_ paths: [String]) throws {
        let writer = Process()
        writer.executableURL = URL(fileURLWithPath: "/usr/bin/touch")
        writer.arguments = paths
        try writer.run()
        writer.waitUntilExit()
        XCTAssertEqual(writer.terminationStatus, 0)
    }
}
