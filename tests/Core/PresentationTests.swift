import XCTest
import SwiftUI
import ServiceManagement

@MainActor private final class LoginStub: LoginService {
    var status: SMAppService.Status = .notRegistered
    var denied = false
    var changes = 0
    func register() throws {
        changes += 1
        if denied { throw CocoaError(.fileWriteNoPermission) }
        status = .requiresApproval
    }
    func unregister() async throws { changes += 1; status = .notRegistered }
}

final class PresentationTests: XCTestCase {
    @MainActor
    func testPresenceUsesIndependentSwitchesAndSupportsRecoveryFromBothHidden() {
        let settings = Preferences(nil)
        var applied = [AppPresence]()
        settings.onPresenceChange = { applied.append($0) }
        XCTAssertTrue(settings.presence.menuBar)
        XCTAssertTrue(settings.presence.dock)
        settings.presence.menuBar = false
        XCTAssertEqual(settings.presence, AppPresence(menuBar: false, dock: true))
        settings.presence.dock = false
        XCTAssertTrue(settings.presence.bothHidden)
        settings.presence.menuBar = true
        XCTAssertEqual(settings.presence, AppPresence(menuBar: true, dock: false))
        settings.presence = AppPresence()
        settings.presence = AppPresence()
        XCTAssertEqual(applied.count, 4)
        XCTAssertEqual(applied.last, AppPresence())
    }
    @MainActor
    func testLoginRequiresAnExplicitActionAndReportsApprovalOrDenial() async {
        let stub = LoginStub()
        let control = LoginController(stub)
        XCTAssertFalse(control.enabled)
        control.refresh()
        await control.set(false)
        XCTAssertEqual(stub.changes, 0)
        await control.set(true)
        XCTAssertTrue(control.enabled)
        XCTAssertEqual(control.status, .requiresApproval)
        stub.status = .enabled
        control.refresh()
        XCTAssertTrue(control.enabled)
        await control.set(false)
        XCTAssertFalse(control.enabled)
        stub.denied = true
        await control.set(true)
        XCTAssertFalse(control.enabled)
        XCTAssertNotNil(control.error)
        XCTAssertEqual(stub.changes, 3)
    }

    @MainActor
    func testGraphSearchKeepsParentEdgesAndReleasesDetailsOnScopeChange() {
        let graph = HistoryReader()
        let first = Commit(hash: "aa124ab32", parents: ["bb34"], author: "Sonny", date: .now,
                           subject: "feat: 调整界面", refs: ["refs/heads/feature/历史图"])
        let second = Commit(hash: "bb34", parents: [], author: "Sonny", date: .now, subject: "init")
        let original = CommitGraph.rows(for: [first, second])
        graph.rows = original
        for term in ["历史图", "Feat", "AA12", "界面"] {
            graph.query = term
            XCTAssertEqual(graph.matches, [first.hash])
        }
        graph.query = "sonny"
        XCTAssertEqual(graph.cursor, first.hash)
        graph.step(-1)
        XCTAssertEqual(graph.cursor, second.hash)
        graph.step(1)
        XCTAssertEqual(graph.cursor, first.hash)
        XCTAssertEqual(graph.rows, original)
        graph.select(first)
        graph.details = CommitDetails(body: "正文", files: [], truncated: false)
        graph.select(second)
        XCTAssertNil(graph.details)
        graph.refresh(allLocal: true)
        XCTAssertTrue(graph.allLocal)
        XCTAssertTrue(graph.rows.isEmpty)
        XCTAssertTrue(graph.query.isEmpty)
        XCTAssertNil(graph.selected)
    }

    @MainActor
    func testRepeatedGraphSelectionClosesAndReleasesTheInspector() {
        let reader = HistoryReader()
        let commit = Commit(hash: "0123456789", parents: [], author: "A", date: .now, subject: "initial")
        reader.toggle(commit)
        XCTAssertEqual(reader.selected?.hash, commit.hash)
        reader.details = CommitDetails(body: "", files: [], truncated: false)
        reader.detailError = "stale"
        reader.toggle(commit)
        XCTAssertNil(reader.selected)
        XCTAssertNil(reader.detailError)
        XCTAssertNil(reader.details)
    }

    func testHistorySwitchesToCompactRowsBeforeTextColumnsCollide() {
        for size in ReadingSize.allCases {
            let scale = size.title / 16
            for lanes in [1, 4, 9, 100] {
                var hasColumns = false
                for width in stride(from: 550.0, through: 1500.0, by: 7.0) {
                    let layout = HistoryColumns(width: width, lanes: lanes, size: size)
                    if layout.usesColumns {
                        let remaining = layout.available - layout.authorWidth - layout.hashWidth - layout.timeWidth - 30
                        XCTAssertGreaterThan(remaining, 350 * scale)
                        XCTAssertFalse(layout.shortDate || layout.separateRefs)
                        hasColumns = true
                    } else {
                        XCTAssertFalse(hasColumns)
                    }
                }
                XCTAssertTrue(hasColumns)
            }
        }
        XCTAssertTrue(HistoryColumns(width: 1080, lanes: 2, size: .normal).usesColumns)
        XCTAssertFalse(HistoryColumns(width: 780, lanes: 2, size: .normal).usesColumns)
    }

    func testDenseHistoryReservesSpaceForLabelsAndAlignsEveryRow() {
        for size in ReadingSize.allCases {
            for width in stride(from: 550.0, through: 1250.0, by: 10.0) {
                for lanes in [1, 2, 5, 8, 9, 10, 128] {
                    let columns = HistoryColumns(width: width, lanes: lanes, size: size)
                    XCTAssertGreaterThanOrEqual(columns.spacing, size.title)
                    XCTAssertGreaterThanOrEqual(columns.available, 280)
                    XCTAssertEqual(columns.graphWidth + columns.available + 70, width, accuracy: 0.01)
                    let overflow = HistoryColumns(width: width, lanes: min(9, lanes), size: size)
                    XCTAssertEqual(columns.graphWidth, overflow.graphWidth)
                }
            }
        }
        let dense = HistoryColumns(width: 560, lanes: 10, size: .largest)
        XCTAssertTrue(dense.separateRefs && dense.shortDate)
        let simple = HistoryColumns(width: 768, lanes: 2, size: .normal)
        XCTAssertFalse(simple.separateRefs || simple.shortDate)
    }

    private func contrast(_ text: [CGFloat], _ background: [CGFloat]) -> CGFloat {
        func luminance(_ rgb: [CGFloat]) -> CGFloat {
            let linear = rgb.map { $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
            return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
        }
        let a = luminance(text), b = luminance(background)
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    @MainActor
    func testWorktreeTextAndUsageChartsStayLegibleInBothThemes() throws {
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            try XCTUnwrap(NSAppearance(named: appearance)).performAsCurrentDrawingAppearance {
                func check(_ fg: Color, _ bg: Color, minimum: CGFloat = 4.5) {
                    func rgb(_ color: Color) -> [CGFloat] {
                        guard let rgb = NSColor(color).usingColorSpace(.sRGB) else { return [0, 0, 0] }
                        return [rgb.redComponent, rgb.greenComponent, rgb.blueComponent]
                    }
                    XCTAssertGreaterThanOrEqual(contrast(rgb(fg), rgb(bg)), minimum,
                                                "\(appearance) \(rgb(fg)) on \(rgb(bg))")
                }
                for bg in [Ink.paper, Ink.canvas, Ink.highlight, Ink.sidebar, Ink.selected] {
                    for text in [Ink.main, Ink.muted, Ink.accent] { check(text, bg) }
                }
                check(.white, Ink.action)
                check(Ink.green, Ink.positive)
                check(Ink.gold, Ink.warning)
                check(Ink.red, Ink.danger)
                check(Ink.green, Ink.highlight)
                check(Ink.muted, Ink.edge)
                for color in [Ink.chart, Ink.branch, Ink.violet] { check(color, Ink.paper, minimum: 3) }
                check(Ink.chart, Ink.edge, minimum: 3)
                for background in [Ink.paper, Ink.selected, Ink.inset] {
                    for lane in 0..<8 { check(CommitGraphCell.referenceColor(lane, lane: lane), background) }
                }
                for background in [PatchInk.minus, PatchInk.plus] {
                    for foreground in [PatchInk.comment, PatchInk.keyword, PatchInk.literal, NSColor(Ink.main)] {
                        check(Color(nsColor: foreground), Color(nsColor: background))
                    }
                }
                check(Ink.red, Color(nsColor: PatchInk.minus))
                check(Ink.green, Color(nsColor: PatchInk.plus))
                check(Ink.main, Color(nsColor: PatchInk.inserted))
                check(Ink.main, Color(nsColor: PatchInk.deleted))
            }
        }
    }

    @MainActor
    func testHistoryContrastIncludesSearchHighlightsAndBranchLabels() throws {
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            var samples: [[CGFloat]] = []
            try XCTUnwrap(NSAppearance(named: appearance)).performAsCurrentDrawingAppearance {
                for color in [Ink.paper, Ink.inset, Ink.selected, Ink.main, Ink.muted, Ink.accent,
                              Ink.green, Ink.gold, Ink.violet, Ink.red] {
                    guard let rgb = NSColor(color).usingColorSpace(.sRGB) else { continue }
                    samples.append([rgb.redComponent, rgb.greenComponent, rgb.blueComponent])
                }
            }
            guard samples.count == 10 else { return XCTFail("Expected all theme colors in sRGB") }
            let paper = samples[0], gold = samples[7]
            XCTAssertEqual(paper[0] > 0.5, appearance == .aqua)
            func overlay(_ fg: [CGFloat], _ bg: [CGFloat], alpha: CGFloat) -> [CGFloat] {
                zip(fg, bg).map { $0 * alpha + $1 * (1 - alpha) }
            }
            func check(_ text: [CGFloat], over background: [CGFloat]) {
                XCTAssertGreaterThanOrEqual(contrast(text, background), 4.5,
                                            "\(appearance) text \(text) on \(background)")
            }
            for bg in [paper, samples[1], samples[2], overlay(gold, paper, alpha: 0.13)] {
                for text in samples[3...] { check(text, over: bg) }
            }
        }
    }

    @MainActor
    func testReadingScaleIncreasesGraphAndDiffSizesTogether() {
        let prefs = Preferences(nil)
        XCTAssertEqual(prefs.readingSize, .normal)
        let sizes = ReadingSize.allCases
        for (smaller, bigger) in zip(sizes, sizes.dropFirst()) {
            XCTAssertLessThan(smaller.title, bigger.title)
            XCTAssertLessThan(smaller.meta, bigger.meta)
            XCTAssertLessThan(smaller.line, bigger.line)
            XCTAssertLessThan(smaller.code, bigger.code)
            XCTAssertLessThan(smaller.treeTitle, bigger.treeTitle)
            XCTAssertLessThan(smaller.treeText, bigger.treeText)
            XCTAssertGreaterThan(bigger.line, bigger.title + bigger.meta + 20)
        }
    }

    func testUsageLayoutKeepsWholeRowsAndHeatmapLabelsAtMinimumAndStandardSizes() {
        for frame in [CGSize(width: 697, height: 447), CGSize(width: 808, height: 596),
                      CGSize(width: 1100, height: 752)] {
            let layout = UsageLayout(frame)
            XCTAssertLessThanOrEqual(layout.header + layout.trend + layout.heatmap + layout.details + layout.gap * 2 + 1,
                                     frame.height)
            XCTAssertGreaterThanOrEqual(layout.heatmap, 160)
            for size in ReadingSize.allCases {
                let rows = UsageLayout.rankingRows(available: layout.details, size: size)
                XCTAssertGreaterThanOrEqual(rows.count, 2)
                XCTAssertLessThanOrEqual(rows.count, UsageRanking.previewLimit)
                XCTAssertGreaterThanOrEqual(rows.height, size.treeText + 20)
                XCTAssertLessThanOrEqual(rows.height * CGFloat(rows.count), layout.details - 39)
            }
        }
    }

    func testCalendarSquaresMatchTheirDatesWithoutStretchingOrOverlapping() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let dates = TokenCalendar(calendar: Calendar(identifier: .gregorian), now: now)
        for frame in [CGSize(width: 311, height: 125), CGSize(width: 390, height: 156),
                      CGSize(width: 615, height: 219)] {
            let grid = CalendarGrid(dates: dates, offset: 0, size: frame)
            XCTAssertEqual(grid.months.count, 3)
            XCTAssertEqual(grid.marks.last?.id, dates.day(now))
            XCTAssertEqual(Set(grid.marks.map(\.id)).count, grid.marks.count)
            for mark in grid.marks {
                let box = mark.rect
                XCTAssertEqual(box.width, box.height)
                XCTAssertGreaterThanOrEqual(box.width, 10)
                XCTAssertTrue(CGRect(origin: .zero, size: frame).contains(box))
                XCTAssertEqual(grid.hit(CGPoint(x: box.midX, y: box.midY)), mark.id)
            }
            XCTAssertNil(grid.hit(CGPoint(x: -1, y: 0)))
            XCTAssertNil(grid.hit(CGPoint(x: 0, y: frame.height)))
        }
        XCTAssertEqual(CalendarGrid.level(0, peak: 0), 0)
        XCTAssertEqual(CalendarGrid.level(1, peak: Int64.max), 1)
        XCTAssertEqual(CalendarGrid.level(Int64.max, peak: Int64.max), CalendarGrid.ramp.count - 1)
    }

    func testWorktreeFiltersDoNotMistakeEditorEvidenceForGitChanges() {
        let repo = Worktree(root: "/repo", gitDir: "/repo/.git", commonDir: "/repo/.git")
        func status(_ file: FileChange?) -> WorktreeSummary {
            WorktreeSummary(GitSnapshot(tree: repo, branch: "topic", head: nil, upstream: .none,
                                        files: [file].compactMap { $0 }, stash: 0, commits: []))
        }
        let dirty = status(FileChange(rawPath: Data("notes".utf8), index: ".", working: "M"))
        let conflict = status(FileChange(rawPath: Data("doc".utf8), index: "U", working: "U"))
        XCTAssertTrue(TreeFilter.all.matches(editing: false, status: nil))
        XCTAssertTrue(TreeFilter.editing.matches(editing: true, status: status(nil)))
        XCTAssertFalse(TreeFilter.dirty.matches(editing: true, status: status(nil)))
        XCTAssertFalse(TreeFilter.dirty.matches(editing: true, status: nil))
        XCTAssertTrue(TreeFilter.dirty.matches(editing: false, status: dirty))
        XCTAssertFalse(TreeFilter.conflicts.matches(editing: false, status: dirty))
        XCTAssertTrue(TreeFilter.conflicts.matches(editing: false, status: conflict))
        XCTAssertTrue(TreeFilter.dirty.matches(editing: false, status: conflict))
    }

    func testPatchPagingNeverCorruptsUnicode() {
        let text = String(repeating: "+状态ツリー🧭\n-🙂 abcdefghij\n", count: 2_000) + String(repeating: "💡", count: 9_999)
        let result = PatchPages(text, truncated: true, size: 241)
        XCTAssertEqual(result.pages.joined(), text)
        XCTAssertTrue(result.pages.allSatisfy { !$0.isEmpty && $0.utf8.count <= 241 })
        XCTAssertTrue(result.truncated)
    }

    @MainActor
    func testChangeColorsDescribeGitOperationsIndependentlyOfStaging() {
        let cases: [(String, String, Color, String)] = [
            ("A", ".", Ink.green, "新增"), ("?", "?", Ink.green, "未跟踪"),
            ("C", ".", Ink.green, "复制"), ("R", ".", Ink.violet, "重命名"),
            ("M", ".", Ink.gold, "修改"), (".", "M", Ink.gold, "修改"),
            ("D", ".", Ink.red, "删除"), (".", "D", Ink.red, "删除"),
            ("M", "D", Ink.red, "删除"), ("U", "U", Ink.red, "合并冲突")
        ]
        for (index, working, color, label) in cases {
            let file = FileChange(rawPath: Data("file".utf8), index: index, working: working)
            let status = file.status
            XCTAssertEqual(status.label, label)
            XCTAssertEqual(status.color, color, index + working)
            XCTAssertNotNil(NSImage(systemSymbolName: status.symbol, accessibilityDescription: nil))
        }
        let replacement = FileChange(rawPath: Data("file".utf8), index: "D", working: ".", alsoUntracked: true)
        XCTAssertEqual(replacement.status.color, Ink.muted)
        XCTAssertEqual(replacement.description, "已暂存删除 · 新文件未跟踪")
    }

    @MainActor
    func testLeftRailAndItsLabelKeepTheirColorAtTheCommonParent() throws {
        func commit(_ hash: String, _ parents: [String]) -> Commit {
            Commit(hash: hash, parents: parents, author: "Test", date: .now, subject: hash)
        }
        let rows = CommitGraph.rows(for: [commit("M", ["A", "B"]), commit("B", ["X"]),
                                          commit("A", ["X"]), commit("X", [])])
        let common = try XCTUnwrap(rows.last)
        XCTAssertEqual(common.colorIndex, rows[1].colorIndex)
        XCTAssertEqual(CommitGraphCell.trackColor(common.column, index: common.colorIndex), Ink.chart)
        XCTAssertEqual(CommitGraphCell.referenceColor(common.colorIndex, lane: common.column), Ink.accent)
        XCTAssertEqual(CommitGraphCell.trackColor(rows[1].column, index: rows[1].colorIndex), Ink.branch)
        XCTAssertEqual(CommitGraphCell.referenceColor(rows[1].colorIndex, lane: rows[1].column), Ink.green)
    }

    func testFilePresentationDistinguishesStatusesAndUnusualPaths() {
        let file = FileChange(rawPath: Data("新\n名称.txt".utf8), originalPath: Data("原\t名称".utf8),
                              index: "R", working: "M")
        XCTAssertEqual(file.displayPath, "原⇥名称 → 新↵名称.txt")
        XCTAssertEqual(file.description, "部分暂存")
        XCTAssertEqual(file.stageTitle, "部分暂存")
        XCTAssertTrue(file.hasBothVersions)
        XCTAssertEqual(FileChange(rawPath: file.rawPath, index: ".", working: "M").stageTitle, "未暂存")
        XCTAssertEqual(FileChange(rawPath: file.rawPath, index: "R", working: ".").stageTitle, "已暂存")
        XCTAssertEqual(Upstream.tracking(name: "origin/main", ahead: 2, behind: 3).indicators, " ↑2 ↓3")
        XCTAssertFalse(Upstream.gone("origin/main").text.contains("最新"))
        XCTAssertEqual(Set([Upstream.none.text, Upstream.detached.text, Upstream.unborn.text,
                            Upstream.unknown.text, Upstream.gone("main").text]).count, 5)
    }

    func testPopoverPrioritizesConflictsAndKeepsOriginalPathsAndPartialChanges() {
        let repo = Worktree(root: "/unit/test", gitDir: "/unit/test/.git", commonDir: "/unit/test/.git")
        let regular = FileChange(rawPath: Data("src/一\n二.swift".utf8), index: "M", working: "M")
        let other = FileChange(rawPath: Data("test.md".utf8), index: ".", working: "D")
        let untracked = FileChange(rawPath: Data("new".utf8), index: "?", working: "?")
        let conflicts = (1...5).map { FileChange(rawPath: Data("冲突 \($0)".utf8), index: "U", working: "U") }
        func snapshot(_ files: [FileChange]) -> GitSnapshot {
            GitSnapshot(tree: repo, branch: "main", head: nil, upstream: .none, files: files, stash: 0, commits: [])
        }
        XCTAssertTrue(snapshot([]).menuFiles.isEmpty)
        let simple = [regular, other, untracked]
        XCTAssertEqual(snapshot(simple).menuFiles, simple)
        XCTAssertEqual(snapshot(simple + conflicts.prefix(1)).menuFiles, [conflicts[0], regular, other])
        XCTAssertEqual(snapshot(simple + conflicts).menuFiles, Array(conflicts.prefix(3)))
        XCTAssertEqual(snapshot([regular]).staged, 1)
        XCTAssertEqual(snapshot([regular]).unstaged, 1)
        XCTAssertEqual(snapshot([regular]).menuFiles.first?.rawPath, regular.rawPath)
    }

    @MainActor
    func testMenuHistoryRequiresOlderCommitsAndStaysWithItsCheckout() throws {
        let panel = MenuPanelState()
        let tree = Worktree(root: "/repo", gitDir: "/repo/.git", commonDir: "/repo/.git")
        func snapshot(_ tip: Int, branch: String = "main", worktree: Worktree) -> GitSnapshot {
            let commits = (0..<tip).reversed().prefix(3).map { index in
                Commit(hash: String(index), parents: index > 0 ? [String(index - 1)] : [],
                       author: "Test", date: .now, subject: "Commit \(index)")
            }
            return GitSnapshot(tree: worktree, branch: branch, head: commits.first?.hash, upstream: .none,
                               files: [], stash: 0, commits: commits)
        }
        for count in 0...3 {
            let short = snapshot(count, worktree: tree)
            panel.toggleHistory(short)
            XCTAssertNil(panel.history(for: short))
        }
        let current = snapshot(4, worktree: tree)
        panel.toggleHistory(current)
        let reader = try XCTUnwrap(panel.history(for: current))
        XCTAssertEqual(reader.rows.map(\.commit), current.commits)
        XCTAssertTrue(panel.history(for: snapshot(4, worktree: tree)) === reader)
        XCTAssertNil(panel.history(for: snapshot(5, worktree: tree)))
        XCTAssertNil(panel.history(for: snapshot(4, branch: "other", worktree: tree)))
        let linked = Worktree(root: "/other", gitDir: "/repo/.git/worktrees/other", commonDir: tree.commonDir)
        XCTAssertNil(panel.history(for: snapshot(4, worktree: linked)))
        panel.reset()
        XCTAssertNil(panel.history(for: current))
    }

    func testUsageRankingShowsFiveLeadersAndFindsHiddenOrUnmeasuredSessions() {
        let tree = Worktree(root: "/atlas", gitDir: "/atlas/.git", commonDir: "/atlas/.git")
        let sessions = (0..<9).map { index in
            let session = TokenSession(id: "task-\(index)", cwd: tree.root, tree: tree,
                                       name: index < 2 ? "同名" : "会话 \(index)", archived: index == 0)
            let total = Int64(index)
            let data = TokenMeasurement(period: TokenCounts(input: total, total: total))
            return SessionTokens(session: session, measurement: index == 8 ? nil : data)
        }
        let list = UsageRanking(sessions: sessions, search: "")
        XCTAssertEqual(list.rows(expanded: false).map(\.id), ["task-7", "task-6", "task-5", "task-4", "task-3"])
        XCTAssertEqual(list.rows(expanded: true).count, sessions.count)
        XCTAssertEqual(list.peak, 7)
        XCTAssertEqual(list.others.map(\.total), [0, nil])
        XCTAssertNotEqual(list.entry("task-1")?.name, list.entry("task-0")?.name)
        XCTAssertEqual(list.entry("task-0")?.archived, true)
        XCTAssertEqual(UsageRanking(sessions: sessions, search: " TASK-1 ").ranked.map(\.id), ["task-1"])
        XCTAssertEqual(UsageRanking(sessions: sessions, search: " 会话 8 ").others.map(\.id), ["task-8"])
        XCTAssertTrue(UsageRanking(sessions: sessions, search: "unrelated").rows(expanded: true).isEmpty)
    }

    func testWorktreeRankingSearchUsesTheCheckoutDirectoryAndBranchName() {
        let tree = Worktree(root: "/atlas/editor", gitDir: "/atlas/.git/worktrees/secret", commonDir: "/atlas/.git")
        let row = UsageRanking.Entry(id: tree.id, name: "feature/视图", tree: tree, total: 12, archived: false)
        for search in ["视图", "EDITOR"] {
            XCTAssertEqual(UsageRanking(entries: [row], search: search, byTree: true).ranked.first?.tree, tree)
        }
        XCTAssertTrue(UsageRanking(entries: [row], search: "secret", byTree: true).ranked.isEmpty)
    }

    func testCompactTokenUnitsAndRounding() {
        XCTAssertEqual(UsageText.value(100_364_722), "100.4M")
        XCTAssertEqual(UsageText.value(34_764_729, signed: true), "+34.8M")
        XCTAssertEqual(UsageText.value(-34_764_729, signed: true), "-34.8M")
        XCTAssertEqual(UsageText.value(1_200_000_000), "1.2B")
        XCTAssertEqual(UsageText.value(999_949_999), "999.9M")
        XCTAssertEqual(UsageText.value(999_950_000), "1B")
        XCTAssertEqual(UsageText.value(-1_050_000_000), "-1.1B")
        XCTAssertEqual(UsageText.value(1_000_000), "1M")
    }

    func testCompactTokenDisplayKeepsSmallDeltasZeroAndMissingDistinct() {
        XCTAssertEqual(UsageText.value(nil, signed: true), "—")
        XCTAssertEqual(UsageText.value(0, signed: true), "0")
        XCTAssertEqual(UsageText.value(1, signed: true), "+1")
        XCTAssertEqual(UsageText.value(-420, signed: true), "-420")
        XCTAssertEqual(UsageText.value(900), "900")
        XCTAssertEqual(UsageText.value(1_300), "1,300")
        XCTAssertEqual(UsageText.value(9_999), "9,999")
        XCTAssertEqual(UsageText.value(10_000), "0.01M")
        XCTAssertEqual(UsageText.value(103_177), "0.1M")
        XCTAssertEqual(UsageText.value(925_488), "0.93M")
    }

    func testTokenHelpRetainsExactCountsAndReasoningSubset() {
        let counts = TokenCounts(input: 34_661_552, cached: 33_736_064, output: 103_177,
                                 reasoning: 21_345, total: 34_764_729)
        let text = UsageText.detail(TokenMeasurement(lifetime: counts, period: counts))
        XCTAssertTrue(text.contains("累计 34,764,729 · 时段增量 +34,764,729"))
        XCTAssertTrue(text.contains("缓存输入 33,736,064 · 非缓存输入 925,488"))
        XCTAssertTrue(text.contains("输出 103,177 · 其中推理 21,345"))
        XCTAssertEqual(UsageText.exact(counts.output, reasoning: counts.reasoning), "103,177 · 其中推理输出 21,345")
        XCTAssertEqual(UsageText.exact(nil), "无记录")
        XCTAssertEqual(UsageText.exact(0, signed: true), "0")
    }

    func testShorteningPreservesDistinctSuffix() {
        let title = "应用服务模块-开发环境-分支甲"
        XCTAssertEqual(title.shortened(to: 7), "应用服…分支甲")
        XCTAssertEqual("短".shortened(to: 6), "短")
    }

    func testRelativeTitlesNormalizeTheMacOSPrivateDirectoryAlias() {
        let tree = Worktree(root: "/tmp/Projects/App", gitDir: "/tmp/Projects/App/.git",
                            commonDir: "/tmp/Projects/App/.git")
        XCTAssertEqual(tree.relativeName(to: "/private/tmp/Projects"), "App")
        XCTAssertEqual(tree.relativeName(to: "/private/tmp/Projects/Other"), "…/Projects/App")
    }

    func testSameNamedWorktreesExposeContainingFoldersEvenOnTheSameCommit() {
        let main = Worktree(root: "/work/Atlas", gitDir: "/work/Atlas/.git", commonDir: "/work/Atlas/.git")
        let left = Worktree(root: "/trees/1a4e/Atlas", gitDir: main.gitDir + "/worktrees/Atlas", commonDir: main.gitDir)
        let right = Worktree(root: "/trees/29b0/Atlas", gitDir: main.gitDir + "/worktrees/Atlas1", commonDir: main.gitDir)
        XCTAssertEqual(main.displayName, "Atlas")
        XCTAssertEqual(left.displayName, "Atlas · 1a4e")
        XCTAssertEqual(right.displayName, "Atlas · 29b0")
        XCTAssertEqual(left.relativeName(to: main.root), "…/1a4e/Atlas")
        XCTAssertEqual(right.relativeName(to: "/trees"), "29b0/Atlas")
        let checkout = TreeListing(path: left.root, head: "0123456789", branch: nil, locked: true,
                                   prunable: false, bare: false)
        XCTAssertEqual(checkout.directory(for: left), "1a4e/Atlas")
        XCTAssertEqual(checkout.title, "分离 HEAD · 01234567")
        XCTAssertEqual(main.relativeName(to: "/work/Atlas/src"), "Atlas")
    }

    @MainActor
    func testDiagnosticRecordCapAndAnonymity() {
        var log = DiagnosticLog()
        let key = SessionKey(profile: "private owner", id: "private thread")
        let session = LocalSession(key: key, cwd: "/private/sensitiveWorkspace", name: "private name", attachments: [])
        let tree = Worktree(root: "/private/sensitiveWorkspace", gitDir: "sensitiveMeta", commonDir: "sensitiveMeta")
        let focus = Focus(phase: .ready, mode: .current, session: session, targets: [tree])
        for i in 0...120 {
            log.append(window: WindowEvidence(running: true, frontmost: true, count: 1, title: "private window"),
                       focus: focus, category: "本地路由", outcome: "已确认", milliseconds: Double(i))
        }
        XCTAssertEqual(log.events.count, 100)
        XCTAssertEqual(log.events.last?.milliseconds, 21)
        XCTAssertEqual(log.events.first?.session, 1)
        XCTAssertEqual(log.events.first?.tree, 1)
        XCTAssertFalse(String(describing: log.events).contains("private"))
        XCTAssertFalse(String(describing: log.events).contains("sensitive"))
    }
}
