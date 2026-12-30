import SwiftUI

@MainActor @Observable
final class BrowserState {
    static let sidebarSplitWidth: CGFloat = 952
    var history = HistoryReader()
    let board = ActivityBoard()
    var page: DetailPage = .history {
        didSet {
            if oldValue == .usage && page != .usage { board.usage.clear() }
        }
    }
    var search = ""
    var filter: TreeFilter = .all
    private var expandedRepositories: [String: Bool] = [:]
    func expanded(_ id: String, browsing: Worktree?) -> Bool {
        if !search.isEmpty || filter != .all { return true }
        return expandedRepositories[id] ?? (browsing == nil || id == browsing?.repositoryID)
    }

    func toggle(_ id: String, browsing: Worktree?) {
        expandedRepositories[id] = !expanded(id, browsing: browsing)
    }

    func revealWorktrees(_ model: ScopeModel) {
        search = ""
        filter = .all
        if let id = model.browsing?.repositoryID { expandedRepositories[id] = true }
        model.showingSidebar = true
    }

    func showUsage(for tree: Worktree, editorID: String? = nil, model: ScopeModel) {
        if model.browsing?.repositoryID != tree.repositoryID {
            select(tree, model: model, page: .usage)
        } else {
            page = .usage
        }
        if let editorID { board.usage.openEditor(editorID) }
        else { board.usage.open(tree) }
    }

    func filtered(_ group: SidebarRepository, model: ScopeModel) -> SidebarRepository? {
        let search = self.search.trimmingCharacters(in: .whitespacesAndNewlines)
        let all = search.isEmpty || group.name.localizedCaseInsensitiveContains(search)
        var result = group
        result.trees = group.trees.filter { matches($0, search: all ? "" : search, model: model) }
        return result.trees.isEmpty ? nil : result
    }

    private func matches(_ tree: Worktree, search: String, model: ScopeModel) -> Bool {
        let snapshot = model.overviewStatus(tree)
        let editors = board.editors[tree] ?? []
        guard filter.matches(editing: !editors.isEmpty, status: snapshot) else { return false }
        return search.isEmpty || tree.root.localizedCaseInsensitiveContains(search) ||
            snapshot?.branchLabel.localizedCaseInsensitiveContains(search) == true ||
            board.listing(for: tree)?.title.localizedCaseInsensitiveContains(search) == true ||
            editors.contains { $0.name.localizedCaseInsensitiveContains(search) }
    }

    var fileQuery = ""
    var rawPatch = false
    var cachedPatch = false
    var selectedFile: Data? { didSet { if selectedFile != oldValue { cachedPatch = false } } }
    var fileListShown: Bool?
    var splitPatch: Bool?
    var sessionPanel = false
    private var automaticTree: Worktree?

    func select(_ tree: Worktree, model: ScopeModel, page: DetailPage = .history) {
        automaticTree = nil
        self.page = page
        if model.browsing != tree {
            board.clear()
            fileQuery = ""
            history.clear()
            cachedPatch = false
            selectedFile = nil
            fileListShown = nil
        }
        model.browse(tree)
    }

    /// Only an automatically displayed inspector follows subsequent session changes.
    /// Picking a repository in the sidebar leaves it open independently of the status item.
    func selectInitial(_ model: ScopeModel) {
        guard model.browsing == nil || model.browsing == automaticTree else { return }
        if model.focus.phase == .ready, let tree = model.focus.targets.first {
            if let current = model.browsing, model.focus.targets.contains(current) { return }
            follow(tree, model: model)
        } else {
            if model.browsing != nil {
                model.browse(nil)
                automaticTree = nil
                board.clear()
                history.clear()
            }
        }
    }

    func follow(_ tree: Worktree, model: ScopeModel) {
        select(tree, model: model, page: page)
        if model.browsing == tree { automaticTree = tree }
    }

    func inspectingManually(_ model: ScopeModel) -> Bool {
        model.browsing != nil && model.browsing != automaticTree
    }
}

struct OverviewView: View {
    @State private var mountInspector = false
    let model: ScopeModel
    @Bindable var browser: BrowserState
    let actions: WindowActions

    var body: some View {
        Group {
            if model.overviewVisible { visibleWindow }
            else { Color.clear }
        }
    }

    private var activityRequest: ActivityBoard.Request? {
        guard model.showingSidebar || browser.page == .usage else { return nil }
        if let tree = model.browsing {
            guard model.errors[tree] == nil, let snapshot = model.snapshots[tree] else { return nil }
            return ActivityBoard.Request(snapshot: snapshot, model: model)
        }
        return model.showingSidebar ? ActivityBoard.Request(snapshot: nil, model: model) : nil
    }

    private var visibleWindow: some View {
        let request = activityRequest
        return GeometryReader { proxy in
            let narrow = proxy.size.width < BrowserState.sidebarSplitWidth
            VStack(spacing: 0) {
                toolbar(width: proxy.size.width, narrow: narrow)
                Hairline()
                HStack(spacing: 0) {
                    if model.showingSidebar {
                        ProjectSidebar(model: model, browser: browser, actions: actions, dismissOnPick: narrow)
                            .frame(width: narrow ? nil : min(max(proxy.size.width * 0.25, 254), 336))
                            .background(Ink.sidebar)
                        if !narrow { Hairline(vertical: true) }
                    }
                    if !narrow || !model.showingSidebar {
                        workspace
                    }
                }
                .environment(\.workspaceSpacing, WorkspaceSpacing(compact: proxy.size.height < 628))
                .background(Ink.paper)
                Hairline()
                sessionStrip
            }
        }
        .foregroundStyle(Ink.main).tint(Ink.accent).background(Ink.canvas).ignoresSafeArea()
        .task(id: request) {
            if let request { await browser.board.observe(request, model: model) }
            else if !Task.isCancelled { browser.board.clear(keepingDisclosure: browser.page == .usage) }
        }
        .onChange(of: model.focus.phase, initial: true) { _, _ in
            if model.overviewVisible { browser.selectInitial(model) }
        }
        .onChange(of: model.focus.targets) { _, _ in
            if model.overviewVisible { browser.selectInitial(model) }
        }
        .onExitCommand {
            if browser.page == .history && browser.history.file != nil { browser.history.file = nil }
            else if browser.page == .history && browser.history.selected != nil { browser.history.select(nil) }
            else if browser.page == .changes && browser.fileListShown == true { browser.fileListShown = false }
            else if browser.page == .usage && browser.board.usage.stepBack() { return }
            else if model.showingSidebar { model.showingSidebar = false }
            else { NSApp.keyWindow?.performClose(nil) }
        }
        .sheet(isPresented: $browser.sessionPanel) {
            SessionPanel(model: model, browser: browser, actions: actions)
        }
    }

    private func toolbar(width: CGFloat, narrow: Bool) -> some View {
        let compact = width < 920
        let tabWidth: CGFloat = compact ? 83 : 122
        let side = (width - 3 * tabWidth - 12) / 2
        return ZStack {
            Button { model.showingSidebar.toggle() } label: {
                HStack(spacing: 12) {
                    Image(systemName: "sidebar.left")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(model.showingSidebar ? Ink.accent : Ink.muted)
                    if let tree = model.browsing {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(tree.displayName).font(.system(size: 17, weight: .bold))
                            HStack(spacing: 4) {
                                Image(systemName: tree.isBare ? "archivebox" : "arrow.triangle.branch")
                                Text(model.snapshots[tree]?.branchLabel ?? tree.kind)
                            }.font(.system(size: 13, weight: .medium)).foregroundStyle(Ink.muted)
                        }.lineLimit(1).truncationMode(.middle)
                    } else {
                        Text("GitScope").font(.system(size: 17, weight: .bold, design: .rounded))
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain).keyboardShortcut("s", modifiers: [.command, .control])
            .help("展开或收起工作树 ⌃⌘S" + (model.browsing.map { "\n" + $0.root } ?? ""))
            .accessibilityLabel("仓库与工作树")
            .contextMenu {
                Button("添加项目…", action: actions.selectFolder)
                if let tree = model.browsing {
                    Button("在 Finder 中显示") { SystemAction.reveal(tree.root) }
                    Button("复制完整路径") { SystemAction.copy(tree.root) }
                }
            }
            .frame(width: side - 100)
            .padding(.leading, 84).frame(maxWidth: .infinity, alignment: .leading)
            if let tree = model.browsing {
                HStack(spacing: 2) {
                    ForEach(DetailPage.allCases, id: \.self) { page in
                        let current = browser.page == page && !(narrow && model.showingSidebar)
                        let count = page == .changes ? model.overviewStatus(tree)?.fileCount ?? 0 : 0
                        Button {
                            if current && page == .usage {
                                browser.board.usage.showProject()
                                browser.board.usage.clearSelection()
                            }
                            if narrow { model.showingSidebar = false }
                            browser.page = page
                            browser.fileListShown = nil
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: page.icon).font(.system(size: 15, weight: .medium))
                                Text(compact && page == .usage ? "用量" : page.rawValue)
                                if !compact && count > 0 {
                                    Text(count > 999 ? "999+" : String(count))
                                        .font(.system(size: 12, weight: .bold).monospacedDigit())
                                        .foregroundStyle((model.overviewStatus(tree)?.conflicts ?? 0) > 0 ? Ink.red : Ink.accent)
                                }
                            }
                            .font(.system(size: 15, weight: current ? .bold : .medium)).lineLimit(1)
                            .foregroundStyle(current ? Ink.accent : Ink.muted)
                            .frame(width: tabWidth, height: 62)
                            .overlay(alignment: .bottom) {
                                if current { Rectangle().fill(Ink.chart).frame(height: 3).padding(.horizontal, 8) }
                            }
                            .contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityAddTraits(current ? .isSelected : [])
                    }
                }
            }
            HStack(spacing: 4) {
                if let tree = model.browsing {
                    if model.loading.contains(tree) { ProgressView().controlSize(.small) }
                    let pinned = model.library.pinned == tree
                    IconButton(pinned ? "取消固定并恢复跟随" : "固定此工作树", pinned ? "pin.fill" : "pin") {
                        if pinned { model.unpin() } else { model.pin(tree) }
                    }.foregroundStyle(pinned ? Ink.accent : Ink.muted).disabled(!pinned && model.errors[tree] != nil)
                }
                IconButton("刷新 ⌘R", "arrow.clockwise") {
                    if browser.page == .history { browser.history.refresh(allLocal: browser.history.allLocal) }
                    model.poll(refresh: true)
                    model.refreshOverview(force: true)
                }.keyboardShortcut("r")
                IconButton("设置 ⌘,", "gearshape", action: actions.settings).keyboardShortcut(",")
            }.foregroundStyle(Ink.muted).padding(.trailing, 16)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }.frame(height: 62).background(Ink.paper)
    }

    private var workspace: some View {
        VStack(spacing: 0) {
            if let notice = model.notice ?? model.storeWarning ?? model.watcherWarning {
                HStack {
                    ReadIssue(message: notice).lineLimit(3)
                    if model.notice != nil {
                        IconButton("关闭提示", "xmark") { model.notice = nil }
                    }
                }.padding(.vertical, 6).padding(.horizontal, 18)
                Hairline()
            }
            Group {
                if !mountInspector {
                    // Let the toolbar appear before mounting the AppKit table and diff editor.
                    Ink.paper.task {
                        await Task.yield()
                        if !Task.isCancelled { mountInspector = true }
                    }
                } else if let tree = model.browsing { inspector(tree) }
                else { welcome }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var sessionStrip: some View {
        HStack(spacing: 12) {
            Button { browser.sessionPanel = true } label: {
                HStack(spacing: 7) {
                    let uncertain = model.focus.phase == .choice || model.focus.phase == .unavailable
                    let tone = uncertain ? Ink.gold : Ink.accent
                    Image(systemName: model.focus.symbol).font(.system(size: 13, weight: .medium))
                        .foregroundStyle(tone)
                    Text(model.focus.shortTitle).fontWeight(.semibold).foregroundStyle(tone).fixedSize()
                    if let detail = model.focus.session?.name ?? model.focus.targets.first?.displayName {
                        Text(detail.singleLine).lineLimit(1).truncationMode(.middle)
                    }
                    Image(systemName: "chevron.up").font(.system(size: 10, weight: .bold))
                }.frame(height: 34).contentShape(Rectangle())
            }.buttonStyle(.plain).help("核对会话、选择仓库或切换工作树")
            if let tree = model.focus.targets.first, browser.inspectingManually(model) {
                Button(tree == model.browsing ? "继续跟随" : "查看跟随目标") { browser.follow(tree, model: model) }
                    .buttonStyle(.plain).foregroundStyle(Ink.accent).fixedSize()
            }
            Spacer(minLength: 0)
            if let tree = model.browsing, let snapshot = model.snapshots[tree] {
                if model.errors[tree] == nil {
                    if snapshot.stash > 0 {
                        Label("\(snapshot.stash)", systemImage: "archivebox").fixedSize().help("贮藏")
                    }
                    if !tree.isBare { UpstreamLine(value: snapshot.upstream).frame(maxWidth: 260, alignment: .trailing) }
                }
                RelativeRead(date: snapshot.readAt).fixedSize()
            }
        }.font(.system(size: 13)).foregroundStyle(Ink.muted)
            .padding(.horizontal, 17).frame(height: 34).background(Ink.paper)
    }

    @ViewBuilder private var welcome: some View {
        if model.focus.phase == .identifying {
            ProgressView("正在核对会话与工作树…").controlSize(.small)
        } else if let session = model.focus.session, model.focus.phase == .choice {
            ScrollView {
                VStack(alignment: .leading, spacing: 13) {
                    Label("为这条会话选择仓库", systemImage: "scope")
                        .font(Ink.headline)
                    Text(session.name ?? session.cwd).lineLimit(2).foregroundStyle(Ink.muted)
                    CandidateSelector(model: model, session: session, actions: actions)
                        .id(session.key)
                }.frame(maxWidth: 548).padding(25).frame(maxWidth: .infinity)
            }
        } else {
            VStack(spacing: 19) {
                ScopeMark(side: 48).frame(width: 84, height: 84)
                    .background(Ink.graphite, in: RoundedRectangle(cornerRadius: 24))
                Text("打开一个本地项目").font(Ink.headline)
                Text(model.focus.reason).multilineTextAlignment(.center).foregroundStyle(Ink.muted)
                    .lineLimit(4).help(model.focus.reason).frame(maxWidth: 380)
                HStack(spacing: 12) {
                    Button(action: actions.selectFolder) { Label("添加项目", systemImage: "folder.badge.plus") }
                        .buttonStyle(ScopeButtonStyle(kind: .primary))
                    if model.focus.session != nil {
                        Button("为会话选择目录") { browser.sessionPanel = true }.buttonStyle(ScopeButtonStyle())
                    } else if !model.showingSidebar && !model.knownTrees.isEmpty {
                        Button("查看仓库") { model.showingSidebar = true }.buttonStyle(ScopeButtonStyle())
                    } else {
                        Button("重新识别") { model.poll(refresh: true) }.buttonStyle(ScopeButtonStyle())
                    }
                }
            }.padding(26)
        }
    }

    @ViewBuilder private func inspector(_ tree: Worktree) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let error = model.errors[tree] {
                VStack(spacing: 15) {
                    Text(tree.displayName).font(Ink.headline)
                    ReadIssue(message: error, last: model.snapshots[tree]?.readAt).frame(maxWidth: 360)
                    Button("重试") { model.request(tree, priority: true) }.buttonStyle(ScopeButtonStyle())
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let snapshot = model.snapshots[tree] {
                switch browser.page {
                case .history:
                    HistoryView(snapshot: snapshot, git: model.git, preferences: model.preferences,
                                browser: browser, reader: browser.history)
                        .id(ObjectIdentifier(browser.history)).id(tree.id + (snapshot.head ?? ""))
                case .usage:
                    let context = ActivityBoard.Request(snapshot: snapshot, model: model)
                    let trees = browser.board.context == context ? browser.board.trees : []
                    let request = UsageBoard.Request(trees: trees, period: browser.board.usage.period, context: context)
                    TokenUsageView(board: browser.board, preferences: model.preferences) {
                        model.refreshOverview(force: true)
                    }
                    .id(tree.id)
                    .task(id: request) { await browser.board.usage.observe(request, model: model) }
                case .changes:
                    FileChangesView(snapshot: snapshot, browser: browser, git: model.git, preferences: model.preferences)
                        .id(tree.id)
                }
            } else {
                ProgressView("正在读取工作树…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

extension DetailPage {
    var icon: String {
        switch self {
        case .changes: "doc.text"
        case .history: "point.topleft.down.to.point.bottomright.curvepath"
        case .usage: "chart.bar.fill"
        }
    }
}

struct ProjectSidebar: View {
    let model: ScopeModel
    @Bindable var browser: BrowserState
    let actions: WindowActions
    let dismissOnPick: Bool
    @Environment(\.workspaceSpacing) private var spacing
    @State private var removing: ProjectGroup?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                ScopeSearch(placeholder: "搜索仓库、分支或会话", query: $browser.search, prominent: true)
                if model.scanning { ProgressView().controlSize(.small).frame(width: 30) }
                else {
                    IconButton("添加项目 ⌘O", "plus", action: actions.selectFolder)
                        .keyboardShortcut("o").foregroundStyle(Ink.accent)
                        .frame(width: 35, height: 35)
                }
            }.padding(.horizontal, 16).padding(.top, spacing.inset)
            ScopeSegments(label: "筛选工作树", selection: $browser.filter)
                .padding(.horizontal, 13).padding(.vertical, 7)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    let groups = model.groups
                    let visible = groups.compactMap { browser.filtered($0, model: model) }
                    ForEach(visible) { group in
                        let selected = group.id == model.browsing?.repositoryID
                        let collapsed = !browser.expanded(group.id, browsing: model.browsing)
                        HStack(spacing: 6) {
                            Button {
                                browser.toggle(group.id, browsing: model.browsing)
                            } label: {
                                HStack(spacing: 7) {
                                    Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                                        .font(.system(size: 11, weight: .semibold)).frame(width: 12)
                                    Image(systemName: "folder.fill")
                                        .foregroundStyle(selected ? Ink.accent : Ink.muted).font(.system(size: 15))
                                    Text(group.name.singleLine).font(.system(size: 15, weight: .bold))
                                        .lineLimit(1).truncationMode(.middle).foregroundStyle(Ink.main)
                                    Spacer(minLength: 0)
                                    if collapsed {
                                        if group.trees.contains(where: { (model.overviewStatus($0)?.conflicts ?? 0) > 0 }) {
                                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Ink.red)
                                                .accessibilityLabel("有冲突")
                                        }
                                        Text("\(group.trees.count)").font(.system(size: 13)).monospacedDigit()
                                    }
                                }.contentShape(Rectangle())
                            }.buttonStyle(.plain).help(group.directory)
                            .accessibilityLabel(group.name + "，\(group.trees.count) 棵工作树")
                            .accessibilityValue(collapsed ? "已收起" : "已展开")
                            .disabled(!browser.search.isEmpty || browser.filter != .all)
                            if selected, let error = browser.board.sessionError ?? browser.board.inventoryError {
                                Button { model.refreshOverview(force: true) } label: {
                                    Image(systemName: "exclamationmark.circle").foregroundStyle(Ink.gold)
                                }.buttonStyle(.plain).help("编辑状态暂不可用 · 点击重试\n" + error)
                                    .accessibilityLabel("重试核对工作树和编辑会话")
                            }
                            if let warning = model.repositoryWarnings[group.id] {
                                Image(systemName: "exclamationmark.triangle").foregroundStyle(Ink.gold)
                                    .help("工作树列表未更新 · " + warning)
                            }
                            if !group.projects.isEmpty { options(group.projects) }
                        }.foregroundStyle(Ink.muted).padding(.horizontal, 16).frame(height: 33).padding(.top, 6)
                        if !collapsed {
                            ForEach(group.trees) { tree in
                                SidebarTree(model: model, browser: browser, tree: tree,
                                            repositoryName: group.name, dismissOnPick: dismissOnPick)
                            }
                            ForEach(unavailable(in: group), id: \.path) { row in
                                UnavailableTree(row: row)
                            }
                        }
                    }
                    if visible.isEmpty {
                        VStack(spacing: 12) {
                            Image(systemName: "folder.badge.questionmark").font(.system(size: 28))
                            Text(groups.isEmpty ? "尚未添加项目" : "没有匹配的仓库").font(.system(size: 14))
                            if !groups.isEmpty {
                                Button("清除筛选") { browser.search = ""; browser.filter = .all }
                                    .buttonStyle(.plain).foregroundStyle(Ink.accent)
                            }
                        }.frame(maxWidth: .infinity).padding(.top, 40).foregroundStyle(Ink.muted)
                    }
                }.padding(.bottom, 15)
            }
        }
        .alert(item: $removing) { group in
            Alert(title: Text("停止监控「\(group.name)」？"),
                  message: Text("目录和 Git 文件会保留。\n" + group.directory),
                  primaryButton: .destructive(Text("移除")) { model.removeProject(group) },
                  secondaryButton: .cancel(Text("取消")))
        }
    }

    private func options(_ projects: [ProjectGroup]) -> some View {
        Menu {
            if projects.count == 1, let project = projects.first {
                projectActions(project)
            } else {
                ForEach(projects) { project in
                    Menu(project.directory.singleLine) { projectActions(project) }
                }
            }
        } label: { Image(systemName: "ellipsis") }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("管理监控目录").help("管理监控目录")
    }

    @ViewBuilder private func projectActions(_ group: ProjectGroup) -> some View {
        Text(group.directory.singleLine)
        Button("重新扫描") { model.addProject(group.directory, nested: group.nested) }
        Button(group.nested ? "隐藏嵌套仓库" : "包含嵌套仓库") {
            model.addProject(group.directory, nested: !group.nested)
        }
        Button("在 Finder 中显示") { SystemAction.reveal(group.directory) }
        Divider()
        Button("从监控列表移除此目录…") { removing = group }
    }

    private func unavailable(in group: SidebarRepository) -> [TreeListing] {
        guard browser.search.isEmpty, browser.filter == .all else { return [] }
        let roots = Set(group.trees.map(\.root))
        let listings = group.id == model.browsing?.repositoryID && !browser.board.listings.isEmpty
            ? browser.board.listings : model.repositoryListings[group.id] ?? []
        return listings.filter {
            let root = WorkspaceScope.stablePath($0.path)
            return !$0.bare && !roots.contains(root) && model.library.allowsPath(root)
        }
    }
}

/// Uses the same picker as the status popover, so a hidden menu item never blocks a binding.
private struct SessionPanel: View {
    let model: ScopeModel
    let browser: BrowserState
    let actions: WindowActions
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack(spacing: 9) {
                Image(systemName: model.focus.symbol).foregroundStyle(Ink.green)
                Text(model.focus.shortTitle).font(.title3.bold())
                Spacer()
                Button("完成") { dismiss() }.buttonStyle(ScopeButtonStyle(compact: true)).keyboardShortcut(.cancelAction)
            }
            if let session = model.focus.session {
                Text(session.name ?? "本地会话").font(.headline).lineLimit(2)
                Text(session.cwd).font(Ink.mono).foregroundStyle(Ink.muted).lineLimit(1)
                    .truncationMode(.middle).help(session.cwd).textSelection(.enabled)
                if !model.focus.evidence.isEmpty {
                    Text(model.focus.evidence).font(.callout).foregroundStyle(Ink.muted).lineLimit(2).help(model.focus.evidence)
                }
            }
            if let session = model.focus.session, model.inPicker || model.focus.phase == .choice {
                CandidateSelector(model: model, session: session, actions: actions).id(session.key)
            } else {
                Text(model.focus.reason).lineLimit(4).help(model.focus.reason)
                if !model.focus.targets.isEmpty {
                    ScrollView {
                        LazyVStack(spacing: 6) {
                            ForEach(model.focus.targets) { tree in
                                Button {
                                    browser.follow(tree, model: model)
                                    dismiss()
                                } label: {
                                    TreeSnippet(model: model, tree: tree, relativeTo: model.focus.session?.cwd, focused: true)
                                        .padding(9).background(Ink.canvas, in: RoundedRectangle(cornerRadius: 8))
                                        .contentShape(Rectangle())
                                }.buttonStyle(.plain)
                            }
                        }
                    }.frame(height: min(191, CGFloat(model.focus.targets.count) * 61))
                }
                HStack {
                    if model.library.pinned != nil {
                        Button("恢复跟随") { model.unpin() }
                    } else if model.focus.session != nil {
                        Button("更换仓库") { model.openPicker() }
                    } else {
                        Button("重新识别") { model.poll(refresh: true) }
                    }
                }.buttonStyle(ScopeButtonStyle(kind: .primary))
            }
        }.padding(20).frame(width: 468).background(Ink.paper)
            .onDisappear { if model.inPicker { model.closePicker() } }
    }
}
