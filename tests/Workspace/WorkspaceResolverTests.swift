import Foundation
import XCTest

private actor WorkspaceTestProbe: WorkspaceProbing {
    private var trees: [String: Worktree] = [:]
    private var records: [String: [TreeListing]] = [:]
    private var failures: Set<String> = []
    private var probes: [String] = []
    private var delayedRoot: String?
    private var continuation: CheckedContinuation<Void, Never>?

    func register(_ tree: Worktree, locked: Bool = false, prunable: Bool = false) {
        trees[tree.root] = tree
        records[tree.root] = [TreeListing(path: tree.root, head: nil, branch: "main",
                                          locked: locked, prunable: prunable, bare: tree.isBare)]
    }

    func fail(_ path: String) { failures.insert(path) }
    func pause(_ path: String) { delayedRoot = path }
    func resume() { continuation?.resume(); continuation = nil }
    var paused: Bool { continuation != nil }
    var calls: [String] { probes }

    func probe(_ directory: String) async throws -> Worktree? {
        probes.append(directory)
        if delayedRoot == directory {
            delayedRoot = nil
            await withCheckedContinuation { continuation = $0 }
        }
        if failures.contains(directory) { throw WorkspaceIssue("没有读取权限 · \(directory)") }
        return trees.values
            .filter { directory == $0.root || directory.hasPrefix($0.root + "/") }
            .max { $0.root.count < $1.root.count }
    }

    func worktrees(_ tree: Worktree) async throws -> [TreeListing] { records[tree.root] ?? [] }
}

final class WorkspaceResolverTests: XCTestCase {
    private var root: URL!
    private var probe: WorkspaceTestProbe!
    private var resolver: WorkspaceResolver!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("GitScopeWorkspace-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        probe = WorkspaceTestProbe()
        resolver = WorkspaceResolver(probe: probe)
    }

    override func tearDownWithError() throws {
        if let root { try FileManager.default.removeItem(at: root) }
    }

    @discardableResult
    private func directory(_ name: String) throws -> String {
        let url = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }

    @discardableResult
    private func tree(_ name: String, linkedTo original: Worktree? = nil) async throws -> Worktree {
        let path = try directory(name)
        let gitDir: String
        if let original {
            gitDir = original.commonDir + "/worktrees/" + URL(fileURLWithPath: name).lastPathComponent
            try Data("gitdir: \(gitDir)\n".utf8).write(to: URL(fileURLWithPath: path + "/.git"))
        } else {
            gitDir = try directory(name + "/.git")
        }
        let tree = Worktree(root: path, gitDir: gitDir, commonDir: original?.commonDir ?? gitDir)
        await probe.register(tree)
        return tree
    }

    private func session(_ id: String = "a", profile: String = "owner-1", cwd: String? = nil,
                         attachments: [TreeAttachment] = []) -> LocalSession {
        LocalSession(key: SessionKey(profile: profile, id: id), cwd: cwd ?? root.path,
                     name: "同名会话", attachments: attachments)
    }

    private func selected(_ resolution: Resolution, file: StaticString = #filePath, line: UInt = #line) -> [Worktree] {
        guard case let .selected(trees, _) = resolution else {
            XCTFail("未能唯一确定 \(resolution)", file: file, line: line)
            return []
        }
        return trees
    }

    private func choose(_ resolution: Resolution, file: StaticString = #filePath, line: UInt = #line) -> [Worktree] {
        guard case let .choose(trees, _) = resolution else {
            XCTFail("应要求用户选择 \(resolution)", file: file, line: line)
            return []
        }
        return trees
    }

    func testSingleOwnerFromSubdirectoryAndNestedOptIn() async throws {
        let owner = try await tree("repo")
        let child = try await tree("repo/components/child")
        let cwd = try directory("repo/src")
        let result = try await resolver.resolve(session(cwd: cwd), binding: nil, options: .init(), force: false)
        XCTAssertEqual(selected(result), [owner])
        let standard = try await resolver.scan(owner.root, options: .init(), force: false)
        XCTAssertEqual(standard.trees, [owner])
        let expanded = try await resolver.scan(owner.root, options: ScanOptions(nested: true), force: false)
        XCTAssertEqual(expanded.trees, [owner, child])
    }

    func testScanDepthDependenciesExclusionsBareAndSymlinks() async throws {
        let a = try await tree("项目/a")
        let b = try await tree("项目/group/b", linkedTo: a)
        try await tree("项目/group/sub/too-deep")
        try await tree("Vendor/dep")
        try await tree("node_modules/dep")
        try await tree("dIsT/dep")
        try await tree("Excluded/dep")
        try await tree("项目/a/nested")
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("loop"), withDestinationURL: root)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("alias"), withDestinationURL: URL(fileURLWithPath: b.root))
        let barePath = try directory("local.git")
        try directory("local.git/objects")
        try directory("local.git/refs")
        try Data().write(to: root.appendingPathComponent("local.git/HEAD"))
        let bare = Worktree(root: barePath, gitDir: barePath, commonDir: barePath, isBare: true)
        await probe.register(bare)
        let result = try await resolver.scan(root.path, options: .init(excludedNames: ["excluded"]), force: true)
        XCTAssertEqual(result.warnings, [])
        XCTAssertEqual(result.trees, [bare, a, b])
        let calls = await probe.calls
        XCTAssertEqual(Set(calls), [root.path, a.root, b.root, barePath])
    }

    func testCacheOnlySharesCandidatesAndHonorsNewReposAndForce() async throws {
        let a = try await tree("group/a")
        let b = try await tree("group/b")
        let first = try await resolver.resolve(session("a"), binding: nil, options: .init(), force: false)
        let second = try await resolver.resolve(session("b"), binding: nil, options: .init(), force: false)
        XCTAssertEqual(choose(first), [a, b])
        XCTAssertEqual(choose(second), [a, b])
        let calls = await probe.calls
        XCTAssertEqual(calls.count, 3)
        let c = try await tree("group/c")
        let changed = try await resolver.scan(root.path, options: .init(), force: false)
        XCTAssertEqual(changed.trees, [a, b, c])
        let filtered = try await resolver.scan(root.path, options: .init(excludedNames: ["c"]), force: false)
        XCTAssertEqual(filtered.trees, [a, b])
        let before = await probe.calls.count
        _ = try await resolver.scan(root.path, options: .init(excludedNames: ["c"]), force: true)
        let after = await probe.calls.count
        XCTAssertEqual(after - before, 3)
    }

    func testPerSessionBindingAcrossRestartAndWrongOwner() async throws {
        let a = try await tree("a")
        let b = try await tree("b")
        let first = session("first")
        let second = session("second")
        let original = [SessionBinding(session: first, trees: [b]), SessionBinding(session: second, trees: [a, b])]
        let restored = try JSONDecoder().decode([SessionBinding].self, from: JSONEncoder().encode(original))
        let restarted = WorkspaceResolver(probe: probe)
        let selectedA = try await restarted.resolve(first, binding: restored[0], options: .init(), force: false)
        let selectedB = try await restarted.resolve(second, binding: restored[1], options: .init(), force: false)
        XCTAssertEqual(selected(selectedA), [b])
        XCTAssertEqual(selected(selectedB), [a, b])
        let other = session("first", profile: "different-owner")
        let wrong = try await restarted.resolve(other, binding: restored[0], options: .init(), force: false)
        XCTAssertEqual(choose(wrong), [a, b])
    }

    func testAttachmentConflictAndOriginalRootOnLinkedTree() async throws {
        let main = try await tree("project")
        let linked = try await tree("other", linkedTo: main)
        let attachment = TreeAttachment(root: linked.root, workspaceRoot: main.root)
        let ambiguous = session("one", cwd: main.root, attachments: [attachment])
        let result = try await resolver.resolve(ambiguous, binding: nil, options: .init(), force: false)
        XCTAssertEqual(choose(result), [main, linked])
        await probe.register(linked, locked: true)
        let clear = session("two", cwd: linked.root, attachments: [attachment])
        let verified = try await resolver.resolve(clear, binding: nil, options: .init(), force: false)
        XCTAssertEqual(selected(verified), [linked])
        if case let .selected(_, reason) = verified { XCTAssertTrue(reason.contains("已锁定")) }
        await probe.register(linked, prunable: true)
        let invalid = try await resolver.resolve(ambiguous, binding: nil, options: .init(), force: true)
        XCTAssertEqual(choose(invalid), [main])
    }

    func testStaleAttachmentCannotSilentlyFallBackAndCanBeAcknowledged() async throws {
        let main = try await tree("main")
        let missing = root.appendingPathComponent("missing").path
        let stale = session(cwd: main.root, attachments: [.init(root: missing, workspaceRoot: main.root)])
        let result = try await resolver.resolve(stale, binding: nil, options: .init(), force: false)
        XCTAssertEqual(choose(result), [main])
        if case let .choose(_, reason) = result { XCTAssertTrue(reason.contains(missing)) }
        let saved = SessionBinding(session: stale, trees: [main])
        let accepted = try await resolver.resolve(stale, binding: saved, options: .init(), force: false)
        XCTAssertEqual(selected(accepted), [main])
        let changed = try await resolver.resolve(session(cwd: main.root), binding: saved, options: .init(), force: false)
        XCTAssertEqual(choose(changed), [main])
    }

    func testEditingBindingKeepsExternalWorktreeCandidateWithoutChangingSelection() async throws {
        let main = try await tree("main")
        let other = try await tree("worktrees/linked", linkedTo: main)
        let current = session(cwd: main.root, attachments: [.init(root: other.root, workspaceRoot: main.root)])
        let binding = SessionBinding(session: current, trees: [main])
        let first = try await resolver.resolve(current, binding: binding, options: .init(), force: false)
        XCTAssertEqual(selected(first), [main])
        let result = try await resolver.scan(current, options: .init(), force: true)
        XCTAssertEqual(result.trees, [main, other])
        XCTAssertTrue(result.warnings.isEmpty)
        let restored = try await resolver.resolve(current, binding: binding, options: .init(), force: false)
        XCTAssertEqual(selected(restored), [main])
    }

    func testNewGitAncestorInvalidatesCachedSingleCandidate() async throws {
        let child = try await tree("project/group/child")
        let current = session(cwd: root.appendingPathComponent("project/group").path)
        let initial = try await resolver.resolve(current, binding: nil, options: .init(), force: false)
        XCTAssertEqual(selected(initial), [child])
        let parent = try await tree("project")
        let refreshed = try await resolver.resolve(current, binding: nil, options: .init(), force: false)
        XCTAssertEqual(choose(refreshed), [parent])
    }

    func testSymlinkGitMarkerIsNotReadOrCountedAsAUniqueCandidate() async throws {
        let valid = try await tree("valid")
        let unsafe = try directory("symlink")
        try FileManager.default.createSymbolicLink(atPath: unsafe + "/.git", withDestinationPath: valid.gitDir)
        let direct = try await resolver.scan(unsafe, options: .init(), force: true)
        XCTAssertTrue(direct.trees.isEmpty)
        XCTAssertFalse(direct.warnings.isEmpty)
        let discovered = try await resolver.resolve(session(), binding: nil, options: .init(), force: true)
        XCTAssertEqual(choose(discovered), [valid])
        let calls = await probe.calls
        XCTAssertFalse(calls.contains(unsafe))
    }

    func testChangedIdentityAndMovedWorkingDirectoryRequireConfirmation() async throws {
        let old = try await tree("a")
        let origin = session(cwd: old.root)
        let saved = SessionBinding(session: origin, trees: [old])
        let replacement = Worktree(root: old.root, gitDir: old.gitDir, commonDir: old.commonDir + "/new")
        await probe.register(replacement)
        let changed = try await resolver.resolve(origin, binding: saved, options: .init(), force: true)
        XCTAssertEqual(choose(changed), [replacement])
        let new = try await tree("b")
        let moved = try await resolver.resolve(session(cwd: new.root), binding: saved, options: .init(), force: false)
        XCTAssertEqual(choose(moved), [new])
        if case let .choose(_, reason) = moved { XCTAssertTrue(reason.contains(old.root)) }
    }

    func testAutomaticChoiceDisappearsAndExplicitClearResetsIt() async throws {
        let old = try await tree("old")
        let current = session()
        let found = try await resolver.resolve(current, binding: nil, options: .init(), force: false)
        XCTAssertEqual(selected(found), [old])
        try FileManager.default.removeItem(atPath: old.root)
        let new = try await tree("new")
        let changed = try await resolver.resolve(current, binding: nil, options: .init(), force: false)
        XCTAssertEqual(choose(changed), [new])
        await resolver.clear(current.key)
        let reset = try await resolver.resolve(current, binding: nil, options: .init(), force: true)
        XCTAssertEqual(selected(reset), [new])
    }

    func testSafetyBoundsSiblingPrefixAndExternalBinding() async throws {
        let inside = try await tree("area/a")
        let outside = try await tree("area-other/b")
        let folder = root.appendingPathComponent("area")
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("escape"),
                                                  withDestinationURL: URL(fileURLWithPath: outside.root))
        let options = ScanOptions(allowedRoots: [folder.path])
        for path in ["/", "/Volumes", FileManager.default.homeDirectoryForCurrentUser.path, "relative", root.path + "/invalid"] {
            let result = try await resolver.scan(path, options: .init(), force: true)
            XCTAssertTrue(result.trees.isEmpty)
            XCTAssertFalse(result.warnings.isEmpty)
        }
        for path in [outside.root, folder.appendingPathComponent("escape").path, root.path] {
            let result = try await resolver.scan(path, options: options, force: true)
            XCTAssertTrue(result.trees.isEmpty)
            XCTAssertFalse(result.warnings.isEmpty)
        }
        let current = session(cwd: folder.path)
        let manual = SessionBinding(session: current, trees: [outside])
        let restricted = try await resolver.resolve(current, binding: manual, options: options, force: false)
        XCTAssertEqual(choose(restricted), [inside])
        let calls = await probe.calls
        XCTAssertFalse(calls.contains(outside.root))
        let valid = try await resolver.resolve(current, binding: manual, options: .init(), force: false)
        XCTAssertEqual(selected(valid), [outside])
    }

    func testPartialScanAndUnconfirmedAttachment() async throws {
        let good = try await tree("group/good")
        let bad = try await tree("group/bad")
        await probe.fail(bad.root)
        let partial = try await resolver.resolve(session(cwd: root.appendingPathComponent("group").path),
                                                 binding: nil, options: .init(), force: false)
        XCTAssertEqual(choose(partial), [good])
        let plain = try directory("elsewhere")
        let orphan = session(cwd: plain, attachments: [.init(root: good.root, workspaceRoot: nil)])
        let result = try await resolver.resolve(orphan, binding: nil, options: .init(), force: false)
        XCTAssertEqual(choose(result), [good])
    }

    func testSupersededReadCannotPoisonSameSession() async throws {
        let slow = try await tree("slow")
        let fast = try await tree("fast")
        await probe.pause(slow.root)
        let old = session(cwd: slow.root)
        let current = session(cwd: fast.root)
        let worker = resolver!
        let pending = Task { try await worker.resolve(old, binding: nil, options: .init(), force: false) }
        for _ in 0..<500 {
            if await probe.paused { break }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        let paused = await probe.paused
        XCTAssertTrue(paused)
        let fresh = try await worker.resolve(current, binding: nil, options: .init(), force: true)
        await probe.resume()
        XCTAssertEqual(selected(fresh), [fast])
        do {
            _ = try await pending.value
            XCTFail("旧请求应当取消")
        } catch is CancellationError {}
        let repeated = try await worker.resolve(current, binding: nil, options: .init(), force: false)
        XCTAssertEqual(selected(repeated), [fast])
    }
}

extension WorkspaceResolverTests {
    private func fixtureGit(_ arguments: String...) throws {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        task.environment = [
            "HOME": root.path, "TMPDIR": root.path, "PATH": "/usr/bin:/bin",
            "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
            "GIT_TERMINAL_PROMPT": "0", "GIT_ALLOW_PROTOCOL": "", "LC_ALL": "C"
        ]
        task.arguments = ["-C", root.path, "-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false",
                          "-c", "user.name=Test", "-c", "user.email=gitscope@example.test"] + arguments
        task.standardInput = FileHandle.nullDevice
        let output = Pipe()
        task.standardOutput = output
        task.standardError = output
        try task.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        if task.terminationStatus != 0 { throw WorkspaceIssue(String(decoding: data, as: UTF8.self)) }
    }

    func testTemporaryGitTransferConflictDisappearanceAndNoFallback() async throws {
        let git = GitClient()
        let actual = WorkspaceResolver(git: git)
        let original = try directory("仓库 A")
        let linkedPath = root.appendingPathComponent("linked 01").path
        try fixtureGit("init", "-q", "-b", "main", original)
        try fixtureGit("-C", original, "commit", "-q", "--allow-empty", "-m", "start")
        try fixtureGit("-C", original, "worktree", "add", "-q", "-b", "feature", linkedPath)
        try fixtureGit("-C", original, "worktree", "lock", linkedPath)
        let mainProbe = try await git.probe(original)
        let linkedProbe = try await git.probe(linkedPath)
        let main = try XCTUnwrap(mainProbe)
        let linked = try XCTUnwrap(linkedProbe)
        XCTAssertEqual(main.commonDir, linked.commonDir)
        XCTAssertNotEqual(main.gitDir, linked.gitDir)
        XCTAssertTrue(linked.isLinked)
        let mainSnapshot = try await git.snapshot(main)
        let linkedSnapshot = try await git.snapshot(linked)
        XCTAssertEqual(mainSnapshot.branch, "main")
        XCTAssertEqual(linkedSnapshot.branch, "feature")

        let start = session("transfer", cwd: original)
        let initial = try await actual.resolve(start, binding: nil, options: .init(), force: true)
        XCTAssertEqual(selected(initial), [main])
        let attachment = TreeAttachment(root: linkedPath, workspaceRoot: original)
        let moved = session("transfer", cwd: linkedPath, attachments: [attachment])
        let transferred = try await actual.resolve(moved, binding: nil, options: .init(), force: true)
        XCTAssertEqual(selected(transferred), [linked])
        if case let .selected(_, reason) = transferred {
            XCTAssertTrue(reason.contains("移交"))
            XCTAssertTrue(reason.contains("锁定"))
        }
        let oldBinding = SessionBinding(session: start, trees: [main])
        let explicit = try await actual.resolve(moved, binding: oldBinding, options: .init(), force: true)
        XCTAssertEqual(choose(explicit), [linked])
        let conflicting = session("other", cwd: original, attachments: [attachment])
        let candidates = try await actual.resolve(conflicting, binding: nil, options: .init(), force: false)
        XCTAssertEqual(choose(candidates), [main, linked])

        let saved = SessionBinding(session: conflicting, trees: [linked])
        try FileManager.default.removeItem(atPath: linkedPath)
        let gone = try await actual.resolve(conflicting, binding: saved, options: .init(), force: true)
        XCTAssertEqual(choose(gone), [main])
        if case let .choose(_, reason) = gone { XCTAssertTrue(reason.contains(linkedPath)) }
        let returned = try await actual.resolve(start, binding: nil, options: .init(), force: true)
        XCTAssertEqual(choose(returned), [main])
    }

    func testTemporaryGitRecreatedAtSamePathAfterRestart() async throws {
        let git = GitClient()
        let path = try directory("same-path")
        try fixtureGit("init", "-q", "-b", "main", path)
        let before = try await git.probe(path)
        let old = try XCTUnwrap(before)
        let prior = SessionBinding(session: session(cwd: path), trees: [old])
        let restored = try JSONDecoder().decode(SessionBinding.self, from: JSONEncoder().encode(prior))
        try FileManager.default.moveItem(atPath: path + "/.git", toPath: root.appendingPathComponent("old-metadata").path)
        try fixtureGit("init", "-q", "-b", "main", path)
        let after = try await git.probe(path)
        let fresh = try XCTUnwrap(after)
        XCTAssertEqual(old.root, fresh.root)
        XCTAssertNotEqual(old.id, fresh.id)
        let restarted = WorkspaceResolver(git: git)
        let previous = try await restarted.resolve(session(cwd: path), binding: nil, options: .init(),
                                                   force: false, previousVisit: restored)
        XCTAssertEqual(choose(previous), [fresh])
        let pinned = try await restarted.resolve(session(cwd: path), binding: restored, options: .init(), force: true)
        XCTAssertEqual(choose(pinned), [fresh])
        let unrelated = try await restarted.resolve(session("different", cwd: path), binding: nil,
                                                    options: .init(), force: false, previousVisit: restored)
        XCTAssertEqual(selected(unrelated), [fresh])
    }

    func testRestrictedRootsAndExclusionsAlsoApplyToAttachmentsAndBindings() async throws {
        let first = try await tree("allowed/project")
        let forbidden = try await tree("allowed/Private/other")
        let outside = try await tree("outside")
        let restricted = ScanOptions(allowedRoots: [root.appendingPathComponent("allowed").path],
                                     excludedNames: ["private"])
        let active = session(cwd: first.root, attachments: [
            .init(root: forbidden.root, workspaceRoot: nil),
            .init(root: outside.root, workspaceRoot: nil)
        ])
        let attached = try await resolver.resolve(active, binding: nil, options: restricted, force: true)
        XCTAssertEqual(choose(attached), [first])
        let binding = SessionBinding(session: active, trees: [forbidden, outside])
        let saved = try await resolver.resolve(active, binding: binding, options: restricted, force: false)
        XCTAssertEqual(choose(saved), [first])
        let never = try await resolver.scan(first.root, options: .init(allowedRoots: [root.path + "/missing"]),
                                            force: true)
        XCTAssertTrue(never.trees.isEmpty)
        let calls = await probe.calls
        XCTAssertFalse(calls.contains(forbidden.root))
        XCTAssertFalse(calls.contains(outside.root))
    }
}
