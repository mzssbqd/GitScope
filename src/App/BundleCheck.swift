import AppKit
import Foundation

/// Opt-in, nonactivating verification of the actual packaged binary. The companion
/// script owns the disposable database, repositories and support directory.
/// Normal launches never accept a path from the environment and never enter this mode.
@MainActor
final class BundleCheck {
    let model: ScopeModel
    private let directory: URL
    private let testDefaults: UserDefaults
    private var last = ProcessInfo.processInfo.systemUptime
    private var beats: [Double] = []
    private var pulse: Timer?
    private var anchorPanel: NSPanel?

    init(arguments: [String]) throws {
        guard arguments.count == 3 else { throw CocoaError(.fileReadInvalidFileName) }
        let url = URL(fileURLWithPath: arguments[2], isDirectory: true).resolvingSymlinksInPath()
        guard ["/tmp","/private/tmp"].contains(url.deletingLastPathComponent().path),
              url.lastPathComponent.hasPrefix("GitScope-check-"),
              try Data(contentsOf: url.appendingPathComponent("fixture")) == Data("isolated-gitscope".utf8)
        else { throw CocoaError(.fileReadNoPermission) }
        directory = url
        let token = try String(contentsOf: url.appendingPathComponent("suite-id"), encoding: .utf8)
        guard let identifier = UUID(uuidString: token),
              let suite = UserDefaults(suiteName: "local.gitscope.verify." + identifier.uuidString)
        else { throw CocoaError(.fileReadInvalidFileName) }
        testDefaults = suite
        let source = DesktopReader(home: url.appendingPathComponent("metadata"),
                                   windowOverride: WindowEvidence(running: true, frontmost: true, count: 1))
        model = ScopeModel(store: LocalStore(directory: url.appendingPathComponent("support")),
                           reader: source, preferences: Preferences(suite))
    }

    func run(_ app: AppDelegate) async {
        last = ProcessInfo.processInfo.systemUptime
        let timer = Timer(timeInterval: 0.016, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let now = ProcessInfo.processInfo.systemUptime
                if self.beats.count < 100_000 { self.beats.append((now - self.last) * 1000) }
                self.last = now
            }
        }
        pulse = timer
        RunLoop.main.add(timer, forMode: .common)
        emit(["ready": true, "revision": Bundle.main.infoDictionary?["GitScopeRevision"] as? String ?? "",
              "bundle": Bundle.main.bundleIdentifier ?? "", "supportFolder": LocalStore.applicationDirectory.lastPathComponent])
        while let line = await Task.detached(priority: .utility, operation: { readLine() }).value {
            if line == "quit" { break }
            do {
                var output: [String: Any] = [:]
                let start = ProcessInfo.processInfo.systemUptime
                switch line {
                case "inspect": break
                case "refresh": model.poll(refresh: true)
                case "pin":
                    if let tree = model.focus.targets.first { model.pin(tree) }
                case "follow": model.unpin()
                case "choose":
                    if let tree = model.focus.candidates.first, let key = model.focus.session?.key {
                        model.bind([tree], key: key)
                    }
                case "choose-linked":
                    let linked = model.focus.candidates.filter(\.isLinked)
                    guard linked.count == 1, let key = model.focus.session?.key else {
                        throw CocoaError(.coderInvalidValue)
                    }
                    model.bind(linked, key: key)
                case "group":
                    if let key = model.focus.session?.key {
                        model.bind(model.focus.candidates, key: key)
                    }
                case "overview": app.openOverview(model.focus.targets.first, page: .changes)
                case "library": app.showAll()
                case "hide-library": model.showingSidebar = false
                case "manual-inspection":
                    if let tree = model.browsing { app.browser.select(tree, model: model, page: app.browser.page) }
                case "history": app.openOverview(model.focus.targets.first, page: .history)
                case "open-head", "open-next", "open-end":
                    let graph = app.browser.history
                    let index = line == "open-head" ? 0 : line == "open-end" ? graph.rows.count - 1 : 1
                    guard graph.rows.indices.contains(index) else { throw CocoaError(.coderInvalidValue) }
                    graph.select(graph.rows[index].commit)
                case "toggle-head":
                    guard let row = app.browser.history.rows.first else { throw CocoaError(.coderInvalidValue) }
                    app.browser.history.toggle(row.commit)
                case "open-commit-file":
                    let reader = app.browser.history
                    guard let file = reader.details?.files.first else { throw CocoaError(.coderInvalidValue) }
                    reader.file = file
                case "close-commit-file": app.browser.history.file = nil
                case "close-detail": app.browser.history.select(nil)
                case "search-history": app.browser.history.query = "clock"
                case "search-author": app.browser.history.query = "GitScope Tests"
                case "next-result": app.browser.history.step(1)
                case "clear-search": app.browser.history.query = ""
                case "all-branches": app.browser.history.refresh(allLocal: true)
                case "head-only": app.browser.history.refresh(allLocal: false)
                case "more-history": app.browser.history.page += 1
                case "larger": model.preferences.readingSize = .largest
                case "reset-size":
                    model.preferences.readingSize = .normal
                    testDefaults.removeObject(forKey: "readingSize")
                case "usage-refresh": model.refreshOverview(force: true)
                case "usage": app.openOverview(model.browsing ?? model.focus.targets.first, page: .usage)
                case "usage-week": app.browser.board.usage.period = .week
                case "usage-month": app.browser.board.usage.period = .month
                case "usage-24": app.browser.board.usage.period = .day
                case "usage-heat", "usage-bar":
                    let usage = app.browser.board.usage
                    guard let report = usage.report, let group = usage.group else { throw CocoaError(.coderInvalidValue) }
                    let keys: [TokenSlice]
                    if line == "usage-heat" {
                        keys = group.distribution.activeDays.map(TokenSlice.day)
                    } else if let day = usage.selection?.day {
                        keys = report.dates.hours(on: day).indices.map { .hour(day, $0) }
                    } else {
                        keys = report.timeline.values.indices.map(TokenSlice.interval)
                    }
                    guard let peak = keys.max(by: { group.distribution[$0].total < group.distribution[$1].total }) else {
                        throw CocoaError(.coderInvalidValue)
                    }
                    usage.toggle(peak)
                case "usage-editor":
                    guard let pair = app.browser.board.editors.first, let editor = pair.value.first else {
                        throw CocoaError(.coderInvalidValue)
                    }
                    app.browser.showUsage(for: pair.key, editorID: editor.id.id, model: model)
                case "filter-editing": app.browser.filter = .editing
                case "find-editor":
                    guard let current = model.browsing,
                          let editor = app.browser.board.editors[current]?.first else {
                        throw CocoaError(.coderInvalidValue)
                    }
                    app.browser.search = editor.name
                case "filter-all":
                    app.browser.search = ""
                    app.browser.filter = .all
                case "usage-hour": app.browser.board.usage.period = .hour
                case "usage-all": app.browser.board.usage.period = .all
                case "usage-day": app.browser.board.usage.period = .today
                case "usage-project": app.browser.board.usage.showProject()
                case "usage-trees": app.browser.board.usage.showProject(byTree: true)
                case "usage-session":
                    let usage = app.browser.board.usage
                    guard let group = usage.report?.project,
                          let row = UsageRanking(sessions: group.sessions, search: "").ranked.first else {
                        throw CocoaError(.coderInvalidValue)
                    }
                    usage.open(row.tree, sessionID: row.id)
                case "usage-back": app.browser.board.usage.stepBack()
                case "usage-first":
                    guard let first = app.browser.board.trees.first(where: { !$0.isLinked }) else {
                        throw CocoaError(.coderInvalidValue)
                    }
                    app.browser.board.usage.open(first)
                case "worktrees": app.showWorktrees(model.focus.targets.first)
                case "settings": model.settingsPage = 0; app.openSettings()
                case "press-menu", "press-dock":
                    let label = line == "press-menu" ? "在菜单栏显示" : "在扩展坞显示"
                    guard app.settingsOpen,
                          let button: SettingsSwitchButton = child(of: app.settingsWindow?.contentView, matching: {
                              $0.accessibilityLabel() == label
                          }), button.isEnabled, !button.isHidden, button.bounds.width >= 40 else {
                        throw CocoaError(.coderInvalidValue)
                    }
                    let previous = button.state
                    button.performClick(nil)
                    output["pressed"] = previous != button.state
                case "check-entries-on": app.checkSystemPresence(true)
                case "check-entries-off": app.checkSystemPresence(false)
                case "toggle-menu": model.preferences.presence.menuBar.toggle()
                case "toggle-dock": model.preferences.presence.dock.toggle()
                case "restore-entries": model.preferences.presence = AppPresence()
                case "reopen": _ = app.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false)
                case "clear-entries":
                    for key in ["showDock", "showMenuBar", "interfaceTheme", "readingSize"] { testDefaults.removeObject(forKey: key) }
                    output["cleared"] = testDefaults.object(forKey: "showMenuBar") == nil
                        && testDefaults.object(forKey: "showDock") == nil
                case "full-density": model.preferences.density = .full
                case "clear-density":
                    testDefaults.removeObject(forKey: "density")
                    output["cleared"] = testDefaults.object(forKey: "density") == nil
                case "scan-settings": model.settingsPage = 1; app.openSettings()
                case "binding-settings": model.settingsPage = 2; app.openSettings()
                case "diagnostics": model.settingsPage = 3; app.openSettings()
                case "dark": model.preferences.theme = .dark
                case "light": model.preferences.theme = .light
                case "system": model.preferences.theme = .system
                case "minimum": app.overviewWindow?.setContentSize(NSSize(width: 760, height: 545))
                case "split": app.overviewWindow?.setContentSize(NSSize(width: 952, height: 545))
                case "small": app.overviewWindow?.setContentSize(NSSize(width: 780, height: 545))
                case "wide": app.overviewWindow?.setContentSize(NSSize(width: 1100, height: 700))
                case "ultrawide": app.overviewWindow?.setContentSize(NSSize(width: 1440, height: 850))
                case "initial-size": app.overviewWindow?.setContentSize(NSSize(width: 1080, height: 694))
                case "show-popover":
                    guard NSApp.activationPolicy() == .prohibited else { throw CocoaError(.userCancelled) }
                    // A transparent, nonactivating anchor below the desktop permits an AppKit
                    // presentation test without showing the user's menu, windows or keyboard focus.
                    let panel = NSPanel(contentRect: NSRect(x: 30, y: 30, width: 22, height: 22),
                                        styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
                    panel.ignoresMouseEvents = true
                    panel.alphaValue = 0
                    panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 1)
                    panel.isReleasedWhenClosed = false
                    panel.orderBack(nil)
                    anchorPanel = panel
                    guard let view = panel.contentView else { throw CocoaError(.coderInvalidValue) }
                    app.displayPopover(at: view)
                    output["shown"] = app.popover.isShown
                    output["transparent"] = app.popover.contentViewController?.view.window?.alphaValue == 0
                    output["height"] = app.popover.contentSize.height
                case "menu-file", "menu-commit", "menu-third", "menu-last", "menu-history", "menu-source":
                    guard app.popover.isShown, let tree = model.focus.targets.first,
                          let current = model.focusedSnapshot(tree) else { throw CocoaError(.coderInvalidValue) }
                    if line == "menu-source" {
                        app.menuPanel.showingOrigin.toggle()
                    } else if line == "menu-history" {
                        app.menuPanel.toggleHistory(current)
                    } else if line == "menu-last" {
                        guard let commit = app.menuPanel.history(for: current)?.rows.last?.commit else {
                            throw CocoaError(.coderInvalidValue)
                        }
                        output["expected"] = commit.shortHash
                        app.openPreview(tree, item: .commit(commit.hash))
                    } else if line == "menu-file" {
                        let items = current.menuFiles
                        guard items.indices.contains(1) else { throw CocoaError(.coderInvalidValue) }
                        app.openPreview(tree, item: .file(items[1].id))
                    } else {
                        let index = line == "menu-third" ? 2 : 1
                        guard current.commits.indices.contains(index) else { throw CocoaError(.coderInvalidValue) }
                        output["expected"] = current.commits[index].shortHash
                        app.openPreview(tree, item: .commit(current.commits[index].hash))
                    }
                case "menu-scroll":
                    guard app.popover.isShown, let (document, end) = menuScrollTarget(app)
                    else { throw CocoaError(.coderInvalidValue) }
                    output["scrolled"] = document.scrollToVisible(end)
                case "menu-candidate", "menu-choose-all", "menu-confirm", "menu-filter", "menu-clear":
                    guard app.popover.isShown, let key = model.focus.session?.key, model.focus.phase == .choice
                    else { throw CocoaError(.coderInvalidValue) }
                    let picker = app.menuPanel.selection
                    let available = model.focus.candidates
                    let matches = picker.matches(available, model: model)
                    if line == "menu-filter" { picker.search = "CloudBridge" }
                    else if line == "menu-clear" { picker.search = "" }
                    else if line == "menu-confirm" { picker.confirm(available, model: model, key: key) }
                    else if line == "menu-choose-all" { picker.toggle(matches) }
                    else if let first = matches.first { picker.toggle([first]) }
                    output["selectedCount"] = picker.chosen.count
                    output["filteredCount"] = picker.matches(available, model: model).count
                case "hide-popover":
                    app.popover.performClose(nil)
                    anchorPanel?.orderOut(nil)
                    anchorPanel = nil
                    output["closed"] = !app.popover.isShown
                case "raw-view": app.browser.rawPatch = true
                case "number-view": app.browser.rawPatch = false
                case "split-diff": app.browser.splitPatch = true
                case "unified-diff": app.browser.splitPatch = false
                case "auto-diff": app.browser.splitPatch = nil
                case "show-files": app.browser.fileListShown = true
                case "auto-files": app.browser.fileListShown = nil
                case "hide-files": app.browser.fileListShown = false
                case "patch-probe":
                    let content = app.overviewWindow?.contentView
                    guard let viewport: PatchViewport = child(of: content, matching: { _ in true }),
                          let before: PatchEditor = child(of: content, matching: { $0.column == .old }),
                          let after: PatchEditor = child(of: content, matching: { $0.column == .new }),
                          let left = before.enclosingScrollView?.contentView,
                          let right = after.enclosingScrollView?.contentView else { throw CocoaError(.coderInvalidValue) }
                    output["wrapped"] = after.offsets.last ?? 0 > CGFloat(after.rows.count) * after.lineHeight
                    viewport.moveChange(forward: true)
                    let moved = right.bounds.minY > 0 && left.bounds.minY == right.bounds.minY
                    left.scroll(to: NSPoint(x: 0, y: 152))
                    output["synchronized"] = moved && abs(right.bounds.minY - 152) < 1
                    let clipboard = NSPasteboard.withUniqueName()
                    defer { clipboard.releaseGlobally() }
                    before.setSelectedRange(NSRange(location: 0, length: before.string.utf16.count))
                    let copied = before.writeSelection(to: clipboard, type: .string)
                    before.setSelectedRange(NSRange(location: 0, length: 0))
                    let expected = before.rows.compactMap { $0?.text }.joined(separator: "\n") + "\n"
                    output["copyCode"] = copied && before.rows.contains(where: { $0 == nil })
                        && clipboard.string(forType: .string) == expected
                    left.scroll(to: .zero)
                case "staged": app.browser.cachedPatch = true
                case "unstaged": app.browser.cachedPatch = false
                case "search-file": app.browser.fileQuery = "timeLINE"
                case "no-file": app.browser.fileQuery = "absent-file-921"
                case "all-files": app.browser.fileQuery = ""
                case "next", "jump", "first-row":
                    guard let tree = model.browsing, let files = model.snapshots[tree]?.files, !files.isEmpty,
                          let table: NSTableView = child(of: app.overviewWindow?.contentView,
                                                        matching: { $0.delegate is ChangeTable.Coordinator }),
                          table.numberOfRows == files.count else { throw CocoaError(.coderInvalidValue) }
                    let stride = line == "jump" ? 997 : 1
                    let next = line == "first-row" ? 0 : (table.selectedRow + stride) % files.count
                    table.selectRowIndexes(IndexSet(integer: next), byExtendingSelection: false)
                    table.scrollRowToVisible(next)
                    output["selected"] = app.browser.selectedFile == files[next].id
                    output["row"] = next
                case "close":
                    app.settingsWindow?.close()
                    app.overviewWindow?.close()
                case "popover":
                    app.preparePopover()
                    guard let host = app.popover.contentViewController else { throw CocoaError(.coderInvalidValue) }
                    host.view.layoutSubtreeIfNeeded()
                    let size = host.view.fittingSize
                    host.view.setFrameSize(size)
                    host.view.layoutSubtreeIfNeeded()
                    output["popoverWidth"] = size.width
                    output["popoverHeight"] = size.height
                case "capture":
                    app.preparePopover()
                    if let host = app.popover.contentViewController {
                        host.view.setFrameSize(host.view.fittingSize)
                        try render(host.view, name: "popover")
                    }
                    if model.overviewVisible, let overview = app.overviewWindow?.contentView {
                        try render(overview, name: "overview")
                    }
                    if app.settingsOpen, let settings = app.settingsWindow?.contentView { try render(settings, name: "settings") }
                case "pause-probe": pulse?.fireDate = .distantFuture
                case "resume-probe":
                    beats.removeAll(keepingCapacity: true)
                    last = ProcessInfo.processInfo.systemUptime
                    pulse?.fireDate = Date().addingTimeInterval(0.016)
                case "memory":
                    var info = task_vm_info_data_t()
                    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
                    let code = withUnsafeMutablePointer(to: &info) { p in
                        p.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
                        }
                    }
                    guard code == KERN_SUCCESS else { throw CocoaError(.coderInvalidValue) }
                    output["footprint"] = Double(info.phys_footprint) / 1_048_576
                    output["rss"] = Double(info.resident_size) / 1_048_576
                    output["residentPeak"] = Double(info.resident_size_peak) / 1_048_576
                    output["historyRows"] = app.browser.history.rows.count
                    output["usageRetained"] = app.browser.board.usage.report?.project.sessions.count ?? 0
                    output["activityRetained"] = app.browser.board.editors.values.reduce(0) { $0 + $1.count }
                    output["overviewRetained"] = app.overviewWindow != nil
                    output["settingsRetained"] = app.settingsWindow != nil
                    output["menuRetained"] = app.popover.contentViewController != nil
                    output["cachedFiles"] = model.snapshots.values.reduce(0) { $0 + $1.files.count }
                case "metrics":
                    // Finish any pending long interval here. Reset the timestamp too, so
                    // rendering or cold layout before the boundary cannot leak into the next phase.
                    let boundary = ProcessInfo.processInfo.systemUptime
                    if boundary - last > 0.016 { beats.append((boundary - last) * 1000) }
                    let sorted = beats.sorted()
                    output["samples"] = sorted.count
                    output["maxInterval"] = sorted.last ?? 0
                    output["p95Interval"] = sorted.isEmpty ? 0 : sorted[max(0, Int(ceil(0.95 * Double(sorted.count))) - 1)]
                    output["over50"] = sorted.filter { $0 > 50 }.count
                    output["over100"] = sorted.filter { $0 > 100 }.count
                    beats.removeAll(keepingCapacity: true)
                    last = boundary
                case "check":
                    let items = await model.inspect()
                    output["health"] = items.allSatisfy(\.ok)
                default: throw CocoaError(.coderInvalidValue)
                }
                if line != "inspect" {
                    app.overviewWindow?.contentView?.layoutSubtreeIfNeeded()
                    app.settingsWindow?.contentView?.layoutSubtreeIfNeeded()
                }
                output["elapsed"] = (ProcessInfo.processInfo.systemUptime - start) * 1000
                output["phase"] = String(describing: model.focus.phase)
                output["density"] = model.preferences.density.rawValue
                output["theme"] = model.preferences.theme.rawValue
                output["showMenu"] = model.preferences.presence.menuBar
                output["showDock"] = model.preferences.presence.dock
                output["statusVisible"] = app.item.isVisible
                output["statusWidth"] = app.item.button?.bounds.width ?? 0
                output["dockActive"] = NSApp.activationPolicy() == .regular
                output["pinned"] = model.library.pinned != nil
                output["concurrentSessions"] = model.concurrentSessionCount ?? 0
                output["page"] = app.browser.page.rawValue
                output["browsing"] = model.browsing?.name ?? ""
                output["manual"] = app.browser.inspectingManually(model)
                output["sidebar"] = model.showingSidebar
                output["targets"] = model.focus.targets.map(\.name)
                output["session"] = model.focus.session?.key.id ?? ""
                output["candidates"] = model.focus.candidates.map(\.name)
                output["confirmed"] = model.focus.targets.compactMap { model.focusedSnapshot($0)?.tree.name }
                output["branches"] = model.focus.targets.compactMap { model.focusedSnapshot($0)?.branch }
                output["dirty"] = model.focus.targets.compactMap { model.focusedSnapshot($0)?.files.count }
                output["summaries"] = model.focus.targets.compactMap { model.summaries[$0]?.text }
                output["loading"] = model.loading.count
                output["visibleLabel"] = app.item.button?.title ?? ""
                if app.popover.isShown {
                    output["panelHeight"] = app.popover.contentSize.height
                    output["canScrollMenu"] = menuScrollTarget(app) != nil
                    output["panelFitting"] = app.popover.contentViewController?.view.fittingSize.height ?? 0
                    if let tree = model.focus.targets.first, let current = model.focusedSnapshot(tree) {
                        output["menuCommits"] = app.menuPanel.history(for: current)?.rows.count ?? current.commits.count
                    }
                }
                output["errors"] = model.errors.count
                output["events"] = model.diagnostics.events.count
                output["watching"] = model.watcherWarning == nil
                output["overview"] = model.overviewVisible && app.overviewWindow?.contentView != nil
                if model.overviewVisible && line == "inspect" {
                    let board = app.browser.board
                    output["usageError"] = board.usage.error != nil
                    if let report = board.usage.report {
                        output["usagePeriod"] = report.period.rawValue
                        output["usageSessions"] = report.project.sessions.count
                        output["usageCovered"] = report.project.covered
                        output["usageTotal"] = report.project.measurement?.lifetime.total
                        output["usageDelta"] = report.project.measurement?.period.total
                        output["usageCached"] = report.project.measurement?.period.cached
                        output["usageRows"] = board.listings.map { row in
                            board.tree(for: row).flatMap { report.worktrees[$0]?.measurement?.period.total } ?? -1
                        }
                        output["usageScoped"] = board.usage.tree != nil
                        let filter = board.usage.selection
                        output["usageFiltered"] = filter != nil
                        output["usageVisible"] = board.usage.group?.counts(in: filter)?.total
                        output["rankingTotal"] = board.usage.group?.sessions.compactMap {
                            $0.counts(in: filter)?.total
                        }.reduce(0, +)
                        output["heatmapTotal"] = report.project.distribution.activeDays.map {
                            report.project.distribution[.day($0)].total
                        }.reduce(0, +)
                        if let day = filter?.day, let group = board.usage.group {
                            output["dayTotal"] = group.distribution[.day(day)].total
                            output["hourlyTotal"] = report.dates.hours(on: day).indices.map {
                                group.distribution[.hour(day, $0)].total
                            }.reduce(0, +)
                        }
                        output["usageSelected"] = board.usage.selectedSessionID != nil
                        output["usageByTree"] = board.usage.byTree
                        output["timelineTotal"] = report.timeline.values.reduce(0, +)
                    }
                    if model.showingSidebar {
                        output["drawerTrees"] = model.groups.compactMap { app.browser.filtered($0, model: model) }
                            .flatMap(\.trees).map(\.name)
                    }
                    output["activityBusy"] = board.loading
                    output["activityError"] = board.inventoryError != nil || board.sessionError != nil
                    output["worktreeBranches"] = board.listings.map { $0.branch ?? "HEAD" }
                    output["worktreeFileCounts"] = board.listings.map { row in
                        board.tree(for: row).flatMap(model.overviewStatus)?.fileCount ?? -1
                    }
                    output["worktreeEditors"] = board.listings.map { row in
                        board.tree(for: row).flatMap { board.editors[$0]?.map(\.name) } ?? []
                    }
                    let graph = app.browser.history
                    output["commits"] = graph.rows.count
                    output["allBranches"] = graph.allLocal
                    output["pagePending"] = graph.fetching
                    output["historyMatches"] = graph.matches.count
                    output["result"] = graph.position
                    output["historySelected"] = graph.selected?.shortHash ?? ""
                    output["historyFiles"] = graph.details?.files.count ?? -1
                    output["historyError"] = graph.error != nil || graph.detailError != nil
                    output["readingSize"] = Int(model.preferences.readingSize.title)
                    let content = app.overviewWindow?.contentView
                    let editor: PatchEditor? = child(of: content, matching: { !$0.isEditable && $0.column != .old })
                    let before: PatchEditor? = child(of: content, matching: { !$0.isEditable && $0.column == .old })
                    let raw = editor?.column == .raw
                    func added(_ line: String) -> Bool {
                        if raw { return editor?.string.contains("+" + line) == true }
                        return editor?.rows.contains { $0?.kind == .added && $0?.text.contains(line) == true } == true
                    }
                    func aligned(_ view: PatchEditor) -> Bool {
                        let origins = view.lineOrigins()
                        return !view.rows.isEmpty && origins.count == view.offsets.count &&
                            zip(origins, view.offsets).allSatisfy { abs($0 - $1) < 0.75 }
                    }
                    output["patch"] = editor?.string.isEmpty == false
                    output["raw"] = raw && editor?.string.contains("diff --git") == true
                    output["numbered"] = editor?.rows.contains { $0?.new != nil || $0?.old != nil } == true
                    output["splitPatch"] = before != nil && editor?.column == .new
                    output["alignedPatch"] = editor.map(aligned) == true && (before.map(aligned) ?? true)
                        && (before == nil || editor?.offsets == before?.offsets)
                    output["wordMarks"] = editor?.rows.reduce(0) { $0 + ($1?.marks.count ?? 0) } ?? 0
                    output["inWorktree"] = added("let limit = 42")
                    output["inIndex"] = added("let interval = 400")
                    output["historicalPatch"] = graph.file != nil && added("let tz =")
                    output["rows"] = child(of: app.overviewWindow?.contentView, matching: {
                        (table: NSTableView) in table.delegate is ChangeTable.Coordinator
                    })?.numberOfRows ?? 0
                }
                output["orderedOverview"] = app.overviewWindow?.isVisible ?? false
                output["orderedSettings"] = app.settingsWindow?.isVisible ?? false
                output["invisible"] = [app.overviewWindow, app.settingsWindow].compactMap { $0 }
                    .allSatisfy { $0.alphaValue == 0 && $0.ignoresMouseEvents }
                output["settings"] = app.settingsOpen && app.settingsWindow?.contentView != nil
                output["commands"] = GitClient.commandCount
                output["activated"] = NSApp.isActive
                emit(output)
            } catch { emit(["failure": error.localizedDescription]) }
        }
        pulse?.invalidate()
        model.stop()
        emit(["quit": true])
        NSApp.terminate(nil)
    }

    /// Updating the page count can precede AppKit laying out the appended rows.
    private func menuScrollTarget(_ app: AppDelegate) -> (NSView, NSRect)? {
        guard let scroll: NSScrollView = child(of: app.popover.contentViewController?.view, matching: {
            ($0.documentView?.bounds.height ?? 0) > $0.contentSize.height + 1
        }), let document = scroll.documentView else { return nil }
        let end = document.isFlipped ? document.bounds.maxY - 1 : document.bounds.minY
        let rect = NSRect(x: document.bounds.midX, y: end, width: 1, height: 1)
        return document.visibleRect.contains(rect) ? nil : (document, rect)
    }

    private func child<V: NSView>(of view: NSView?, matching: (V) -> Bool) -> V? {
        guard let view else { return nil }
        if let match = view as? V, matching(match) { return match }
        for nested in view.subviews {
            if let found = child(of: nested, matching: matching) { return found }
        }
        return nil
    }

    private func render(_ view: NSView, name: String) throws {
        view.layoutSubtreeIfNeeded()
        guard view.bounds.width > 0, view.bounds.height > 0,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw CocoaError(.coderInvalidValue) }
        view.cacheDisplay(in: view.bounds, to: rep)
        // Preserve the native backing scale for small labels in the menu and graph.
        guard let image = rep.cgImage, let context = CGContext(data: nil, width: image.width,
            height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw CocoaError(.coderInvalidValue) }
        let rect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.setFillColor(NSColor.windowBackgroundColor.cgColor)
        context.fill(rect)
        context.draw(image, in: rect)
        guard let output = context.makeImage(),
              let data = NSBitmapImageRep(cgImage: output).representation(using: .png, properties: [:])
        else { throw CocoaError(.fileWriteUnknown) }
        try data.write(to: directory.appendingPathComponent(name + ".png"), options: .atomic)
    }

    private func emit(_ payload: [String: Any]) {
        do {
            var data = try JSONSerialization.data(withJSONObject: payload)
            data.append(10)
            FileHandle.standardOutput.write(data)
        } catch { fatalError("Verification output could not be serialized.") }
    }
}
