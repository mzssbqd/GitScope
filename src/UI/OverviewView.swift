import SwiftUI

enum RepositoryFilter: String, CaseIterable {
    case all = "全部"
    case dirty = "有改动"
    case conflicts = "冲突"
}

@MainActor @Observable
final class BrowserState {
    let history = HistoryReader()
    var page: DetailPage = .changes
    var search = ""
    var filter: RepositoryFilter = .all
    var fileQuery = ""
    var rawPatch = false
    var cachedPatch = false
    var selectedFile: Data? { didSet { if selectedFile != oldValue { cachedPatch = false } } }
    var compactDetail = false
    var showingSidebar = true
    var sessionPanel = false
    private var automaticTree: Worktree?

    func select(_ tree: Worktree, model: ScopeModel, page: DetailPage = .changes) {
        automaticTree = nil
        self.page = page
        if model.browsing != tree {
            fileQuery = ""
            history.clear()
            cachedPatch = false
            selectedFile = nil
            compactDetail = false
        }
        model.browse(tree)
    }

    /// Only an automatically displayed inspector follows subsequent session changes.
    /// Picking a repository in the sidebar leaves it open independently of the status item.
    func selectInitial(_ model: ScopeModel) {
        guard model.browsing == nil || model.browsing == automaticTree else { return }
        if model.focus.phase == .ready, let tree = model.focus.targets.first {
            if tree != model.browsing { follow(tree, model: model) }
        } else {
            if model.browsing != nil {
                model.browse(nil)
                automaticTree = nil
                history.clear()
            }
            if model.focus.phase == .inactive, let tree = model.library.projects.flatMap(\.trees).first(where: model.library.allows) {
                select(tree, model: model, page: page)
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
            if model.overviewVisible {
                GeometryReader { geometry in
                    let narrow = geometry.size.width < 940
                    let sidebar = browser.showingSidebar && !narrow
                    HStack(spacing: 9) {
                        NavigationRail(model: model, browser: browser, actions: actions,
                                       showProjects: narrow && browser.showingSidebar)
                        if browser.showingSidebar {
                            ProjectSidebar(model: model, browser: browser, actions: actions, dismissOnPick: narrow)
                                .frame(width: sidebar ? min(max(geometry.size.width * 0.236, 258), 314) : nil)
                                .island()
                        }
                        if !narrow || !browser.showingSidebar {
                            workspace
                        }
                    }
                    .padding(8).background(Ink.canvas)
                    .onAppear { if narrow { browser.showingSidebar = false } }
                    .onChange(of: narrow) { _, compact in browser.showingSidebar = !compact }
                }
                .onChange(of: model.focus.phase, initial: true) { _, _ in browser.selectInitial(model) }
                .onChange(of: model.focus.targets) { _, _ in browser.selectInitial(model) }
                .onExitCommand {
                    if browser.history.selected != nil { browser.history.select(nil) }
                    else if browser.compactDetail { browser.compactDetail = false }
                    else { NSApp.keyWindow?.performClose(nil) }
                }
                .sheet(isPresented: $browser.sessionPanel) {
                    SessionPanel(model: model, browser: browser, actions: actions)
                }
            } else { Color.clear }
        }.foregroundStyle(Ink.main).tint(Ink.blue).ignoresSafeArea()
    }

    private var workspace: some View {
        VStack(spacing: 9) {
            topBar
            if let notice = model.notice ?? model.storeWarning ?? model.watcherWarning {
                HStack {
                    ReadIssue(message: notice).lineLimit(3)
                    if model.notice != nil {
                        IconButton("关闭提示", "xmark") { model.notice = nil }
                    }
                }.padding(.vertical, 6).padding(.horizontal, 18).island(radius: 15)
            }
            Group {
                if !mountInspector {
                    // Let the navigation and repository header appear before mounting
                    // the AppKit table and its first diff editor on a new window.
                    Ink.paper.island().task {
                        await Task.yield()
                        if !Task.isCancelled { mountInspector = true }
                    }
                } else if let tree = model.browsing { inspector(tree) }
                else { welcome }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            sessionStrip
        }
    }

    private var topBar: some View {
        HStack(spacing: 9) {
            HStack(spacing: 12) {
                if let tree = model.browsing {
                    RepositoryIcon(tree: tree, side: 43)
                    let snapshot = model.snapshots[tree]
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(tree.displayName).font(.system(size: 17, weight: .semibold))
                            if model.library.pinned == tree {
                                Image(systemName: "pin.fill").font(.caption).foregroundStyle(Ink.blue)
                            }
                        }
                        HStack(spacing: 6) {
                            if let snapshot {
                                Image(systemName: tree.isBare ? "archivebox" : "arrow.triangle.branch")
                                Text(snapshot.branchLabel)
                            } else { Text(tree.kind) }
                            if let snapshot, snapshot.stash > 0 {
                                Text("·   贮藏 \(snapshot.stash)").fixedSize()
                            }
                        }.font(.system(size: 13.5, weight: .medium)).foregroundStyle(Ink.muted)
                    }.lineLimit(1).truncationMode(.middle).layoutPriority(2)
                    Spacer(minLength: 2)
                    if model.loading.contains(tree) { ProgressView().controlSize(.small) }
                    if let snapshot, model.errors[tree] == nil {
                        ViewThatFits(in: .horizontal) {
                            VStack(alignment: .trailing, spacing: 4) {
                                Text(snapshot.headline).font(.system(size: 13.5, weight: .semibold))
                                    .foregroundStyle(snapshot.conflicts > 0 ? Ink.red : snapshot.files.isEmpty ? Ink.teal : Ink.blue)
                                UpstreamLine(value: snapshot.upstream).foregroundStyle(Ink.muted)
                            }.fixedSize()
                            Text(snapshot.headline).font(Ink.caption).lineLimit(1).fixedSize()
                            EmptyView()
                        }
                    }
                } else {
                    ScopeMark(side: 25).frame(width: 42, height: 42).background(Ink.focus, in: Circle())
                    Text("GitScope").font(Ink.headline)
                    Spacer()
                }
            }.padding(.leading, 9).padding(.trailing, 20).frame(height: 61).island(radius: 31)
                .help(model.browsing?.root ?? "GitScope")
                .contextMenu {
                    if let tree = model.browsing {
                        Button("复制完整路径") { SystemAction.copy(tree.root) }
                        Button("在 Finder 中显示") { SystemAction.reveal(tree.root) }
                    }
                }
            HStack(spacing: 6) {
                if let tree = model.browsing {
                    let fixed = model.library.pinned == tree
                    IconButton(fixed ? "取消固定并恢复跟随" : "固定到这个工作树", fixed ? "pin.fill" : "pin") {
                        if fixed { model.unpin() } else { model.pin(tree) }
                    }.foregroundStyle(fixed ? Ink.blue : Ink.main).disabled(!fixed && model.errors[tree] != nil)
                    IconButton("在 Finder 中显示", "folder") { SystemAction.reveal(tree.root) }
                }
                IconButton("刷新 ⌘R", "arrow.clockwise") {
                    if browser.page == .history { browser.history.refresh(allLocal: browser.history.allLocal) }
                    model.poll(refresh: true)
                    model.refreshOverview(force: true)
                }.keyboardShortcut("r")
            }.font(.title3).padding(.horizontal, 14).frame(height: 61).island(radius: 31)
        }
    }

    private var sessionStrip: some View {
        HStack(spacing: 11) {
            Button { browser.sessionPanel = true } label: {
                HStack(spacing: 8) {
                    let uncertain = model.focus.phase == .choice || model.focus.phase == .unavailable
                    let tone = uncertain ? Ink.gold : Ink.blue
                    Image(systemName: model.focus.symbol).font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(tone).frame(width: 29, height: 29)
                        .background(tone.opacity(0.1), in: Circle())
                    Text(model.focus.shortTitle).fontWeight(.semibold).foregroundStyle(tone).fixedSize()
                    if let detail = model.focus.session?.name ?? model.focus.targets.first?.displayName {
                        Text(detail.singleLine).lineLimit(1).truncationMode(.middle)
                    }
                    Image(systemName: "chevron.up").font(.system(size: 10, weight: .bold))
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).help("核对会话、选择仓库或切换工作树")
            Spacer(minLength: 0)
            if let tree = model.focus.targets.first, browser.inspectingManually(model) {
                Button(tree == model.browsing ? "继续跟随" : "查看跟随目标") { browser.follow(tree, model: model) }
                    .buttonStyle(ScopeButtonStyle(compact: true))
            }
            if let tree = model.browsing, let snapshot = model.snapshots[tree] {
                RelativeRead(date: snapshot.readAt).foregroundStyle(Ink.muted).fixedSize()
            }
            Image(systemName: "lock").foregroundStyle(Ink.muted).help("只读本地 Git 数据")
        }.font(.system(size: 13)).padding(.leading, 8).padding(.trailing, 18).frame(height: 45).island(radius: 24)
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
                }.frame(maxWidth: 548).padding(22).island().frame(maxWidth: .infinity)
            }
        } else {
            VStack(spacing: 19) {
                ScopeMark(side: 48).frame(width: 84, height: 84)
                    .background(LinearGradient(colors: [.cyan, Ink.focus], startPoint: .topLeading, endPoint: .bottomTrailing),
                                in: RoundedRectangle(cornerRadius: 24))
                Text("打开一个本地项目").font(Ink.headline)
                Text(model.focus.reason).multilineTextAlignment(.center).foregroundStyle(Ink.muted)
                    .lineLimit(4).help(model.focus.reason).frame(maxWidth: 380)
                HStack(spacing: 12) {
                    Button(action: actions.selectFolder) { Label("添加项目", systemImage: "folder.badge.plus") }
                        .buttonStyle(ScopeButtonStyle(kind: .primary))
                    if model.focus.session != nil {
                        Button("为会话选择目录") { browser.sessionPanel = true }.buttonStyle(ScopeButtonStyle())
                    } else {
                        Button("重新识别") { model.poll(refresh: true) }.buttonStyle(ScopeButtonStyle())
                    }
                }
                Text("可选 Git 仓库或包含多个仓库的父目录").font(.callout).foregroundStyle(Ink.muted)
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
                case .changes:
                    FileChangesView(snapshot: snapshot, browser: browser, git: model.git, preferences: model.preferences).id(tree.id)
                case .history:
                    HistoryView(snapshot: snapshot, git: model.git, preferences: model.preferences, reader: browser.history).id(tree.id + (snapshot.head ?? ""))
                case .worktrees:
                    RelatedTreesView(model: model, snapshot: snapshot, browser: browser).id(tree.id)
                }
            } else {
                ProgressView("正在读取工作树…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

private struct NavigationRail: View {
    let model: ScopeModel
    let browser: BrowserState
    let actions: WindowActions
    let showProjects: Bool

    var body: some View {
        VStack(spacing: 7) {
            entry("仓库", symbol: "folder.fill", active: showProjects) {
                browser.showingSidebar.toggle()
            }.keyboardShortcut("s", modifiers: [.command, .control])
                .help("展开或收起仓库列表 ⌃⌘S")
            Hairline().padding(.horizontal, 11).padding(.vertical, 4)
            let count = model.browsing.flatMap { model.overviewStatus($0)?.fileCount } ?? 0
            ForEach(DetailPage.allCases, id: \.self) { page in
                entry(page.label, symbol: page.icon, active: !showProjects && browser.page == page,
                      badge: page == .changes && count > 0 ? String(count) : nil) {
                    if showProjects { browser.showingSidebar = false }
                    browser.page = page
                    browser.compactDetail = false
                }
            }
            Spacer(minLength: 0)
            entry("会话", symbol: "bubble.left.and.bubble.right.fill", active: browser.sessionPanel,
                  badge: model.focus.phase == .choice || model.focus.phase == .unavailable ? "!" : nil) {
                browser.sessionPanel = true
            }
            Hairline().padding(.horizontal, 11).padding(.vertical, 4)
            entry("设置", symbol: "gearshape.fill", active: false, action: actions.settings)
                .keyboardShortcut(",")
        }
        .padding(.top, 39).padding(.bottom, 11).frame(width: 82).island()
    }

    private func entry(_ title: String, symbol: String, active: Bool,
                       badge: String? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: symbol).font(.system(size: 23, weight: .medium)).frame(height: 26)
                    .overlay(alignment: .topTrailing) {
                        if let badge {
                            Text(badge).font(.system(size: 11.5, weight: .semibold, design: .rounded))
                                .padding(.horizontal, 5).frame(minWidth: 19, minHeight: 19).fixedSize()
                                .foregroundStyle(.white).background(Ink.focus, in: Capsule())
                                .overlay(Capsule().stroke(Ink.paper, lineWidth: 1.5))
                                .offset(x: 12, y: -6)
                        }
                    }
                Text(title).font(.system(size: 12.5, weight: active ? .semibold : .medium))
            }.frame(width: 66, height: 62)
                .foregroundStyle(active ? Ink.blue : Ink.main)
                .background(active ? Ink.selected : .clear, in: RoundedRectangle(cornerRadius: 17))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(active ? .isSelected : [])
    }
}

extension DetailPage {
    var label: String {
        switch self {
        case .changes: "改动"
        case .history: "提交图"
        case .worktrees: "工作树"
        }
    }
    var icon: String {
        switch self {
        case .changes: "doc.text.fill"
        case .history: "point.3.connected.trianglepath.dotted"
        case .worktrees: "arrow.triangle.branch"
        }
    }
}

struct ProjectSidebar: View {
    let model: ScopeModel
    @Bindable var browser: BrowserState
    let actions: WindowActions
    let dismissOnPick: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                IconButton("收起列表", "sidebar.left") { browser.showingSidebar = false }
                Spacer()
                Text("仓库").font(.system(size: 17, weight: .semibold)).foregroundStyle(Ink.main)
                Spacer()
                if model.scanning { ProgressView().controlSize(.small).frame(width: 30) }
                else {
                    IconButton("添加项目 ⌘O", "plus.circle", action: actions.selectFolder).keyboardShortcut("o")
                }
            }.foregroundStyle(Ink.blue).frame(height: 53).padding(.horizontal, 12)
            ScopeSearch(placeholder: "搜索仓库、路径或分支", query: $browser.search).padding(.horizontal, 13)
            HStack(spacing: 0) {
                ForEach(RepositoryFilter.allCases, id: \.self) { option in
                    let current = browser.filter == option
                    Button { browser.filter = option } label: {
                        Text(option.rawValue).font(.system(size: 13.5, weight: current ? .semibold : .medium))
                            .foregroundStyle(current ? Ink.blue : Ink.muted)
                            .frame(maxWidth: .infinity).frame(height: 42).contentShape(Rectangle())
                            .overlay(alignment: .bottom) {
                                if current { Capsule().fill(Ink.blue).frame(width: 40, height: 3) }
                            }
                    }.buttonStyle(.plain).accessibilityAddTraits(current ? .isSelected : [])
                }
            }.padding(.horizontal, 8)
            Hairline()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    let groups = model.groups
                    ForEach(groups) { group in
                        let manual = !group.id.hasPrefix(":")
                        let rows = group.trees.filter(matches)
                        if !rows.isEmpty || (manual && browser.filter == .all && browser.search.isEmpty) {
                            HStack(spacing: 6) {
                                Text(title(group)).font(.system(size: 12.5, weight: .medium))
                                    .lineLimit(1).truncationMode(.middle).help(manual ? group.directory : title(group))
                                Text("\(rows.count)").font(Ink.caption)
                                Spacer(minLength: 0)
                                if manual { options(group) }
                            }.foregroundStyle(Ink.muted).padding(.horizontal, 11).frame(height: 32)
                            if group.trees.isEmpty {
                                Text("无其他可见工作树").foregroundStyle(Ink.muted).font(Ink.caption).padding(.horizontal, 11)
                            }
                            ForEach(rows) { tree in
                                SidebarTree(model: model, browser: browser, tree: tree,
                                            relativeTo: manual ? group.directory : nil, dismissOnPick: dismissOnPick)
                            }
                        }
                    }
                    if groups.isEmpty || !groups.contains(where: { $0.trees.contains(where: matches) }) {
                        VStack(spacing: 12) {
                            Image(systemName: "folder.badge.questionmark").font(.system(size: 28))
                            Text(groups.isEmpty ? "尚未添加项目" : "没有匹配的仓库").font(.system(size: 14))
                            if !groups.isEmpty {
                                Button("清除筛选") { browser.search = ""; browser.filter = .all }
                                    .buttonStyle(.plain).foregroundStyle(Ink.blue)
                            }
                        }.frame(maxWidth: .infinity).padding(.top, 40).foregroundStyle(Ink.muted)
                    }
                }.padding(.horizontal, 5).padding(.bottom, 15)
            }
            HStack {
                Spacer()
                Button(action: actions.selectFolder) {
                    Label("添加项目", systemImage: "plus")
                }.buttonStyle(ScopeButtonStyle(kind: .primary))
                Spacer()
            }.padding(.vertical, 15)
        }
    }

    private func options(_ group: ProjectGroup) -> some View {
        Menu {
            Button("重新扫描") { model.addProject(group.directory, nested: group.nested) }
            Button(group.nested ? "隐藏嵌套仓库" : "包含嵌套仓库") {
                model.addProject(group.directory, nested: !group.nested)
            }
            Button("在 Finder 中显示") { SystemAction.reveal(group.directory) }
            Divider()
            Button("从监控列表移除") { model.removeProject(group) }
        } label: { Image(systemName: "ellipsis") }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("管理项目组")
    }
    private func title(_ group: ProjectGroup) -> String {
        switch group.id {
        case ":focused": model.focus.mode.rawValue
        case ":choices": "待确认的候选仓库"
        case ":recent": "最近查看"
        default: group.name.singleLine
        }
    }

    private func matches(_ tree: Worktree) -> Bool {
        let snapshot = model.overviewStatus(tree)
        let search = browser.search.trimmingCharacters(in: .whitespacesAndNewlines)
        let match = search.isEmpty || tree.root.localizedCaseInsensitiveContains(search) ||
            snapshot?.branchLabel.localizedCaseInsensitiveContains(search) == true
        guard match else { return false }
        switch browser.filter {
        case .all: return true
        case .dirty: return (snapshot?.fileCount ?? 0) > 0
        case .conflicts: return (snapshot?.conflicts ?? 0) > 0
        }
    }
}

private struct SidebarTree: View {
    let model: ScopeModel
    let browser: BrowserState
    let tree: Worktree
    let relativeTo: String?
    let dismissOnPick: Bool
    @State private var hovered = false

    var body: some View {
        let summary = model.overviewStatus(tree)
        let selected = model.browsing == tree
        let pinned = model.library.pinned == tree
        Button { select(browser.page) } label: {
            HStack(spacing: 11) {
                RepositoryIcon(tree: tree, side: 45)
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Text(tree.relativeName(to: relativeTo)).font(.system(size: 15.5, weight: .semibold))
                            .lineLimit(1).truncationMode(.middle)
                        if pinned { Image(systemName: "pin.fill").font(.system(size: 12)) }
                        Spacer(minLength: 0)
                        if model.errors[tree] != nil {
                            Image(systemName: "exclamationmark.circle.fill").foregroundStyle(selected ? .white : Ink.red)
                        } else if let summary {
                            if summary.fileCount > 0 {
                                let color = summary.conflicts > 0 ? Ink.red : Ink.blue
                                Text(summary.conflicts > 0 ? "!\(summary.conflicts)" : "\(summary.fileCount)")
                                    .font(.system(size: 12, weight: .bold, design: .rounded)).fixedSize()
                                    .foregroundStyle(selected ? Ink.focus : color)
                                    .padding(.horizontal, 6).frame(minWidth: 20, minHeight: 20)
                                    .background(selected ? .white : color.opacity(0.12), in: Capsule())
                            } else if !summary.isBare {
                                Image(systemName: "checkmark").font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(selected ? .white : Ink.teal)
                            }
                        } else if model.loading.contains(tree) { ProgressView().controlSize(.mini) }
                    }.frame(height: 20)
                    HStack(spacing: 4) {
                        Image(systemName: tree.isBare ? "archivebox" : "arrow.triangle.branch").font(.system(size: 12))
                        Text(summary?.branchLabel ?? (model.errors[tree] != nil ? "读取失败" : tree.kind))
                            .font(.system(size: 13.5)).lineLimit(1).truncationMode(.middle)
                    }.foregroundStyle(selected ? .white : Ink.muted)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.padding(.horizontal, 10).frame(height: 68).foregroundStyle(selected ? .white : Ink.main)
                .background(selected ? Ink.focus : hovered ? Ink.inset : .clear,
                            in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(alignment: .bottom) {
                    if !selected { Hairline().padding(.leading, 66) }
                }.contentShape(Rectangle())
        }.buttonStyle(.plain).onHover { hovered = $0 }
        .help(tree.root + "\n" + (model.errors[tree] ?? summary?.headline ?? tree.kind))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .contextMenu {
            Button("查看改动") { select(.changes) }
            Button("查看历史") { select(.history) }
            Button("在 Finder 中显示") { SystemAction.reveal(tree.root) }
            Button("复制完整路径") { SystemAction.copy(tree.root) }
            Divider()
            if pinned { Button("恢复跟随") { model.unpin() } }
            else { Button("固定到此工作树") { model.pin(tree) } }
        }
    }
    private func select(_ page: DetailPage) {
        browser.select(tree, model: model, page: page)
        if dismissOnPick { browser.showingSidebar = false }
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
                Image(systemName: model.focus.symbol).foregroundStyle(Ink.teal)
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
