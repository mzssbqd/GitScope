import SwiftUI

enum TreeFilter: String, CaseIterable {
    case all = "全部工作树"
    case editing = "正在修改"
    case dirty = "有改动"
    case conflicts = "有冲突"

    func matches(editing: Bool, status: WorktreeSummary?) -> Bool {
        switch self {
        case .all: true
        case .editing: editing
        case .dirty: (status?.fileCount ?? 0) > 0
        case .conflicts: (status?.conflicts ?? 0) > 0
        }
    }
}

extension TreeListing {
    var title: String {
        if bare { return "裸仓库" }
        if let branch { return branch.singleLine }
        return head.map { "分离 HEAD · " + $0.prefix(8) } ?? "尚无提交"
    }

    func directory(for tree: Worktree?) -> String {
        let url = URL(fileURLWithPath: path)
        let name = url.lastPathComponent.singleLine
        guard let tree, tree.isLinked, tree.displayName != name else { return name }
        return url.deletingLastPathComponent().lastPathComponent.singleLine + "/" + name
    }
}

extension ActivityBoard {
    func title(_ tree: Worktree) -> String {
        listing(for: tree)?.title ?? tree.displayName
    }
}

struct WorktreeLayout {
    let rowHeight: CGFloat
    let editorsBelow: Bool
    let editorWidth: CGFloat
    let statusWidth: CGFloat

    init(width: CGFloat, height: CGFloat, rows: Int, size: ReadingSize) {
        let scale = size.treeText / 14
        let minimum = ceil(66 + (size.treeText - 14) * 2)
        let slots = min(max(1, rows), max(1, Int((height - 8) / minimum)))
        rowHeight = min(104, max(minimum, floor((height - 8) / CGFloat(slots))))
        editorsBelow = width < 746 * scale
        editorWidth = min(300 * scale, floor(width * 0.28))
        statusWidth = ceil(108 * scale)
    }
}

struct RelatedTreesView: View {
    let model: ScopeModel
    let snapshot: GitSnapshot
    let browser: BrowserState
    @Environment(\.workspaceSpacing) private var spacing
    @State private var search = ""
    @State private var filter = TreeFilter.all
    private var board: ActivityBoard { browser.board }

    private var rows: [TreeListing] {
        let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return board.listings.filter { row in
            let tree = board.tree(for: row)
            let editors = tree.flatMap { board.editors[$0] } ?? []
            guard filter.matches(editing: !editors.isEmpty, status: tree.flatMap(model.overviewStatus)) else {
                return false
            }
            return term.isEmpty || row.path.localizedCaseInsensitiveContains(term) ||
                row.title.localizedCaseInsensitiveContains(term) ||
                editors.contains { $0.name.localizedCaseInsensitiveContains(term) }
        }
    }

    var body: some View {
        GeometryReader { proxy in
            let padding: CGFloat = proxy.size.width < 780 ? 16 : 24
            Group {
                if let detail = board.usage.detail, board.inventoryError == nil {
                    SessionUsageView(board: board, scope: detail, preferences: model.preferences) {
                        model.refreshOverview(force: true)
                    }
                } else {
                    let visible = rows
                    VStack(spacing: spacing.gap) {
                        heading(count: visible.count)
                        if let error = board.inventoryError {
                            unavailable(error)
                        } else if visible.isEmpty {
                            empty
                        } else {
                            inventory(visible)
                        }
                        if !board.trees.isEmpty {
                            ProjectUsageBar(usage: board.usage, compact: spacing.compact) {
                                model.refreshOverview(force: true)
                            }
                        }
                    }
                }
            }.padding(.horizontal, padding).padding(.vertical, spacing.inset)
                .frame(maxWidth: 1260, maxHeight: .infinity, alignment: .top)
                .frame(maxWidth: .infinity)
        }.background(Ink.canvas)
    }

    private func heading(count: Int) -> some View {
        HStack(spacing: 10) {
            Text("工作树").font(.system(size: 26, weight: .bold)).fixedSize()
            if board.loading {
                ProgressView().controlSize(.small)
            } else {
                Text("\(count)").font(.system(size: 15, weight: .bold, design: .rounded))
                    .foregroundStyle(Ink.accent).padding(.horizontal, 9).frame(height: 25)
                    .background(Ink.selected, in: Capsule()).accessibilityLabel("\(count) 棵工作树")
            }
            if let error = board.sessionError {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Ink.gold)
                    .help("无法核对正在编辑的会话\n" + error).accessibilityLabel("编辑状态暂不可用")
            }
            Spacer(minLength: 0)
            ScopeSearch(placeholder: "搜索分支、目录或会话", query: $search, prominent: true)
                .frame(maxWidth: 255)
            Menu {
                Picker("筛选工作树", selection: $filter) {
                    ForEach(TreeFilter.allCases, id: \.self) { item in Text(item.rawValue).tag(item) }
                }.pickerStyle(.inline)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: filter == .all ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                        .font(.system(size: 17, weight: .medium))
                    if filter != .all { Text(filter.rawValue).font(.system(size: 14, weight: .semibold)) }
                }.padding(.horizontal, 9).frame(height: 35).contentShape(Rectangle())
                    .workspaceSurface(fill: filter == .all ? Ink.paper : Ink.selected, radius: 9)
            }.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                .help("筛选工作树").accessibilityLabel("筛选工作树").accessibilityValue(filter.rawValue)
            ReadingSizeControl(preferences: model.preferences)
                .padding(.horizontal, 3).frame(height: 35).workspaceSurface(radius: 9)
        }
    }

    private func inventory(_ visible: [TreeListing]) -> some View {
        GeometryReader { frame in
            let layout = WorktreeLayout(width: frame.size.width, height: frame.size.height, rows: visible.count,
                                        size: model.preferences.readingSize)
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(visible, id: \.path) { row in
                            let tree = board.tree(for: row)
                            WorktreeRow(row: row, tree: tree, current: tree == snapshot.tree,
                                        editors: tree.flatMap { board.editors[$0] } ?? [],
                                        first: row.path == visible.first?.path, last: row.path == visible.last?.path,
                                        layout: layout, model: model, browser: browser)
                                .id(row.path)
                        }
                    }
                }.scrollBounceBehavior(.basedOnSize)
                    .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
                    .workspaceSurface()
                    .onChange(of: visible.first(where: { board.tree(for: $0) == snapshot.tree })?.path,
                              initial: true) { _, path in
                        if let path, visible.first?.path != path { reader.scrollTo(path, anchor: .center) }
                    }
            }
        }.frame(maxHeight: 104 * CGFloat(visible.count) + 8)
    }

    private func unavailable(_ error: String) -> some View {
        VStack(spacing: 13) {
            ReadIssue(message: error).frame(maxWidth: 410)
            Button("重试") { model.refreshOverview(force: true) }.buttonStyle(ScopeButtonStyle())
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private var empty: some View {
        if board.loading {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: 12) {
                Image(systemName: "rectangle.stack.badge.magnifyingglass").font(.system(size: 33))
                    .foregroundStyle(Ink.muted)
                Text(search.isEmpty && filter == .all ? "没有工作树" : "没有匹配的工作树")
                    .font(.system(size: 17, weight: .medium))
                if !search.isEmpty || filter != .all {
                    Button("清除筛选") { search = ""; filter = .all }.buttonStyle(.link)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

private struct WorktreeRow: View {
    let row: TreeListing
    let tree: Worktree?
    let current: Bool
    let editors: [WorktreeEditor]
    let first: Bool
    let last: Bool
    let layout: WorktreeLayout
    let model: ScopeModel
    let browser: BrowserState
    @State private var hovered = false
    @State private var showingEditors = false
    private var size: ReadingSize { model.preferences.readingSize }
    private var usage: UsageBoard { browser.board.usage }

    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 15) {
                Button { navigate(.history) } label: { node }
                    .buttonStyle(.plain).disabled(tree == nil).help("查看提交图")
                    .accessibilityLabel(row.title + " 的提交图")
                VStack(alignment: .leading, spacing: 5) {
                    Button { navigate(.history) } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            title
                            if editors.isEmpty || !layout.editorsBelow { location }
                        }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }.buttonStyle(.plain).disabled(tree == nil)
                        .help("查看提交图 · " + row.title + "\n" + row.path)
                        .accessibilityLabel(row.title + (current ? "，当前工作树" : "") + "，查看提交图")
                    if !editors.isEmpty && layout.editorsBelow { activity }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            if !editors.isEmpty && !layout.editorsBelow {
                activity.frame(maxWidth: layout.editorWidth, alignment: .trailing)
            }
            status.frame(width: layout.statusWidth)
            Menu { actions } label: {
                Image(systemName: "ellipsis").font(.system(size: 16, weight: .semibold)).foregroundStyle(Ink.muted)
                    .frame(width: 28, height: 32).contentShape(Rectangle())
            }.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel(row.title + " 的更多操作").help("更多操作")
        }
        .padding(.leading, 19).padding(.trailing, 14)
        .frame(minHeight: layout.rowHeight + (current ? 8 : 0))
        .background(alignment: .leading) {
            // The rail groups checkouts. Parentage is shown only in the commit graph.
            GeometryReader { proxy in
                let middle = proxy.size.height / 2
                Path { path in
                    path.move(to: CGPoint(x: 42, y: first ? middle : 0))
                    path.addLine(to: CGPoint(x: 42, y: last ? middle : proxy.size.height))
                }.stroke(Ink.highlightEdge, lineWidth: 2)
            }.accessibilityHidden(true)
        }
        .overlay(alignment: .bottom) {
            if !last { Hairline().padding(.leading, 80).padding(.trailing, 19) }
        }
        .background(current ? Ink.highlight : hovered ? Ink.canvas : Ink.paper)
        .contentShape(Rectangle()).onHover { hovered = $0 }
        .contextMenu { actions }
    }

    private var node: some View {
        let symbol = row.bare ? "archivebox" : row.prunable ? "exclamationmark.triangle" :
            tree?.isLinked == false ? "house.fill" : row.branch == nil ? "arrow.triangle.pull" : "arrow.triangle.branch"
        return Image(systemName: symbol).font(.system(size: current ? 21 : 18, weight: .semibold))
            .foregroundStyle(current ? .white : tree == nil ? Ink.gold : Ink.accent)
            .frame(width: current ? 46 : 38, height: current ? 46 : 38)
            .background(current ? Ink.action : Ink.highlight, in: Circle())
            .frame(width: 46).accessibilityHidden(true)
    }

    private var title: some View {
        HStack(spacing: 9) {
            Text(row.title).font(.system(size: size.treeTitle + (current ? 3 : 0), weight: current ? .bold : .semibold))
                .foregroundStyle(Ink.main).lineLimit(1).truncationMode(.middle)
            if current {
                Text("当前").font(.system(size: 13, weight: .semibold)).foregroundStyle(Ink.accent)
                    .padding(.horizontal, 7).frame(height: 22).background(Ink.selected, in: RoundedRectangle(cornerRadius: 6))
                    .fixedSize()
            }
            if row.locked {
                Image(systemName: "lock.fill").foregroundStyle(Ink.gold).help("已锁定").accessibilityLabel("已锁定")
            }
        }
    }

    private var location: some View {
        HStack(spacing: 6) {
            Image(systemName: "folder").imageScale(.small)
            Text(row.directory(for: tree)).truncationMode(.middle).layoutPriority(1)
            if current && editors.isEmpty, let tree, let commit = model.snapshots[tree]?.commits.first,
               commit.hash == row.head {
                Text("·")
                Image(systemName: "clock.arrow.circlepath").imageScale(.small)
                Text(commit.subject.singleLine).help(commit.subject.singleLine)
            }
        }.font(.system(size: size.treeText)).foregroundStyle(Ink.muted).lineLimit(1)
    }

    private var activity: some View {
        let limit = layout.editorsBelow ? 1 : 2
        let names = editors.map { browser.board.name(of: $0).singleLine }
        return Button { showingEditors = true } label: {
            HStack(spacing: 5) {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(editors.prefix(limit)) { editor in
                        HStack(spacing: 6) {
                            Image(systemName: "pencil.line").font(.system(size: 14, weight: .semibold))
                            Text(browser.board.name(of: editor).singleLine).lineLimit(1).truncationMode(.middle)
                                .font(.system(size: size.treeText, weight: .semibold))
                        }
                    }
                }
                if editors.count > limit {
                    Text("+\(editors.count - limit)").font(.system(size: 13, weight: .bold)).fixedSize()
                }
            }.foregroundStyle(Ink.green)
                .padding(.horizontal, layout.editorsBelow ? 0 : 10).padding(.vertical, layout.editorsBelow ? 0 : 7)
                .background(layout.editorsBelow ? .clear : Ink.positive, in: RoundedRectangle(cornerRadius: 10))
                .contentShape(Rectangle())
        }.buttonStyle(.plain)
            .help("正在修改 " + row.title + "\n" + names.joined(separator: "\n"))
            .accessibilityLabel(names.joined(separator: "、") + " 正在修改 " + row.title)
            .popover(isPresented: $showingEditors) {
                VStack(alignment: .leading, spacing: 12) {
                    Label("正在修改", systemImage: "pencil.line")
                        .font(.system(size: 17, weight: .bold)).foregroundStyle(Ink.green)
                    Text(row.title).font(.system(size: 15, weight: .medium))
                        .lineLimit(2).truncationMode(.middle)
                    if editors.count <= 3 {
                        editorLinks
                    } else {
                        ScrollView { editorLinks }.frame(height: 233)
                    }
                }.padding(16).frame(width: 340).foregroundStyle(Ink.main).background(Ink.paper)
            }
    }

    private var editorLinks: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(editors) { editor in
                let source = usage.report?.project.sessions.first { $0.id == editor.id.id }
                let name = browser.board.name(of: editor).singleLine
                if let source {
                    Button {
                        showingEditors = false
                        usage.open(source.session.tree, sessionID: source.id)
                    } label: {
                        HStack {
                            Text(name).lineLimit(3).truncationMode(.middle)
                            Spacer()
                            Image(systemName: "chart.bar.fill").foregroundStyle(Ink.accent)
                        }.padding(9).contentShape(Rectangle())
                    }.buttonStyle(HoverRowStyle()).help(name + " · 按启动目录查看会话用量")
                } else {
                    Text(name).padding(9).lineLimit(3).help(name).textSelection(.enabled)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .font(.system(size: 15, weight: .medium))
    }

    @ViewBuilder private var status: some View {
        if let tree {
            if let value = model.overviewStatus(tree) {
                Button { navigate(.changes) } label: {
                    TreeStatus(status: value, size: size)
                }.buttonStyle(.plain).help(value.headline + " · 查看文件改动")
                    .accessibilityLabel(row.title + "，" + value.headline)
            } else if let error = model.errors[tree] {
                Button { model.request(tree, priority: true) } label: {
                    Label("重试", systemImage: "arrow.clockwise")
                }.buttonStyle(.plain).foregroundStyle(Ink.gold).help(error)
            } else { ProgressView().controlSize(.small) }
        } else if !row.bare {
            Label(row.prunable ? "路径失效" : "无法核验", systemImage: "exclamationmark.triangle")
                .font(.system(size: 14, weight: .medium)).foregroundStyle(Ink.gold).fixedSize()
        }
    }

    @ViewBuilder private var actions: some View {
        if let tree {
            Button { navigate(.history) } label: { Label("查看提交图", systemImage: "arrow.triangle.branch") }
            Button { navigate(.changes) } label: { Label("查看改动", systemImage: "doc.text") }
            Button { usage.open(tree) } label: { Label("查看会话用量", systemImage: "chart.bar") }
            Divider()
            Button { SystemAction.reveal(tree.root) } label: { Label("在 Finder 中显示", systemImage: "folder") }
        }
        Button("复制工作树路径") { SystemAction.copy(row.path) }
        if let branch = row.branch { Button("复制分支名") { SystemAction.copy(branch) } }
        if let head = row.head { Button("复制提交哈希") { SystemAction.copy(head) } }
    }

    private func navigate(_ page: DetailPage) {
        guard let tree else { return }
        if page == .changes { browser.fileQuery = ""; browser.compactDetail = false }
        if current { browser.page = page }
        else { browser.select(tree, model: model, page: page) }
    }
}

private struct TreeStatus: View {
    let status: WorktreeSummary
    let size: ReadingSize
    var body: some View {
        let conflict = status.conflicts > 0
        let clean = status.fileCount == 0
        let tone = conflict ? Ink.red : clean ? Ink.green : Ink.gold
        let icon = conflict ? "exclamationmark.triangle.fill" : clean ? "checkmark.circle.fill" : "doc.on.doc.fill"
        let label = conflict ? "\(status.conflicts) 个冲突" : clean ? "无改动" : "\(status.fileCount) 个文件"
        return HStack(spacing: 6) {
            Image(systemName: icon).font(.system(size: 14, weight: .medium))
            Text(label).font(.system(size: size.treeText, weight: .semibold)).monospacedDigit()
        }.foregroundStyle(tone).padding(.horizontal, 5)
            .lineLimit(1).minimumScaleFactor(0.88)
            .frame(maxWidth: .infinity, minHeight: 32)
            .background(conflict ? Ink.danger : clean ? Ink.positive : Ink.warning, in: Capsule())
            .contentShape(Capsule())
    }
}
