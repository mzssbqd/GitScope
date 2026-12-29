import SwiftUI

struct SessionActivityView: View {
    let model: ScopeModel
    let browser: BrowserState
    @Bindable var board: ActivityBoard

    private var targets: [ActivityTarget] {
        let current = board.checkouts.map(\.target)
        let all = Set(board.activity.sessions.flatMap(\.links).map(\.target))
        let other = all.subtracting(current).sorted { $0.branch.label < $1.branch.label }
        return current + other
    }

    var body: some View {
        let entries = board.filtered
        let current = entries.first { $0.id == board.selection } ?? entries.first
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                branchMenu
                if let file = board.file {
                    let path = String(decoding: file, as: UTF8.self).singleLine
                    Button { board.file = nil } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "doc.text")
                            Text((path as NSString).lastPathComponent).lineLimit(1).truncationMode(.middle)
                            Image(systemName: "xmark.circle.fill")
                        }.font(Ink.caption).foregroundStyle(Ink.violet)
                            .padding(.horizontal, 9).frame(height: 26).background(Ink.violet.opacity(0.09), in: Capsule())
                    }.buttonStyle(.plain).help("移除文件筛选 · " + path)
                }
                if board.loading { ProgressView().controlSize(.small) }
                Spacer(minLength: 0)
                ScopeSearch(placeholder: "搜索会话、分支或文件", query: $board.search).frame(maxWidth: 248)
            }.padding(.horizontal, 19).frame(height: 55)
            ActivityNotice(board: board) { model.refreshOverview(force: true) }
                .padding(.horizontal, 19).padding(.bottom, 8)
            Hairline()
            GeometryReader { proxy in
                HStack(spacing: 0) {
                    VStack(spacing: 0) {
                        HStack(spacing: 1) {
                            ForEach(ActivityBoard.Filter.allCases, id: \.self) { filter in
                                ScopeChoice(label: filter.rawValue, selected: board.filter == filter) {
                                    board.filter = filter
                                }
                            }
                        }.padding(3).background(Ink.inset, in: RoundedRectangle(cornerRadius: 9)).padding(12)
                        ScrollViewReader { scroll in
                            ScrollView {
                                LazyVStack(spacing: 3) {
                                    ForEach(entries) { entry in
                                        SessionRow(entry: entry, board: board, selected: current?.id == entry.id,
                                                   focus: model.focus.session?.key == entry.id) {
                                            board.selection = entry.id
                                        }.id(entry.id)
                                    }
                                }.padding(.horizontal, 9).padding(.bottom, 12)
                            }.onChange(of: board.selection, initial: true) { _, key in
                                if let key { scroll.scrollTo(key, anchor: .center) }
                            }
                        }
                    }.frame(width: min(356, max(262, proxy.size.width * 0.38)))
                    Hairline(vertical: true)
                    if let current {
                        SessionDetail(entry: current, model: model, browser: browser)
                            .id(current.id)
                    } else { empty }
                }
            }
        }
    }

    private var branchMenu: some View {
        HStack(spacing: 8) {
            Menu {
                Button("全部分支") { board.target = nil }
                Divider()
                ForEach(targets) { target in
                    Button { board.target = target } label: {
                        Label(target.branch.label + " · " + target.tree.displayName, systemImage: target.branch.symbol)
                    }
                }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: board.target?.branch.symbol ?? "arrow.triangle.branch").foregroundStyle(Ink.accent)
                    Text(board.target?.branch.label ?? "全部分支").lineLimit(1).truncationMode(.middle)
                    Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold))
                }.font(.system(size: 14, weight: .semibold)).foregroundStyle(Ink.main).frame(height: 32)
            }.menuStyle(.borderlessButton).menuIndicator(.visible)
                .frame(maxWidth: board.target == nil ? 115 : 248, alignment: .leading)
                .help(board.target.map { $0.branch.label + "\n" + $0.tree.root } ?? "按分支和工作树筛选")
            if board.target != nil {
                IconButton("清除分支筛选", "xmark.circle.fill") { board.target = nil }.foregroundStyle(Ink.muted)
            }
        }
    }

    private var empty: some View {
        VStack(spacing: 15) {
            SymbolTile(symbol: "sparkles", tone: Ink.violet, side: 54)
            Text(board.loading ? "正在读取会话" : board.activity.sessions.isEmpty ? "暂无关联会话" : "没有匹配的会话")
                .font(.system(size: 15, weight: .medium)).foregroundStyle(Ink.muted)
            if !board.search.isEmpty || board.filter != .all || board.target != nil || board.file != nil {
                Button("清除筛选") { board.show() }.buttonStyle(ScopeButtonStyle(compact: true))
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity).background(Ink.canvas)
    }
}

private struct SessionRow: View {
    let entry: SessionEntry
    let board: ActivityBoard
    let selected: Bool
    let focus: Bool
    let select: () -> Void
    @State private var hovered = false

    var body: some View {
        let target = board.target
        let link = entry.links.first { target == nil ? board.containsQuery($0) : $0.target == target }
            ?? entry.links.first
        Button(action: select) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 7) {
                    if target == nil ? entry.running : link?.recentlyActive == true { RunningMark(compact: true) }
                    if focus {
                        Image(systemName: "scope").foregroundStyle(Ink.accent)
                            .font(.system(size: 12, weight: .semibold)).help("正在跟随的会话")
                    }
                    Text(entry.name.singleLine).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                        .foregroundStyle(selected ? Ink.accent : Ink.main).help(entry.name)
                    Spacer(minLength: 0)
                    if target == nil, let link {
                        HStack(spacing: 4) {
                            Image(systemName: entry.fileCount > 0 ? "pencil.line" : link.icon)
                            if entry.fileCount > 0 { Text("\(entry.fileCount)").monospacedDigit() }
                        }.fixedSize().font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(entry.fileCount > 0 ? Ink.violet : Ink.muted)
                            .help(entry.fileCount > 0 ? "各分支共编辑 \(entry.fileCount) 个文件" : link.label)
                    }
                }
                if let link {
                    HStack(spacing: 5) {
                        if target == nil {
                            Image(systemName: link.target.branch.symbol)
                            Text(link.target.branch.label).lineLimit(1).truncationMode(.middle)
                            if entry.links.count > 1 {
                                Text("+\(entry.links.count - 1)").fontWeight(.semibold).foregroundStyle(Ink.accent)
                            }
                        } else { EvidenceLabel(link: link) }
                        Spacer(minLength: 3)
                        ActivityTime(date: link.date(for: board.file) ?? link.date)
                    }.font(.system(size: 12)).foregroundStyle(Ink.muted)
                }
            }.padding(.horizontal, 12).frame(height: 64)
                .background(selected ? Ink.selected : hovered ? Ink.canvas : .clear,
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).onHover { hovered = $0 }.accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct SessionDetail: View {
    let entry: SessionEntry
    let model: ScopeModel
    let browser: BrowserState

    private var ordered: [SessionLink] {
        let board = browser.board
        let matching = entry.links.filter { board.target == nil ? board.containsQuery($0) : $0.target == board.target }
        let targets = Set(matching.map(\.target))
        return matching + entry.links.filter { !targets.contains($0.target) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 17) {
                HStack(spacing: 8) {
                    Image(systemName: "sparkles").foregroundStyle(Ink.violet)
                    Text("Codex").font(.system(size: 13.5, weight: .semibold))
                    if entry.running { RunningMark().padding(.leading, 4) }
                    Spacer()
                    if model.focus.session?.key == entry.id {
                        ScopeBadge(text: model.focus.mode.rawValue, symbol: model.focus.symbol)
                    }
                    Menu {
                        Button("复制会话名称") { SystemAction.copy(entry.name) }
                        Button("复制会话 ID") { SystemAction.copy(entry.id.id) }
                    } label: {
                        Image(systemName: "ellipsis").frame(width: 24, height: 26)
                    }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("会话操作")
                }
                Text(entry.name.singleLine).font(.system(size: 21, weight: .semibold)).lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled).help(entry.name)
                HStack(spacing: 12) {
                    Label("\(entry.links.count)", systemImage: "arrow.triangle.branch")
                        .help("涉及的分支与工作树")
                    Label("\(entry.fileCount)", systemImage: "doc.text")
                        .help("各分支编辑过的文件数之和")
                    Spacer()
                    if entry.fileCount > 0 {
                        let totals = entry.links.reduce(into: [Date: Int]()) { $0.merge($1.dailyEdits, uniquingKeysWith: +) }
                        Text("近 14 天").font(.system(size: 12))
                        EditChart(totals: totals)
                    }
                }.font(.system(size: 13, weight: .medium)).foregroundStyle(Ink.muted)
                ForEach(ordered) { link in
                    BranchFiles(link: link, previewCount: entry.links.count == 1 ? 6 : 2,
                                model: model, browser: browser)
                }
            }.padding(22).frame(maxWidth: .infinity, alignment: .leading)
        }.background(Ink.canvas)
    }
}

private struct BranchFiles: View {
    let link: SessionLink
    let previewCount: Int
    let model: ScopeModel
    let browser: BrowserState
    @State private var expanded = false

    private var tree: Worktree { link.target.tree }
    private var current: Bool {
        browser.board.checkouts.contains { $0.target == link.target }
    }

    private func matches(_ file: SessionFile) -> Bool {
        let board = browser.board
        if board.target == link.target, board.file == file.id { return true }
        return !board.query.isEmpty && file.path.localizedCaseInsensitiveContains(board.query)
    }

    private var files: [SessionFile] {
        guard browser.board.file != nil || !browser.board.query.isEmpty else { return link.files }
        return link.files.filter { matches($0) } + link.files.filter { !matches($0) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                SymbolTile(symbol: link.target.branch.symbol, tone: current ? Ink.accent : Ink.muted, side: 32)
                VStack(alignment: .leading, spacing: 4) {
                    Text(link.target.branch.label).font(.system(size: 14.5, weight: .semibold))
                        .lineLimit(1).truncationMode(.middle).help(link.target.branch.label)
                    Text(tree.displayName).font(.system(size: 12)).foregroundStyle(Ink.muted)
                        .lineLimit(1).truncationMode(.middle).help(tree.root)
                }
                Spacer(minLength: 0)
                if current {
                    IconButton("查看工作树改动", "arrow.up.right") { browser.select(tree, model: model) }
                        .foregroundStyle(Ink.accent)
                } else if link.target.branch != .unknown {
                    ScopeBadge(text: "历史", color: Ink.muted)
                }
            }.padding(.horizontal, 15).frame(height: 62)
            HStack(spacing: 8) {
                EvidenceLabel(link: link)
                Spacer()
                Text(link.date, format: .dateTime.month().day().hour().minute())
                    .font(.system(size: 12)).foregroundStyle(Ink.muted)
            }.padding(.horizontal, 15).padding(.bottom, 11)
            if !link.files.isEmpty {
                Hairline()
                LazyVStack(spacing: 0) {
                    ForEach(files.prefix(expanded ? link.files.count : previewCount)) { file in
                        fileRow(file)
                    }
                }
                if link.files.count > previewCount {
                    Button { expanded.toggle() } label: {
                        HStack(spacing: 6) {
                            Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.system(size: 10))
                            Text(expanded ? "收起" : "其余 \(link.files.count - previewCount) 个文件")
                        }.font(Ink.caption).padding(.horizontal, 15).frame(height: 32).contentShape(Rectangle())
                    }.buttonStyle(.plain).foregroundStyle(Ink.accent)
                }
            }
        }.island(radius: 13)
            .task(id: link.id) {
                if current && !link.files.isEmpty && model.browsing != tree {
                    model.request(tree, priority: false, maxAge: 15)
                }
            }
    }

    private func fileRow(_ file: SessionFile) -> some View {
        let showDiff = current && model.errors[tree] == nil && model.snapshots[tree].map { snapshot in
            ActivityBranch(snapshot.branch) == link.target.branch && snapshot.files.contains { $0.rawPath == file.id }
        } == true
        return HStack(spacing: 9) {
            let matched = matches(file)
            Image(systemName: matched ? "doc.text.fill" : "doc.text")
                .foregroundStyle(matched ? Ink.violet : Ink.muted)
            Text(file.path.singleLine).lineLimit(1).truncationMode(.middle)
                .foregroundStyle(matched ? Ink.violet : Ink.main)
            Spacer(minLength: 0)
            if showDiff {
                Button {
                    browser.openChange(file.id, in: link.target, model: model)
                } label: {
                    Image(systemName: "plusminus").font(.system(size: 12, weight: .semibold))
                        .frame(width: 24, height: 24).background(Ink.selected, in: RoundedRectangle(cornerRadius: 6))
                }.buttonStyle(.plain).foregroundStyle(Ink.accent)
                    .help("查看这个文件当前的 Git 差异").accessibilityLabel("查看当前差异")
            }
        }.font(.system(size: 13)).padding(.horizontal, 15).frame(height: 34)
            .help(file.path + "\n" + file.date.formatted(date: .abbreviated, time: .standard))
            .contextMenu { Button("复制相对路径") { SystemAction.copy(file.path) } }
    }
}
