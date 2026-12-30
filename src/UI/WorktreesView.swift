import SwiftUI

/// Editing evidence stays visible while token details expand inside the matching checkout.
struct RelatedTreesView: View {
    let model: ScopeModel
    let snapshot: GitSnapshot
    let browser: BrowserState
    @State private var search = ""
    private var board: ActivityBoard { browser.board }

    private var rows: [TreeListing] {
        let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return board.listings }
        return board.listings.filter { row in
            if row.path.localizedCaseInsensitiveContains(term) ||
                row.branch?.localizedCaseInsensitiveContains(term) == true { return true }
            guard let tree = board.tree(for: row) else { return false }
            return board.editors[tree]?.contains { $0.name.localizedCaseInsensitiveContains(term) } == true
        }
    }

    var body: some View {
        GeometryReader { geometry in
            let width = min(400, geometry.size.width * 0.32)
            let visible = rows
            VStack(alignment: .leading, spacing: 0) {
                if !board.trees.isEmpty {
                    ProjectUsageBar(usage: board.usage)
                    Hairline()
                }
                if board.listings.count > 6 || !search.isEmpty {
                    ScopeSearch(placeholder: "搜索工作树、分支或会话", query: $search)
                        .frame(maxWidth: 300).padding(.horizontal, 20).padding(.vertical, 10)
                }
                HStack(spacing: 12) {
                    HStack(spacing: 8) {
                        Text("工作树")
                        if board.loading { ProgressView().controlSize(.mini) }
                        else { Text("\(visible.count)").foregroundStyle(Ink.subtle) }
                    }.frame(width: width, alignment: .leading)
                    if let error = board.sessionError {
                        Label("会话状态暂不可用", systemImage: "exclamationmark.circle")
                            .foregroundStyle(Ink.gold).help(error)
                    } else {
                        Text("正在修改的会话").help("仅显示仍在执行且最近 90 秒内在此工作树完成过编辑的 Codex 会话")
                    }
                    Spacer(minLength: 0)
                    Text(board.usage.period == .all ? "Token 累计" : "Token 增量")
                        .frame(width: 112, alignment: .trailing)
                    Text("Git 改动").frame(width: 88, alignment: .trailing)
                }.font(Ink.caption).foregroundStyle(Ink.muted)
                    .padding(.horizontal, 18).frame(height: 32).background(Ink.canvas)
                Hairline()
                if let error = board.inventoryError {
                    VStack(spacing: 12) {
                        ReadIssue(message: error)
                        Button("重试") { model.refreshOverview(force: true) }.buttonStyle(ScopeButtonStyle())
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if visible.isEmpty && !board.loading {
                    Text(search.isEmpty ? "没有工作树" : "没有匹配的工作树")
                        .foregroundStyle(Ink.muted).frame(maxWidth: .infinity).padding(.top, 60)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(visible, id: \.path) { row in
                                let tree = board.tree(for: row)
                                WorktreeRow(row: row, tree: tree, current: tree == snapshot.tree,
                                            editors: tree.flatMap { board.editors[$0] } ?? [],
                                            width: width, model: model, browser: browser)
                                if let tree, board.usage.openTrees.contains(tree),
                                   let group = board.usage.report?.worktrees[tree] {
                                    WorktreeUsageDetail(group: group, activity: board.activity,
                                                       period: board.usage.period, width: geometry.size.width)
                                }
                                Hairline().padding(.horizontal, 18)
                            }
                        }
                    }
                }
            }
        }
    }
}

private struct WorktreeRow: View {
    let row: TreeListing
    let tree: Worktree?
    let current: Bool
    let editors: [WorktreeEditor]
    let width: CGFloat
    let model: ScopeModel
    let browser: BrowserState

    private var title: String { row.bare ? "裸仓库" : row.branch?.singleLine ?? "分离 HEAD" }
    private var directory: String {
        let url = URL(fileURLWithPath: row.path)
        let name = url.lastPathComponent.singleLine
        guard let tree else { return name }
        if !tree.isLinked { return "主工作树 · " + name }
        if tree.displayName == name { return name }
        return url.deletingLastPathComponent().lastPathComponent.singleLine + "/" + name
    }

    var body: some View {
        HStack(spacing: 12) {
            Button {
                if let tree { browser.select(tree, model: model) }
            } label: {
                HStack(spacing: 11) {
                    Image(systemName: row.bare ? "archivebox" : tree?.isLinked == false ? "house" : "arrow.triangle.branch")
                        .font(.system(size: 16, weight: .medium)).foregroundStyle(current ? Ink.accent : Ink.muted)
                        .frame(width: 21)
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 7) {
                            Text(title).font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(current ? Ink.accent : Ink.main)
                            if current { Text("当前").font(Ink.caption).foregroundStyle(Ink.accent).fixedSize() }
                            if row.locked { Image(systemName: "lock.fill").foregroundStyle(Ink.gold).help("已锁定") }
                        }
                        Text(directory).font(Ink.caption).foregroundStyle(Ink.muted)
                    }.lineLimit(1).truncationMode(.middle)
                }.frame(width: width, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain).disabled(tree == nil).help(title + "\n" + row.path)
            if editors.isEmpty {
                Text("—").foregroundStyle(Ink.subtle)
            } else {
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(editors) { editor in
                        let name = browser.board.name(of: editor).singleLine
                        HStack(spacing: 8) {
                            Image(systemName: "pencil.line").font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(Ink.green)
                            Text(name).lineLimit(1).truncationMode(.middle)
                                .font(.system(size: 14, weight: .medium)).help(name)
                        }.accessibilityElement(children: .ignore)
                            .accessibilityLabel("\(name) 正在修改 \(title)")
                    }
                }
            }
            Spacer(minLength: 0)
            Group {
                if let tree { WorktreeUsageButton(tree: tree, usage: browser.board.usage) }
                else { Text("—").foregroundStyle(Ink.subtle) }
            }.frame(width: 112, alignment: .trailing)
            status.frame(width: 88, alignment: .trailing).lineLimit(1).minimumScaleFactor(0.8)
        }.padding(.vertical, 10).padding(.horizontal, 18).frame(minHeight: 60)
            .contentShape(Rectangle())
            .task(id: tree) {
                if let tree, tree != model.browsing, !model.showingSidebar {
                    model.request(tree, priority: false, maxAge: 30)
                }
            }
            .contextMenu {
                if let tree {
                    Button("查看提交图") { browser.select(tree, model: model) }
                    Button("查看改动") { browser.select(tree, model: model, page: .changes) }
                    Button("在 Finder 中显示") { SystemAction.reveal(tree.root) }
                    Divider()
                }
                Button("复制工作树路径") { SystemAction.copy(row.path) }
                if let branch = row.branch { Button("复制分支名") { SystemAction.copy(branch) } }
                if let head = row.head { Button("复制提交哈希") { SystemAction.copy(head) } }
            }
    }

    @ViewBuilder private var status: some View {
        if let tree {
            if let status = model.overviewStatus(tree) {
                Button { browser.select(tree, model: model, page: .changes) } label: {
                    HStack(spacing: 6) {
                        if status.conflicts > 0 {
                            Label("\(status.conflicts) 个冲突", systemImage: "exclamationmark.triangle")
                                .foregroundStyle(Ink.red)
                        } else {
                            Text(status.fileCount == 0 ? "无改动" : "\(status.fileCount) 个文件")
                                .foregroundStyle(status.fileCount == 0 ? Ink.muted : Ink.accent)
                        }
                        Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Ink.subtle)
                    }.font(Ink.caption).monospacedDigit().frame(minHeight: 32).contentShape(Rectangle())
                }.buttonStyle(.plain).help("查看文件改动").accessibilityLabel(title + "，" + status.headline)
            } else if let error = model.errors[tree] {
                Text("读取失败").font(Ink.caption).foregroundStyle(Ink.gold).help(error)
            } else {
                ProgressView().controlSize(.mini)
            }
        } else if !row.bare {
            Text(row.prunable ? "路径失效" : "无法核验").font(Ink.caption).foregroundStyle(Ink.gold)
        }
    }
}
