import SwiftUI

/// Current checkouts and past branches share the same session evidence.
struct RelatedTreesView: View {
    let model: ScopeModel
    let snapshot: GitSnapshot
    let browser: BrowserState
    @State private var search = ""
    private var board: ActivityBoard { browser.board }

    private var historical: [ActivityTarget] {
        let current = Set(board.checkouts.map(\.target))
        let targets = Set(board.activity.sessions.flatMap(\.links).map(\.target)).subtracting(current)
        return targets.sorted {
            if $0.tree.root != $1.tree.root { return $0.tree.root < $1.tree.root }
            return $0.branch.label.localizedStandardCompare($1.branch.label) == .orderedAscending
        }
    }

    private var query: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func includes(_ path: String, _ label: String) -> Bool {
        query.isEmpty || path.localizedCaseInsensitiveContains(query) || label.localizedCaseInsensitiveContains(query)
    }

    private func sessionQuery(_ target: ActivityTarget) -> String {
        includes(target.tree.root, target.branch.label) ? "" : query
    }

    private func sessions(_ target: ActivityTarget) -> [SessionActivity.Match] {
        let matches = board.activity.matches(target)
        if sessionQuery(target).isEmpty { return matches }
        return matches.filter { item in
            item.session.name.localizedCaseInsensitiveContains(query)
                || item.link.files.contains { $0.path.localizedCaseInsensitiveContains(query) }
        }
    }

    private struct Row: Identifiable {
        let listing: TreeListing
        let checkout: ActivityCheckout?
        let matches: [SessionActivity.Match]
        var id: String { listing.path }
        var totals: [Date: Int] {
            matches.reduce(into: [:]) { $0.merge($1.link.dailyEdits, uniquingKeysWith: +) }
        }
    }

    private var rows: [Row] {
        board.listings.compactMap { row in
            let checkout = board.checkout(for: row)
            let matches = checkout.map { sessions($0.target) } ?? []
            guard !matches.isEmpty || includes(row.path, row.branch ?? "分离 HEAD") else { return nil }
            return Row(listing: row, checkout: checkout, matches: matches)
        }
    }

    var body: some View {
        let rows = rows
        let past = historical.filter { !sessions($0).isEmpty }
        let dates = Set(EditChart.dates)
        let peak = rows.compactMap { row in
            row.totals.filter { dates.contains($0.key) }.values.max()
        }.max() ?? 0
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Text("工作树").font(Ink.headline)
                Metric(value: rows.count)
                if board.loading { ProgressView().controlSize(.small) }
                Spacer(minLength: 8)
                if peak > 0 {
                    Label("近 14 天编辑", systemImage: "chart.bar.fill")
                        .font(.system(size: 12, weight: .medium)).foregroundStyle(Ink.violet).fixedSize()
                        .help("按本地日期统计已完成的文件编辑次数，悬停查看每天的数字")
                        .padding(.trailing, 7)
                }
                ScopeSearch(placeholder: "搜索分支、会话或文件", query: $search).frame(maxWidth: 240)
            }.padding(.horizontal, 24).frame(height: 68)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ActivityNotice(board: board) { model.refreshOverview(force: true) }
                    ForEach(rows) { item in
                        CheckoutCard(row: item.listing, checkout: item.checkout, matches: item.matches,
                                     search: item.checkout.map { sessionQuery($0.target) } ?? "",
                                     peak: peak, totals: item.totals, previewCount: rows.count == 1 ? 6 : rows.count == 2 ? 3 : 1,
                                     model: model, browser: browser, snapshot: snapshot)
                    }
                    if !past.isEmpty {
                        HStack(spacing: 7) {
                            Image(systemName: "clock.arrow.circlepath")
                            Text("历史记录")
                            Metric(value: past.count)
                        }.font(.system(size: 13, weight: .semibold)).foregroundStyle(Ink.muted).padding(.top, 9)
                        ForEach(past) { target in
                            let matches = sessions(target)
                            Button {
                                browser.board.show(on: target, search: sessionQuery(target))
                                browser.page = .sessions
                            } label: {
                                HStack(spacing: 9) {
                                    Image(systemName: target.branch.symbol).foregroundStyle(Ink.muted)
                                    Text(target.branch.label).font(.system(size: 13.5, weight: .medium))
                                    Text(target.tree.displayName).font(Ink.caption).foregroundStyle(Ink.muted)
                                    Spacer()
                                    if let first = matches.first {
                                        Text(first.session.name.singleLine).font(Ink.caption).lineLimit(1)
                                            .foregroundStyle(Ink.muted).help(first.session.name)
                                    }
                                    Label("\(matches.count)", systemImage: "sparkles").foregroundStyle(Ink.violet)
                                    Image(systemName: "chevron.right").foregroundStyle(Ink.subtle)
                                }.lineLimit(1).truncationMode(.middle).padding(.horizontal, 15).frame(height: 44)
                                    .island(radius: 10).contentShape(Rectangle())
                            }.buttonStyle(.plain).help(target.tree.root)
                        }
                    }
                    if rows.isEmpty && past.isEmpty && !board.loading && board.inventoryError == nil {
                        Text(search.isEmpty ? "没有工作树" : "没有匹配的工作树")
                            .foregroundStyle(Ink.muted).frame(maxWidth: .infinity).padding(.top, 60)
                    }
                }.padding(.horizontal, 23).padding(.bottom, 22)
            }
        }.background(Ink.canvas)
    }
}

private struct CheckoutCard: View {
    let row: TreeListing
    let checkout: ActivityCheckout?
    let matches: [SessionActivity.Match]
    let search: String
    let peak: Int
    let totals: [Date: Int]
    let previewCount: Int
    let model: ScopeModel
    let browser: BrowserState
    let snapshot: GitSnapshot
    @State private var expanded = false
    @State private var hovered = false

    private var current: Bool { WorkspaceScope.stablePath(row.path) == snapshot.tree.root }
    private var tone: Color {
        if row.prunable { return Ink.red }
        if row.locked { return Ink.gold }
        if current { return Ink.accent }
        return row.branch == nil ? Ink.muted : Ink.green
    }
    private var title: String { row.bare ? "裸仓库" : row.branch?.singleLine ?? "分离 HEAD" }
    private var previews: [SessionActivity.Match] {
        var visible = Array(matches.prefix(previewCount))
        // Keep the last actual edit visible while an active session only runs commands.
        if !visible.contains(where: { $0.link.evidence == .edited }),
           let editor = matches.first(where: { $0.link.evidence == .edited }) {
            visible.append(editor)
        }
        return visible
    }

    private var pathLabel: String {
        let url = URL(fileURLWithPath: row.path)
        guard checkout?.tree.isLinked == true else { return url.lastPathComponent.singleLine }
        let parent = url.deletingLastPathComponent().lastPathComponent
        if checkout?.tree.displayName != checkout?.tree.name {
            return (parent + "/" + url.lastPathComponent).singleLine
        }
        return url.lastPathComponent.singleLine
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 15, style: .continuous)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 13) {
                SymbolTile(symbol: row.prunable ? "exclamationmark.triangle" :
                           row.bare ? "archivebox" : ActivityBranch(row.branch).symbol, tone: tone, side: 39)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text(title).font(.system(size: 16, weight: .semibold))
                            .lineLimit(1).truncationMode(.middle).help(title)
                        if current { ScopeBadge(text: "当前", color: Ink.accent).fixedSize() }
                        if row.locked { Image(systemName: "lock.fill").foregroundStyle(Ink.gold).help("已锁定") }
                        if row.prunable { ScopeBadge(text: "路径失效", color: Ink.red) }
                    }
                    HStack(spacing: 8) {
                        Label(pathLabel, systemImage: "folder").lineLimit(1).truncationMode(.middle)
                            .help(row.path)
                        if let hash = row.head {
                            Circle().fill(Ink.subtle.opacity(0.55)).frame(width: 3, height: 3)
                            Button(String(hash.prefix(8))) { SystemAction.copy(hash) }
                                .font(.system(size: 12, design: .monospaced)).buttonStyle(.plain).fixedSize()
                                .help("复制完整哈希 · " + hash)
                        }
                    }.font(.system(size: 12)).foregroundStyle(Ink.muted)
                }.frame(maxWidth: .infinity, alignment: .leading)
                if let tree = checkout?.tree {
                    if peak > 0 { EditChart(totals: totals, ceiling: peak).padding(.trailing, 10) }
                    Button { browser.select(tree, model: model) } label: {
                        HStack(spacing: 9) {
                            if let status = model.overviewStatus(tree) {
                                if status.conflicts > 0 {
                                    Label("\(status.conflicts)", systemImage: "exclamationmark.triangle.fill")
                                        .foregroundStyle(Ink.red).help(status.headline)
                                } else if status.fileCount > 0 {
                                    Label("\(status.fileCount)", systemImage: "doc.text")
                                        .foregroundStyle(Ink.accent).help(status.headline)
                                } else {
                                    Image(systemName: "checkmark.circle").foregroundStyle(Ink.green)
                                        .help("工作区干净")
                                }
                            }
                            Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(Ink.subtle)
                        }.font(.system(size: 13, weight: .medium)).monospacedDigit()
                            .padding(.horizontal, 10).frame(minWidth: 69, minHeight: 31)
                            .background(Ink.canvas, in: RoundedRectangle(cornerRadius: 8)).contentShape(Rectangle())
                    }.buttonStyle(.plain).help("查看文件改动").accessibilityLabel("查看 \(title) 的文件改动")
                } else if !row.prunable && !row.bare && !browser.board.loading {
                    Image(systemName: "exclamationmark.circle").foregroundStyle(Ink.gold)
                        .help("工作树不在允许范围内或无法核验")
                }
            }.padding(.horizontal, 17).frame(minHeight: 70)
                .background {
                    if let tree = checkout?.tree {
                        Color.clear.contentShape(Rectangle()).onTapGesture { browser.select(tree, model: model) }
                    }
                }
            if let checkout, !matches.isEmpty {
                let previews = previews
                Hairline().padding(.horizontal, 17)
                HStack(alignment: .top, spacing: 12) {
                    Button {
                        browser.board.show(on: checkout.target, search: search)
                        browser.page = .sessions
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "sparkles")
                            Text("AI 会话").fontWeight(.medium)
                            Metric(value: matches.count, tone: Ink.violet)
                        }.font(.system(size: 12.5)).foregroundStyle(Ink.violet)
                            .frame(height: 34).contentShape(Rectangle())
                    }.buttonStyle(.plain).fixedSize().help("查看此分支关联的所有会话")
                    Hairline(vertical: true).frame(height: 14).padding(.top, 10)
                    VStack(spacing: 2) {
                        ForEach(expanded ? matches : previews, id: \.session.id) { match in
                            Button {
                                browser.board.show(match.session.id, on: checkout.target, search: search)
                                browser.page = .sessions
                            } label: {
                                HStack(spacing: 10) {
                                    if match.link.recentlyActive { RunningMark(compact: true) }
                                    Text(match.session.name.singleLine).lineLimit(1)
                                        .font(.system(size: 13.5, weight: .medium)).help(match.session.name)
                                    Spacer(minLength: 0)
                                    EvidenceLabel(link: match.link)
                                    ActivityTime(date: match.link.date).frame(minWidth: 68, alignment: .trailing)
                                }.frame(height: 34).contentShape(Rectangle())
                            }.buttonStyle(HoverRowStyle())
                        }
                    }
                    if matches.count > previews.count {
                        IconButton(expanded ? "收起会话" : "展开全部会话",
                                   expanded ? "chevron.up" : "chevron.down") { expanded.toggle() }
                            .foregroundStyle(Ink.muted).padding(.top, 2)
                    } else { Color.clear.frame(width: 30, height: 1) }
                }.padding(.horizontal, 17).padding(.vertical, 5)
            } else if checkout != nil && browser.board.sessionError == nil {
                Label(browser.board.loading ? "正在读取会话" : "暂无关联会话", systemImage: "sparkles")
                    .font(Ink.caption).foregroundStyle(Ink.subtle).padding(.leading, 18).padding(.bottom, 14)
            }
        }
        .background(Ink.paper, in: shape)
        .overlay { shape.strokeBorder(current ? Ink.indigo.opacity(0.55) : hovered ? Ink.subtle.opacity(0.5) : Ink.edge,
                                      lineWidth: current ? 1.2 : 0.8).allowsHitTesting(false) }
        .shadow(color: Ink.graphite.opacity(0.025), radius: 3, y: 2)
        .onHover { hovered = $0 }
        .task(id: checkout?.target) {
            if let tree = checkout?.tree, tree != model.browsing, !model.showingSidebar {
                model.request(tree, priority: false, maxAge: 30)
            }
        }
        .contextMenu {
            if let checkout {
                Button("查看改动") { browser.select(checkout.tree, model: model) }
                Button("查看提交图") { browser.select(checkout.tree, model: model, page: .history) }
                Button("在 Finder 中显示") { SystemAction.reveal(checkout.tree.root) }
                Divider()
            }
            Button("复制工作树路径") { SystemAction.copy(row.path) }
            if let branch = row.branch { Button("复制分支名") { SystemAction.copy(branch) } }
        }
    }
}
