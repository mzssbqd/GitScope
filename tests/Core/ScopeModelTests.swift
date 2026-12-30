import XCTest

private actor StubDesktop: DesktopReadingSource {
    var reading: DesktopReading
    init(_ initial: DesktopReading) { reading = initial }
    func sample(force: Bool, verifyTitle: Bool) async -> DesktopReading { reading }
    var working = 0
    func workingSessions(in tree: Worktree, anchor: LocalSession, bindings: [SessionBinding]) async throws -> Int {
        working
    }
    func setWorking(_ count: Int) { working = count }
    func set(_ new: DesktopReading) { reading = new }
}

private struct ProbeFolders: WorkspaceProbing {
    var folders: [Worktree]
    func probe(_ directory: String) async throws -> Worktree? { folders.first(where: { $0.root == directory }) }
    func worktrees(_ tree: Worktree) async throws -> [TreeListing] { [] }
}

@MainActor
final class ScopeModelTests: XCTestCase {
    private func input(_ signal: DesktopSignal, front: Bool = true, running: Bool = true) -> DesktopReading {
        DesktopReading(window: WindowEvidence(running: running, frontmost: front),
                       observation: SessionObservation(signal: signal, verified: false, reason: "模拟信号"), duration: 0)
    }

    private func fixture() throws -> (ScopeModel, StubDesktop, LocalSession, LocalSession, Worktree, Worktree) {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: tmp) }
        func make(_ part: String) throws -> Worktree {
            let folder = tmp.appendingPathComponent(part)
            try FileManager.default.createDirectory(at: folder.appendingPathComponent(".git"), withIntermediateDirectories: true)
            let path = folder.resolvingSymlinksInPath().path
            return Worktree(root: path, gitDir: path + "/.git", commonDir: path + "/.git")
        }
        let a = try make("A"), b = try make("B")
        let s1 = LocalSession(key: SessionKey(profile: "unit", id: "1"), cwd: a.root, name: "同名", attachments: [])
        let s2 = LocalSession(key: SessionKey(profile: "unit", id: "2"), cwd: b.root, name: "同名", attachments: [])
        let reader = StubDesktop(input(.local(s1)))
        let probe = ProbeFolders(folders: [a, b])
        let coordinator = RefreshCoordinator { tree in
            // A deliberately refuses early cancellation, as a delayed child process might.
            if tree == a {
                await withCheckedContinuation { c in
                    DispatchQueue.global().asyncAfter(deadline: .now() + 0.085) { c.resume() }
                }
            }
            return GitSnapshot(tree: tree, branch: tree.name, head: "sample", upstream: .none,
                               files: [], stash: 0, commits: [])
        }
        let model = ScopeModel(store: LocalStore(directory: tmp.appendingPathComponent("settings")),
                               reader: reader, preferences: Preferences(nil),
                               resolver: WorkspaceResolver(probe: probe), coordinator: coordinator, watchEnabled: false)
        return (model, reader, s1, s2, a, b)
    }

    private func ready(_ condition: () -> Bool, line: UInt = #line) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("状态未在 2 秒内就绪", line: line)
    }

    func testConcurrentSessionWarningNeedsVisibleMenuAndClearsWhenActivityStops() async throws {
        let (model, reader, a, b, first, _) = try fixture()
        defer { model.stop() }
        await reader.setWorking(2)
        model.start()
        try await ready { model.focusedSnapshot(first) != nil }
        XCTAssertNil(model.concurrentSessionCount)
        model.menuPresented = true
        model.poll()
        try await ready { model.concurrentSessionCount == 2 }
        await reader.setWorking(1)
        try await ready { model.concurrentSessionCount == nil }
        await reader.setWorking(3)
        try await ready { model.concurrentSessionCount == 3 }
        model.menuPresented = false
        XCTAssertNil(model.concurrentSessionCount)
        model.menuPresented = true
        model.poll()
        try await ready { model.concurrentSessionCount == 3 }
        model.accept(input(.local(b)))
        XCTAssertNil(model.concurrentSessionCount)
        XCTAssertNotNil(model.library.visit(for: a.key))
    }

    func testSlowTargetCannotReplaceForegroundAndBrowsingIsIndependent() async throws {
        let (model, _, a, b, slow, fast) = try fixture()
        defer { model.stop() }
        model.accept(input(.local(a)))
        try await ready { model.loading.contains(slow) }
        model.accept(input(.local(b)))
        XCTAssertNil(model.focusedSnapshot(slow))
        try await ready { model.focusedSnapshot(fast) != nil }
        model.browse(slow)
        try await Task.sleep(for: .milliseconds(160))
        XCTAssertEqual(model.focus.targets, [fast])
        XCTAssertNil(model.focusedSnapshot(slow))
        XCTAssertEqual(model.browsing, slow)
        model.accept(input(.local(a), front: false))
        XCTAssertEqual(model.focus.targets, [fast])
        XCTAssertEqual(model.focus.mode, .last)
        model.accept(input(.local(a)))
        XCTAssertNil(model.focusedSnapshot(fast))
        try await ready { model.focusedSnapshot(slow) != nil }
        XCTAssertEqual(model.focus.mode, .recent)
        XCTAssertTrue(model.diagnostics.events.contains { $0.category == "首次状态" })
    }

    func testPinRetainsTreeAndUnpinReadsLatest() async throws {
        let (model, reader, a, b, first, second) = try fixture()
        defer { model.stop() }
        model.start()
        try await ready { model.focusedSnapshot(first) != nil }
        model.pin(first)
        try await ready { model.focusedSnapshot(first) != nil }
        await reader.set(input(.local(b)))
        model.accept(input(.local(b)))
        XCTAssertEqual(model.focus.mode, .fixed)
        XCTAssertEqual(model.focus.targets, [first])
        model.unpin()
        try await ready { model.focusedSnapshot(second) != nil }
        XCTAssertEqual(model.focus.session, b)
        model.accept(input(.uncertain("多个窗口")))
        XCTAssertEqual(model.focus.phase, .unavailable)
        model.accept(input(.local(a), front: false))
        XCTAssertNil(model.focus.session)
        XCTAssertTrue(model.focus.targets.isEmpty)
        model.accept(input(.inactive("已退出"), front: false, running: false))
        XCTAssertEqual(model.focus.phase, .inactive)
        model.accept(input(.local(a)))
        try await ready { model.focusedSnapshot(first) != nil }
    }

    func testInspectionDistinguishesReadableReposFromMatchingSessions() async throws {
        let (model, reader, a, b, _, second) = try fixture()
        defer { model.stop() }
        model.accept(input(.local(b)))
        try await ready { model.focusedSnapshot(second) != nil }
        await reader.set(input(.local(a), front: false))
        let stale = await model.inspect()
        XCTAssertEqual(stale.last?.ok, false)
        XCTAssertTrue(stale.last?.outcome.contains("上次选择不同") == true)
        XCTAssertEqual(model.focus.session, b)
        let moved = LocalSession(key: b.key, cwd: a.cwd, name: b.name, attachments: [])
        await reader.set(input(.local(moved)))
        let handoff = await model.inspect()
        XCTAssertEqual(handoff.last?.ok, false)
        XCTAssertTrue(handoff.last?.outcome.contains("附件已变化") == true)
        await reader.set(input(.local(b), front: false))
        let healthy = await model.inspect()
        XCTAssertEqual(healthy.last?.ok, true)
        model.pin(second)
        try await ready { model.focusedSnapshot(second) != nil }
        await reader.set(input(.local(a)))
        let pinned = await model.inspect()
        XCTAssertEqual(pinned.last?.ok, true)
        XCTAssertTrue(pinned.last?.outcome.contains("固定模式") == true)
    }

    func testInspectionRejectsASelectionChangedDuringGitRead() async throws {
        let (model, _, a, b, first, second) = try fixture()
        defer { model.stop() }
        model.accept(input(.local(a)))
        try await ready { model.focusedSnapshot(first) != nil }
        let task = Task { await model.inspect() }
        try await Task.sleep(for: .milliseconds(20))
        model.accept(input(.local(b)))
        try await ready { model.focusedSnapshot(second) != nil }
        let checks = await task.value
        XCTAssertEqual(checks.last?.ok, false)
        XCTAssertTrue(checks.last?.outcome.contains("检查期间") == true)
        XCTAssertNil(model.focusedSnapshot(first))
    }

    func testExplicitCandidateGroupsAndRestart() async throws {
        let (model, _, a, b, first, second) = try fixture()
        defer { model.stop() }
        let root = URL(fileURLWithPath: a.cwd).deletingLastPathComponent().path
        let parent = LocalSession(key: a.key, cwd: root, name: a.name, attachments: [])
        let other = LocalSession(key: b.key, cwd: root, name: b.name, attachments: [])
        model.accept(input(.local(parent)))
        try await ready { model.focus.phase == .choice }
        XCTAssertEqual(model.focus.candidates.count, 2)
        XCTAssertTrue(model.focus.targets.isEmpty)
        model.bind([first,second], key: parent.key)
        try await ready { model.confirmed.count == 2 }
        model.accept(input(.local(other)))
        try await ready { model.focus.phase == .choice }
        model.bind([second], key: other.key)
        try await ready { model.focusedSnapshot(second) != nil }
        XCTAssertNotNil(model.library.visit(for: parent.key))
        XCTAssertNil(model.concurrentSessionCount)
        model.store.flush()
        let reopened = try model.store.load()
        XCTAssertEqual(reopened.binding(for: a.key)?.trees, [first,second])
        XCTAssertEqual(reopened.binding(for: b.key)?.trees, [second])
        model.accept(input(.local(parent)))
        try await ready { model.confirmed.count == 2 }
        model.clearBinding(a.key)
        try await ready { model.focus.phase == .choice }
        XCTAssertEqual(model.library.bindings.map(\.key), [other.key])
    }

    func testSummaryGuardsIdentityAndAncestry() async throws {
        let (model, _, a, _, tree, _) = try fixture()
        defer { model.stop() }
        func value(_ branch: String, _ head: String) -> GitSnapshot {
            GitSnapshot(tree: tree, branch: branch, head: head, upstream: .none, files: [], stash: 0, commits: [])
        }
        let base = Visit(selection: SessionBinding(session: a, trees: [tree]), heads: [HeadReference(value("main", "a"))])
        let results = [
            await VisitSummary.compare(nil, with: value("main", "a")) { _,_,_ in nil },
            await VisitSummary.compare(base, with: value("main", "a")) { _,_,_ in nil },
            await VisitSummary.compare(base, with: value("other", "b")) { _,_,_ in nil },
            await VisitSummary.compare(base, with: value("main", "b")) { _,_,_ in nil },
            await VisitSummary.compare(base, with: value("main", "b")) { _,_,_ in 2 }
        ]
        XCTAssertEqual(results, [.first,.unchanged,.branchChanged,.rewritten,.added(2)])
    }

    func testDamagedConfigurationBlocksAutomaticLookupAndAllowsManualPin() async throws {
        let (model, reader, first, _, tree, _) = try fixture()
        model.stop()
        let saved = model.store.file
        try FileManager.default.createDirectory(at: saved.deletingLastPathComponent(), withIntermediateDirectories: true)
        let original = Data(#"{"version":77,"allowedRoots":["/different"]}"#.utf8)
        try original.write(to: saved)
        let active = ScopeModel(store: model.store, reader: reader, preferences: Preferences(nil),
                                resolver: model.resolver, coordinator: model.coordinator, watchEnabled: false)
        XCTAssertFalse(active.configurationReadable)
        active.accept(input(.local(first)))
        XCTAssertEqual(active.focus.phase, .unavailable)
        XCTAssertFalse(active.storeWarning?.isEmpty ?? true)
        XCTAssertNil(active.resolving)
        XCTAssertTrue(active.focus.targets.isEmpty)
        active.pin(tree)
        try await ready { active.focusedSnapshot(tree) != nil }
        active.stop()
        XCTAssertEqual(try Data(contentsOf: saved), original)
    }

    func testLargeStatusListsAreReleasedWhenLeavingTheirWorktree() throws {
        let (model, _, _, _, first, second) = try fixture()
        defer { model.stop() }
        let file = FileChange(rawPath: Data("a".utf8), index: ".", working: "M")
        model.focus = Focus(phase: .ready, mode: .recent, targets: [first])
        model.overviewVisible = true
        model.browsing = second
        for tree in [first, second] {
            model.snapshots[tree] = GitSnapshot(tree: tree, branch: "local", head: nil, upstream: .unborn,
                files: Array(repeating: file, count: 2048), stash: 0, commits: [])
        }
        model.trimSnapshots()
        XCTAssertEqual(model.snapshots.count, 2)
        model.setOverviewVisible(false)
        XCTAssertNil(model.snapshots[second])
        XCTAssertEqual(model.overviewStatus(second)?.fileCount, 2048)
        XCTAssertEqual(model.snapshots[first]?.files.count, 2048)
        model.reset(to: Focus(phase: .inactive, mode: .idle))
        XCTAssertTrue(model.snapshots.isEmpty)
    }

    func testAddingMultiRepositoryFolderRevealsChoicesWithoutPickingFirst() async throws {
        let (model, _, _, _, a, b) = try fixture()
        defer { model.stop() }
        model.focus = Focus(phase: .inactive, mode: .idle)
        model.setOverviewVisible(true)
        let parent = URL(fileURLWithPath: a.root).deletingLastPathComponent().path
        model.addProject(parent)
        try await ready { !model.scanning }
        XCTAssertNil(model.notice)
        XCTAssertTrue(model.showingSidebar)
        XCTAssertEqual(Set(model.knownTrees), [a, b])
        XCTAssertNil(model.browsing)
        XCTAssertTrue(model.focus.targets.isEmpty)
        model.showingSidebar = false
        model.addProject(b.root)
        try await ready { !model.scanning }
        XCTAssertEqual(model.browsing, b)
        XCTAssertTrue(model.showingSidebar)
        XCTAssertTrue(model.focus.targets.isEmpty)
    }

    func testBrowserOpensCommitGraphAndKeepsExplicitFileNavigation() throws {
        let (model, _, _, _, tree, other) = try fixture()
        defer { model.stop() }
        let browser = BrowserState()
        XCTAssertEqual(DetailPage.allCases, [.history, .usage, .changes])
        XCTAssertEqual(browser.page, .history)
        model.focus = Focus(phase: .ready, mode: .recent, targets: [tree])
        browser.selectInitial(model)
        XCTAssertEqual(model.browsing, tree)
        XCTAssertEqual(browser.page, .history)
        browser.select(other, model: model, page: .changes)
        XCTAssertEqual(browser.page, .changes)
        browser.select(tree, model: model)
        XCTAssertEqual(browser.page, .history)
    }

    func testSidebarExpandsTheCurrentRepositoryAndPreservesDisclosureAfterFiltering() throws {
        let (model, _, _, _, a, b) = try fixture()
        defer { model.stop() }
        let browser = BrowserState()
        XCTAssertTrue(browser.expanded(a.repositoryID, browsing: a))
        XCTAssertFalse(browser.expanded(b.repositoryID, browsing: a))
        browser.toggle(a.repositoryID, browsing: a)
        browser.toggle(b.repositoryID, browsing: a)
        XCTAssertFalse(browser.expanded(a.repositoryID, browsing: a))
        XCTAssertTrue(browser.expanded(b.repositoryID, browsing: a))
        browser.search = "topic"
        XCTAssertTrue(browser.expanded(a.repositoryID, browsing: a))
        browser.search = ""
        browser.filter = .conflicts
        XCTAssertTrue(browser.expanded(a.repositoryID, browsing: a))
        browser.filter = .all
        XCTAssertFalse(browser.expanded(a.repositoryID, browsing: a))
    }

    func testUsageDrillDownClearsTheSelectedSessionAtScopeBoundaries() throws {
        let (model, _, _, _, a, b) = try fixture()
        defer { model.stop() }
        let browser = BrowserState()
        browser.page = .usage
        let usage = browser.board.usage
        XCTAssertEqual(usage.period, .month)
        usage.open(a, sessionID: "first")
        usage.clear(keepingDisclosure: true)
        XCTAssertEqual(usage.tree, a)
        XCTAssertEqual(usage.selectedSessionID, "first")
        usage.showProject(byTree: true)
        XCTAssertTrue(usage.byTree)
        XCTAssertNil(usage.selectedSessionID)
        usage.open(a, sessionID: "first")
        usage.open(a)
        XCTAssertFalse(usage.byTree)
        XCTAssertNil(usage.selectedSessionID)
        usage.open(a, sessionID: "first")
        browser.select(b, model: model, page: .usage)
        XCTAssertNil(usage.tree)
        XCTAssertNil(usage.selectedSessionID)
        usage.open(b, sessionID: "other")
        usage.toggle(.day(Date()))
        browser.page = .history
        XCTAssertNil(usage.tree)
        XCTAssertNil(usage.selection)
        XCTAssertNil(usage.selectedSessionID)
    }

    func testChartSelectionAndBackNavigationRetainTheUnderlyingScope() {
        let usage = UsageBoard()
        let tree = Worktree(root: "/a", gitDir: "/a/.git", commonDir: "/a/.git")
        usage.toggle(.day(Date(timeIntervalSince1970: 1700000000)))
        usage.open(tree, sessionID: "s")
        XCTAssertTrue(usage.stepBack())
        XCTAssertNil(usage.selectedSessionID)
        XCTAssertEqual(usage.selection, .day(Date(timeIntervalSince1970: 1700000000)))
        XCTAssertTrue(usage.stepBack())
        XCTAssertNil(usage.selection)
        XCTAssertEqual(usage.tree, tree)
        XCTAssertTrue(usage.stepBack())
        XCTAssertNil(usage.tree)
        XCTAssertFalse(usage.stepBack())
        usage.toggle(.interval(1))
        usage.toggle(.interval(1))
        XCTAssertNil(usage.selection)
        usage.toggle(.day(Date()))
        usage.period = .today
        XCTAssertNil(usage.selection)
    }

    func testDrawerRevealsCurrentBranchesAndCanOpenAnEditorWithoutChangingTheFollowTarget() throws {
        let (model, _, _, _, a, _) = try fixture()
        defer { model.stop() }
        let browser = BrowserState()
        model.focus = Focus(phase: .ready, mode: .recent, targets: [a])
        browser.selectInitial(model)
        browser.page = .changes
        browser.toggle(a.repositoryID, browsing: a)
        browser.search = "hidden"
        browser.filter = .dirty
        browser.revealWorktrees(model)
        XCTAssertTrue(browser.expanded(a.repositoryID, browsing: a))
        XCTAssertTrue(model.showingSidebar)
        XCTAssertTrue(browser.search.isEmpty)
        XCTAssertEqual(browser.filter, .all)
        XCTAssertEqual(browser.page, .changes)
        XCTAssertNil(browser.board.usage.report)
        browser.showUsage(for: a, editorID: "one", model: model)
        XCTAssertEqual(browser.page, .usage)
        XCTAssertNil(browser.board.usage.tree)
        XCTAssertEqual(browser.board.usage.selectedSessionID, "one")
        XCTAssertEqual(model.browsing, a)
        XCTAssertFalse(browser.inspectingManually(model))
        XCTAssertEqual(model.focus.targets, [a])
    }

    func testMissingUsageReaderEndsLoadingWithARetryableError() async throws {
        let (model, _, _, _, a, _) = try fixture()
        defer { model.stop() }
        let usage = UsageBoard()
        let snapshot = GitSnapshot(tree: a, branch: "main", head: nil, upstream: .none, files: [], stash: 0, commits: [])
        let context = ActivityBoard.Request(snapshot: snapshot, model: model)
        await usage.observe(.init(trees: [a], period: .today, context: context), model: model)
        XCTAssertNil(usage.report)
        XCTAssertNotNil(usage.error)
        usage.clear()
        XCTAssertNil(usage.error)
    }

    func testBrowserDoesNotGuessAmbiguousSessionOrOverrideUserInspection() throws {
        let (model, _, _, _, a, b) = try fixture()
        defer { model.stop() }
        let browser = BrowserState()
        model.library.setProject(ProjectGroup(directory: b.root, trees: [b], nested: false))
        model.focus = Focus(phase: .inactive, mode: .idle)
        browser.selectInitial(model)
        XCTAssertNil(model.browsing, "A saved project is not evidence for the current session")
        model.focus = Focus(phase: .choice, mode: .recent, candidates: [a, b])
        browser.selectInitial(model)
        XCTAssertNil(model.browsing)
        model.focus = Focus(phase: .ready, mode: .recent, targets: [a])
        browser.selectInitial(model)
        XCTAssertEqual(model.browsing, a)
        browser.select(b, model: model, page: .history)
        browser.selectInitial(model)
        XCTAssertEqual(model.browsing, b)
        XCTAssertEqual(browser.page, .history)
        XCTAssertTrue(browser.inspectingManually(model))
        browser.follow(a, model: model)
        XCTAssertFalse(browser.inspectingManually(model))
        model.focus = Focus(phase: .choice, mode: .recent, candidates: [a, b])
        browser.selectInitial(model)
        XCTAssertNil(model.browsing)
        model.focus = Focus(phase: .ready, mode: .recent, targets: [b])
        browser.selectInitial(model)
        XCTAssertEqual(model.browsing, b)
        XCTAssertEqual(browser.page, .history)
        model.focus = Focus(phase: .ready, mode: .recent, targets: [a, b])
        browser.selectInitial(model)
        XCTAssertEqual(model.browsing, b)
        XCTAssertFalse(browser.inspectingManually(model))
        model.focus = Focus(phase: .inactive, mode: .idle)
        browser.selectInitial(model)
        XCTAssertNil(model.browsing)
    }

    func testOverviewKeepsBranchAndConflictCountsWhenFileListsAreEvicted() async throws {
        let (owner, reader, _, _, first, _) = try fixture()
        owner.stop()
        let trees = (0..<64).map { index -> Worktree in
            let root = first.root + "/project-\(index)"
            return Worktree(root: root, gitDir: root + "/.git", commonDir: root + "/.git")
        }
        let coordinator = RefreshCoordinator { tree in
            let conflict = FileChange(rawPath: Data("conflict.txt".utf8), index: "U", working: "U")
            let changed = FileChange(rawPath: Data("change.txt".utf8), index: ".", working: "M")
            return GitSnapshot(tree: tree, branch: tree.name, head: "sample", upstream: .none,
                               files: [conflict, changed], stash: 0, commits: [])
        }
        let model = ScopeModel(store: owner.store, reader: reader, preferences: Preferences(nil),
                               coordinator: coordinator, watchEnabled: false)
        defer { model.stop() }
        let group = ProjectGroup(directory: first.root, trees: trees, nested: false)
        model.library.setProject(group)
        model.validated.formUnion(trees)
        model.setOverviewVisible(true)
        XCTAssertTrue(model.loading.isEmpty)
        XCTAssertTrue(model.snapshots.isEmpty)
        model.showingSidebar = true
        XCTAssertEqual(model.loading.count, 64)
        try await ready { model.loading.isEmpty }
        XCTAssertEqual(model.snapshots.count, 48)
        XCTAssertEqual(model.compactStatus.count, 16)
        for tree in trees {
            XCTAssertEqual(model.overviewStatus(tree)?.fileCount, 2)
            XCTAssertEqual(model.overviewStatus(tree)?.conflicts, 1)
            XCTAssertEqual(model.overviewStatus(tree)?.branchLabel, tree.name)
        }
        let evicted = try XCTUnwrap(model.compactStatus.keys.first)
        XCTAssertNil(model.snapshots[evicted])
        XCTAssertNil(model.focusedSnapshot(evicted))
        model.browse(evicted)
        try await ready { model.snapshots[evicted]?.files.count == 2 }
        XCTAssertEqual(model.browsing, evicted)
        XCTAssertNil(model.compactStatus[evicted])
        model.showingSidebar = false
        XCTAssertEqual(model.snapshots.count, 8)
        XCTAssertEqual(model.compactStatus.count, 56)
        XCTAssertNotNil(model.snapshots[evicted])
        model.refreshOverview(force: true)
        XCTAssertEqual(model.loading, [evicted])
        model.showingSidebar = true
        model.refreshOverview(force: true)
        XCTAssertEqual(model.loading.count, 64)
        model.showingSidebar = false
        XCTAssertEqual(model.loading, [evicted])
        try await ready { model.loading.isEmpty }
        model.removeProject(group)
        XCTAssertTrue(model.compactStatus.isEmpty)
        XCTAssertTrue(model.snapshots.isEmpty)
    }

    func testInvalidatedPinAndExcludedProjectDoNotShowNumbers() async throws {
        let (model, _, first, _, tree, _) = try fixture()
        defer { model.stop() }
        model.accept(input(.local(first)))
        try await ready { model.focusedSnapshot(tree) != nil }
        model.pin(tree)
        try await ready { model.focusedSnapshot(tree) != nil }
        model.updateScope(roots: [], exclusions: ["a"])
        XCTAssertNil(model.focusedSnapshot(tree))
        XCTAssertEqual(model.focus.phase, .unavailable)
        XCTAssertFalse(model.knownTrees.contains(tree))
        XCTAssertEqual(MenuLabel.compose(model).title, "待确认")
        model.updateScope(roots: [], exclusions: [])
        try await ready { model.focusedSnapshot(tree) != nil }
        var replacement = tree
        replacement.repositoryIdentity = "different"
        model.pin(replacement)
        try await ready { model.focus.phase == .unavailable }
        XCTAssertNil(model.focusedSnapshot(tree))
        XCTAssertEqual(model.library.pinned, replacement)
    }

    func testMenuHidesOldCountsAndKeepsConflictsInNarrowModes() async throws {
        let (model, _, _, _, tree, other) = try fixture()
        defer { model.stop() }
        let title = "extremely-long-module-for-testing-dynamic-menu-width"
        let long = Worktree(root: tree.root + "/" + title, gitDir: tree.gitDir, commonDir: tree.commonDir)
        let sample = GitSnapshot(tree: long, branch: "feature/important-long-description", head: "123",
                                 upstream: .tracking(name: "origin/main", ahead: 2, behind: 3),
                                 files: [FileChange(rawPath: Data([97]), index: "U", working: "U")],
                                 stash: 0, commits: [])
        model.snapshots[long] = sample
        model.focus = Focus(phase: .ready, mode: .recent, targets: [long], reason: "确认")
        XCTAssertFalse(MenuLabel.compose(model).title.contains("•1"))
        model.confirmed = [long]
        model.preferences.density = .full
        let compact = MenuLabel.compose(model, width: 75)
        XCTAssertTrue(compact.title.contains("!1"))
        XCTAssertFalse(compact.title.contains("feature/"))
        XCTAssertEqual(compact.symbol, "exclamationmark.triangle.fill")
        XCTAssertTrue(compact.help.contains(long.root))
        model.preferences.density = .icon
        let icon = MenuLabel.compose(model)
        XCTAssertTrue(icon.title.isEmpty)
        XCTAssertEqual(icon.symbol, "exclamationmark.triangle.fill")
        model.preferences.density = .compact
        model.focus = Focus(phase: .choice, candidates: [long, other], reason: "候选")
        let choices = MenuLabel.compose(model)
        XCTAssertEqual(choices.title, "2 个候选仓库")
        XCTAssertFalse(choices.title.contains("!"))
        model.focus = Focus(phase: .identifying)
        XCTAssertEqual(MenuLabel.compose(model).title, "识别中")
    }
}
