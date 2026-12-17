import SwiftUI

enum RepositoryFilter: String, CaseIterable {
    case all = "全部"
    case dirty = "有改动"
    case conflicts = "冲突"
}

@MainActor @Observable
final class BrowserState {
    var page: DetailPage = .changes
    var search = ""
    var filter: RepositoryFilter = .all
    var selectedFile: Data?
    var compactDetail = false
    var showingSidebar = true

    func select(_ tree: Worktree, model: ScopeModel, page: DetailPage = .changes) {
        self.page = page
        if model.browsing != tree {
            selectedFile = nil
            compactDetail = false
        }
        model.browse(tree)
    }
}

struct OverviewView: View {
    let model: ScopeModel
    @Bindable var browser: BrowserState
    let actions: WindowActions

    var body: some View {
        if model.overviewVisible {
            content
        } else {
            Color.clear
        }
    }

    private var content: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                IconButton("切换边栏", "sidebar.left") { browser.showingSidebar.toggle() }
                    .keyboardShortcut("s", modifiers: [.control, .command])
                if let tree = model.browsing {
                    Text(tree.name.singleLine).font(.title3.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                        .help(tree.root)
                    if let value = model.snapshots[tree], !tree.isBare, model.errors[tree] == nil {
                        Label(value.branchLabel, systemImage: "arrow.triangle.branch")
                            .font(.system(.callout, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(.secondary).help(value.branchLabel)
                    }
                    if model.loading.contains(tree) { ProgressView().controlSize(.mini) }
                } else { Text("全部仓库").font(.headline) }
                Spacer(minLength: 8)
                if let tree = model.browsing {
                    IconButton("在 Finder 中显示", "folder") { SystemAction.reveal(tree.root) }
                    if model.library.pinned == tree {
                        Button("恢复跟随") { model.unpin() }.buttonStyle(.bordered)
                    } else {
                        Button { model.pin(tree) } label: { Label("固定到菜单栏", systemImage: "pin") }
                            .disabled(model.errors[tree] != nil)
                    }
                }
                Divider().frame(height: 18)
                IconButton("刷新工作树和会话 ⌘R", "arrow.clockwise") {
                    model.poll(refresh: true)
                    model.refreshOverview(force: true)
                }.keyboardShortcut("r")
                IconButton("设置 ⌘,", "gearshape", action: actions.settings).keyboardShortcut(",")
            }
            .padding(.horizontal, 14).frame(height: 48)
            .background(.bar)
            Divider()
            if let notice = model.notice ?? model.storeWarning ?? model.watcherWarning {
                HStack {
                    ReadIssue(message: notice).lineLimit(3).help(notice)
                    if model.notice != nil {
                        IconButton("关闭提示", "xmark") { model.notice = nil }
                    }
                }.padding(.vertical, 6).padding(.horizontal, 16).background(.orange.opacity(0.08))
                Divider()
            }
            HSplitView {
                if browser.showingSidebar {
                    ProjectSidebar(model: model, browser: browser, actions: actions)
                        .frame(minWidth: 215, idealWidth: 248, maxWidth: 278)
                }
                Group {
                    if let tree = model.browsing {
                        inspector(tree)
                    } else {
                        ContentUnavailableView {
                            Label("选择工作树", systemImage: "arrow.triangle.branch")
                        } description: {
                            Text("从左侧选择仓库，或添加本机项目目录。浏览其他工作树时，菜单栏仍按原选择显示。")
                                .frame(maxWidth: 310)
                        } actions: {
                            Button("添加项目…", action: actions.selectFolder)
                        }
                    }
                }
                .frame(minWidth: 455, maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 690, minHeight: 455)
        .background(Color(nsColor: .windowBackgroundColor))
        .onExitCommand {
            if browser.compactDetail { browser.compactDetail = false }
            else { NSApp.keyWindow?.performClose(nil) }
        }
    }

    @ViewBuilder private func inspector(_ tree: Worktree) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "externaldrive").foregroundStyle(.secondary)
                Text(tree.root).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                    .truncationMode(.middle).textSelection(.enabled).help(tree.root)
                Spacer(minLength: 3)
                if model.focus.targets.contains(tree) {
                    Label(model.focus.mode.rawValue, systemImage: model.library.pinned == nil ? "scope" : "pin.fill")
                        .foregroundStyle(Color.accentColor).font(.caption.weight(.semibold))
                }
            }.padding(.horizontal, 17).padding(.top, 12)
            if let error = model.errors[tree] {
                VStack(spacing: 15) {
                    ReadIssue(message: error, last: model.snapshots[tree]?.readAt).frame(maxWidth: 360)
                    Button("重试") { model.request(tree, priority: true) }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let snapshot = model.snapshots[tree] {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Label {
                            Text(snapshot.headline).font(.title3.weight(.semibold))
                        } icon: {
                            Image(systemName: snapshot.glyph).foregroundStyle(snapshot.tone)
                        }
                        Spacer()
                        RelativeRead(date: snapshot.readAt).font(.caption).foregroundStyle(.secondary)
                    }
                    if !tree.isBare {
                        ChangeCounts(value: snapshot)
                        HStack(spacing: 10) {
                            UpstreamLine(value: snapshot.upstream)
                            if case .tracking = snapshot.upstream {
                                Text("仅本地记录").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    Picker("详情", selection: $browser.page) {
                        ForEach(DetailPage.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }.pickerStyle(.segmented).labelsHidden().frame(width: 275)
                }.padding(.horizontal, 17).padding(.vertical, 14)
                Divider()
                switch browser.page {
                case .changes:
                    FileChangesView(snapshot: snapshot, browser: browser, git: model.git).id(tree.id)
                case .history:
                    HistoryView(snapshot: snapshot, git: model.git).id(tree.id + (snapshot.head ?? ""))
                case .worktrees:
                    RelatedTreesView(model: model, snapshot: snapshot, browser: browser).id(tree.id)
                }
            } else {
                ProgressView("正在读取工作树…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

struct ProjectSidebar: View {
    let model: ScopeModel
    @Bindable var browser: BrowserState
    let actions: WindowActions

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 10) {
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("搜索仓库、路径或分支", text: $browser.search).textFieldStyle(.plain)
                    if !browser.search.isEmpty {
                        Button { browser.search = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).foregroundStyle(.secondary).help("清空搜索")
                    }
                }.padding(.horizontal, 8).frame(height: 29)
                    .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 7))
                Picker("筛选", selection: $browser.filter) {
                    ForEach(RepositoryFilter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented).labelsHidden().controlSize(.small)
            }.padding(12)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    let groups = model.groups
                    if model.focus.targets.isEmpty {
                        HStack {
                            Image(systemName: model.focus.phase == .choice ? "list.bullet" : "scope")
                            Text(model.focus.phase == .choice ? "请在菜单栏选择会话仓库" : model.focus.reason)
                                .lineLimit(3).help(model.focus.reason)
                        }.font(.callout).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(8)
                    }
                    ForEach(groups) { group in
                        let manual = !group.id.hasPrefix(":")
                        let matches = group.trees.filter(matches)
                        if !matches.isEmpty || (manual && browser.filter == .all && browser.search.isEmpty) {
                            HStack(spacing: 5) {
                                Text(title(group))
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1).truncationMode(.middle)
                                    .help(manual ? group.directory : title(group))
                                Spacer(minLength: 0)
                                if manual {
                                    Menu {
                                        Button("重新扫描") { model.addProject(group.directory, nested: group.nested) }
                                        Button(group.nested ? "隐藏嵌套仓库" : "包含嵌套仓库") {
                                            model.addProject(group.directory, nested: !group.nested)
                                        }
                                        Button("在 Finder 中显示") { SystemAction.reveal(group.directory) }
                                        Divider()
                                        Button("从监控列表移除") { model.removeProject(group) }
                                    } label: { Image(systemName: "ellipsis.circle") }
                                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                                        .help("管理项目组")
                                }
                            }
                            .padding(.horizontal, 8).padding(.top, 12).padding(.bottom, 3)
                            if group.trees.isEmpty {
                                Text("无其他可见工作树").foregroundStyle(.tertiary).font(.caption).padding(.horizontal, 8)
                            }
                            ForEach(matches) { tree in
                                Button { browser.select(tree, model: model) } label: {
                                    TreeSnippet(model: model, tree: tree, relativeTo: manual ? group.directory : nil)
                                        .padding(.horizontal, 8).padding(.vertical, 7)
                                        .background(Color.accentColor.opacity(model.browsing == tree ? 0.15 : 0),
                                                    in: RoundedRectangle(cornerRadius: 7))
                                        .contentShape(Rectangle())
                                }
                                .accessibilityValue(model.browsing == tree ? "正在浏览" : "")
                                .buttonStyle(.plain)
                                .contextMenu {
                                    Button("查看改动") { browser.select(tree, model: model) }
                                    Button("查看历史") { browser.select(tree, model: model, page: .history) }
                                    Button("在 Finder 中显示") { SystemAction.reveal(tree.root) }
                                    Button("复制完整路径") { SystemAction.copy(tree.root) }
                                    Divider()
                                    if model.library.pinned == tree {
                                        Button("恢复跟随") { model.unpin() }
                                    } else {
                                        Button("固定到菜单栏") { model.pin(tree) }
                                    }
                                }
                            }
                        }
                    }
                    if !groups.isEmpty && !groups.flatMap(\.trees).contains(where: matches) {
                        Text("没有匹配的仓库").foregroundStyle(.secondary).padding(12)
                    }
                }.padding(.horizontal, 8).padding(.bottom, 14)
            }
            Divider()
            HStack {
                Button(action: actions.selectFolder) {
                    Label("添加项目…", systemImage: "plus").font(.callout.weight(.medium))
                }.buttonStyle(.plain).keyboardShortcut("o")
                Spacer()
                if model.scanning { ProgressView().controlSize(.small) }
                else { Text("\(model.knownTrees.count) 个工作树").font(.caption).foregroundStyle(.secondary) }
            }.padding(.horizontal, 14).frame(height: 44)
        }.background(.thinMaterial)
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
        let snapshot = model.snapshots[tree]
        let search = browser.search.trimmingCharacters(in: .whitespacesAndNewlines)
        let match = search.isEmpty || tree.root.localizedCaseInsensitiveContains(search) ||
            snapshot?.branchLabel.localizedCaseInsensitiveContains(search) == true
        guard match else { return false }
        switch browser.filter {
        case .all: return true
        case .dirty: return model.errors[tree] == nil && snapshot?.files.isEmpty == false
        case .conflicts: return model.errors[tree] == nil && (snapshot?.conflicts ?? 0) > 0
        }
    }
}
