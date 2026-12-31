import SwiftUI

enum TreeFilter: String, CaseIterable {
    case all = "全部"
    case editing = "编辑中"
    case dirty = "有改动"
    case conflicts = "冲突"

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

struct SidebarTree: View {
    let model: ScopeModel
    let browser: BrowserState
    let tree: Worktree
    let repositoryName: String
    let dismissOnPick: Bool
    @State private var hovered = false
    @State private var showingEditors = false

    private var board: ActivityBoard { browser.board }
    private var status: WorktreeSummary? { model.overviewStatus(tree) }
    private var row: TreeListing? {
        board.listing(for: tree) ?? model.repositoryListings[tree.repositoryID]?.first {
            WorkspaceScope.stablePath($0.path) == tree.root
        }
    }
    private var editors: [WorktreeEditor] { board.editors[tree] ?? [] }
    private var selected: Bool { model.browsing == tree }
    private var pinned: Bool { model.library.pinned == tree }
    private var size: ReadingSize { model.preferences.readingSize }
    private var tone: Color { selected ? Ink.accent : Ink.muted }

    private var branch: String {
        if model.errors[tree] != nil { return row?.title ?? tree.name.singleLine }
        return row?.title ?? status?.branchLabel ?? tree.name.singleLine
    }

    private var directory: String? {
        guard tree.isLinked else { return nil }
        if tree.name == repositoryName {
            return URL(fileURLWithPath: tree.root).deletingLastPathComponent().lastPathComponent.singleLine
        }
        return tree.name == branch ? nil : row?.directory(for: tree) ?? tree.name.singleLine
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Button { select(browser.page) } label: {
                    HStack(spacing: 7) {
                        Image(systemName: tree.isBare ? "archivebox" : tree.isLinked ? "arrow.triangle.branch" : "house.fill")
                            .font(.system(size: 14, weight: .medium)).frame(width: 17).foregroundStyle(tone)
                        Text(branch.hasPrefix("分离 HEAD · ") ? "分离 · " + branch.suffix(8) : branch)
                            .font(.system(size: size.treeText + 1, weight: selected ? .bold : .medium))
                            .foregroundStyle(selected ? Ink.accent : Ink.main)
                            .frame(maxWidth: .infinity, alignment: .leading).lineLimit(1).truncationMode(.middle)
                        indicators
                    }.frame(minHeight: 26).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
                    .help(branch + "\n" + tree.root + "\n" + (model.errors[tree] ?? status?.headline ?? tree.kind))
                statusButton
            }
            if !editors.isEmpty {
                editorButton.padding(.leading, 24)
            } else if let directory {
                Button { select(browser.page) } label: {
                    Text(directory).lineLimit(1).truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }.font(.system(size: size.meta)).buttonStyle(.plain).foregroundStyle(Ink.muted)
                    .padding(.leading, 24).help(tree.root)
            }
        }
        .padding(.leading, 26).padding(.trailing, 12).padding(.vertical, 7)
        .background(selected ? Ink.selected : hovered ? Ink.paper.opacity(0.8) : .clear)
        .overlay(alignment: .leading) {
            if selected { Rectangle().fill(Ink.chart).frame(width: 3) }
        }
        .contentShape(Rectangle()).onHover { hovered = $0 }
        .contextMenu { actions }
    }

    @ViewBuilder private var indicators: some View {
        if row?.locked == true {
            Image(systemName: "lock.fill").foregroundStyle(Ink.gold)
                .help("已锁定").accessibilityLabel("已锁定")
        }
        if pinned {
            Image(systemName: "pin.fill").foregroundStyle(tone).accessibilityLabel("已固定")
        } else if model.focus.targets.contains(tree) {
            Image(systemName: "scope").foregroundStyle(Ink.accent)
                .help(model.focus.shortTitle).accessibilityLabel(model.focus.shortTitle)
        } else if model.focus.candidates.contains(tree) {
            Image(systemName: "questionmark.circle").foregroundStyle(Ink.gold).help("待确认")
        }
    }

    @ViewBuilder private var statusButton: some View {
        if let error = model.errors[tree] {
            Button { model.request(tree, priority: true) } label: {
                Image(systemName: "arrow.clockwise.circle.fill").foregroundStyle(Ink.red).font(.system(size: 17))
                    .frame(width: 24, height: 26)
            }.buttonStyle(.plain).help(error + "\n点击重试").accessibilityLabel("重试读取 " + branch)
        } else if let status, !tree.isBare {
            let conflict = status.conflicts > 0
            Button { select(.changes) } label: {
                HStack(spacing: 3) {
                    if conflict { Image(systemName: "exclamationmark.triangle.fill") }
                    if status.fileCount > 0 {
                        Text(String(conflict ? status.conflicts : status.fileCount)).monospacedDigit()
                    } else {
                        Image(systemName: "checkmark").foregroundStyle(Ink.green)
                    }
                }.font(.system(size: size.meta, weight: .semibold))
                    .foregroundStyle(conflict ? Ink.red : Ink.accent)
                    .frame(minWidth: 24, minHeight: 26).contentShape(Rectangle())
            }.buttonStyle(.plain).help(status.headline + " · 查看改动")
                .accessibilityLabel(branch + "，" + status.headline + "，查看改动")
        } else if model.loading.contains(tree) && status == nil { ProgressView().controlSize(.mini) }
    }


    private var editorButton: some View {
        let names = editors.map { board.name(of: $0).singleLine }
        return Button { showingEditors = true } label: {
            HStack(spacing: 5) {
                Image(systemName: "pencil.line").font(.system(size: 14, weight: .semibold))
                Text(names.first ?? "").lineLimit(1).truncationMode(.middle)
                if names.count > 1 {
                    Text("+\(names.count - 1)").fontWeight(.bold).fixedSize()
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.system(size: 10, weight: .bold))
            }.padding(.trailing, 7).frame(minHeight: 21).contentShape(Rectangle())
        }.buttonStyle(.plain).foregroundStyle(Ink.green).font(.system(size: size.meta, weight: .semibold))
            .help("正在修改 " + branch + "\n" + names.joined(separator: "\n"))
            .accessibilityLabel(names.joined(separator: "、") + " 正在修改 " + branch)
            .popover(isPresented: $showingEditors) {
                VStack(alignment: .leading, spacing: 10) {
                    Label("正在修改 · " + branch, systemImage: "pencil.line")
                        .lineLimit(2).truncationMode(.middle).foregroundStyle(Ink.green)
                        .font(.system(size: 17, weight: .bold))
                    if editors.count <= 4 { editorLinks }
                    else { ScrollView { editorLinks }.frame(height: 235) }
                }.padding(17).frame(width: 340).foregroundStyle(Ink.main).background(Ink.paper)
            }
    }

    private var editorLinks: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(editors) { editor in
                let name = board.name(of: editor).singleLine
                Button {
                    showingEditors = false
                    showUsage(editor.id.id)
                } label: {
                    HStack {
                        Text(name).lineLimit(3).truncationMode(.middle)
                        Spacer()
                        Image(systemName: "chart.bar.fill").foregroundStyle(Ink.accent)
                    }.padding(9).contentShape(Rectangle())
                }.buttonStyle(HoverRowStyle()).help(name + " · 查看会话在全部工作树的用量")
            }
        }.font(.system(size: 15, weight: .medium))
    }

    @ViewBuilder private var actions: some View {
        Button("查看提交图") { select(.history) }
        if !tree.isBare {
            Button("查看改动") { select(.changes) }
            Button("查看工作树用量") { showUsage() }
        }
        Divider()
        Button("在 Finder 中显示") { SystemAction.reveal(tree.root) }
        Button("复制工作树路径") { SystemAction.copy(tree.root) }
        if let branch = row?.branch ?? model.snapshots[tree]?.branch {
            Button("复制分支名") { SystemAction.copy(branch) }
        }
        if let head = row?.head ?? model.snapshots[tree]?.head {
            Button("复制提交哈希") { SystemAction.copy(head) }
        }
        Divider()
        if pinned { Button("恢复跟随") { model.unpin() } }
        else { Button("固定到此工作树") { model.pin(tree) } }
    }

    private func select(_ page: DetailPage) {
        if page == .changes { browser.fileQuery = ""; browser.fileListShown = nil }
        browser.select(tree, model: model, page: page)
        if page == .usage { board.usage.open(tree) }
        if dismissOnPick { model.showingSidebar = false }
    }

    private func showUsage(_ editorID: String? = nil) {
        browser.showUsage(for: tree, editorID: editorID, model: model)
        if dismissOnPick { model.showingSidebar = false }
    }
}

struct UnavailableTree: View {
    let row: TreeListing

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(Ink.gold)
            Text(row.title).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 0)
            Text(row.prunable ? "路径失效" : "无法核验").foregroundStyle(Ink.gold).fixedSize()
        }.font(.system(size: 14, weight: .medium)).foregroundStyle(Ink.muted)
            .padding(.leading, 26).padding(.trailing, 16).frame(minHeight: 40)
            .help(row.path).contextMenu {
                Button("复制工作树路径") { SystemAction.copy(row.path) }
                if let branch = row.branch { Button("复制分支名") { SystemAction.copy(branch) } }
                if let head = row.head { Button("复制提交哈希") { SystemAction.copy(head) } }
            }
    }
}
