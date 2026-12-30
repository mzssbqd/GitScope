import SwiftUI

/// A missing measurement stays distinct from a measured zero in both rankings.
struct UsageRanking {
    struct Entry: Identifiable {
        let id: String
        let name: String
        let tree: Worktree
        let total: Int64?
        let archived: Bool
    }

    static let previewLimit = 5
    let ranked: [Entry]
    let others: [Entry]
    var peak: Int64 { ranked.first?.total ?? 0 }

    init(entries: [Entry], search: String, byTree: Bool = false) {
        let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let found = entries.filter {
            term.isEmpty || $0.name.localizedCaseInsensitiveContains(term) ||
                (byTree ? $0.tree.root : $0.id).localizedCaseInsensitiveContains(term)
        }
        ranked = found.filter { ($0.total ?? 0) > 0 }.sorted { ($0.total ?? 0) > ($1.total ?? 0) }
        others = found.filter { ($0.total ?? 0) == 0 }
    }

    init(sessions: [SessionTokens], search: String) {
        let duplicates = Set(Dictionary(grouping: sessions, by: \.session.name).filter { $0.value.count > 1 }.keys)
        let entries = sessions.map { row in
            let suffix = duplicates.contains(row.session.name) ? " · " + row.id.suffix(6) : ""
            return Entry(id: row.id, name: row.session.name.singleLine + suffix, tree: row.session.tree,
                         total: row.measurement?.period.total, archived: row.session.archived)
        }
        self.init(entries: entries, search: search)
    }

    func rows(expanded: Bool) -> [Entry] {
        expanded ? ranked + others : Array(ranked.prefix(Self.previewLimit))
    }

    func entry(_ id: String) -> Entry? {
        ranked.first(where: { $0.id == id }) ?? others.first(where: { $0.id == id })
    }
}

private enum UsageGrouping: String, CaseIterable {
    case sessions = "按会话"
    case trees = "按工作树"
}

struct SessionUsageView: View {
    let board: ActivityBoard
    let scope: UsageBoard.Detail
    let preferences: Preferences
    let retry: () -> Void
    @Environment(\.workspaceSpacing) private var spacing
    @State private var search = ""
    @State private var showAll = false
    @State private var showInfo = false
    private var usage: UsageBoard { board.usage }
    private var group: TokenGroup? {
        switch scope {
        case .project, .worktrees: usage.report?.project
        case .worktree(let tree): usage.report?.worktrees[tree]
        }
    }

    private var scopeTitle: String {
        switch scope {
        case .project, .worktrees: "全部工作树"
        case .worktree(let tree): board.title(tree)
        }
    }

    private var byTree: Bool { scope == .worktrees }
    private var grouping: Binding<UsageGrouping> {
        Binding(get: { byTree ? .trees : .sessions }, set: { mode in
            if (mode == .trees) != byTree { usage.detail = mode == .trees ? .worktrees : .project }
        })
    }

    private func entries(_ group: TokenGroup) -> UsageRanking {
        if byTree {
            let rows = board.trees.map { tree in
                UsageRanking.Entry(id: tree.id, name: board.title(tree), tree: tree,
                                   total: usage.report?.worktrees[tree]?.measurement?.period.total, archived: false)
            }
            return UsageRanking(entries: rows, search: search, byTree: true)
        }
        return UsageRanking(sessions: group.sessions, search: search)
    }

    var body: some View {
        VStack(spacing: spacing.gap) {
            header
            if let group, !group.sessions.isEmpty {
                let list = entries(group)
                let selected = usage.selectedSessionID.flatMap { id in group.sessions.first(where: { $0.id == id }) }
                GeometryReader { proxy in
                    HStack(alignment: .top, spacing: 16) {
                        ranking(list)
                            .frame(width: floor((proxy.size.width - 16) * 0.47))
                            .workspaceSurface()
                        ScrollView {
                            inspector(group, selected: selected, list: list, available: proxy.size.height)
                        }.scrollBounceBehavior(.basedOnSize).workspaceSurface()
                    }
                }
            } else {
                VStack(spacing: 12) {
                    if let error = usage.error {
                        Label("用量暂不可用", systemImage: "exclamationmark.circle").help(error)
                        Button("重试", action: retry).buttonStyle(ScopeButtonStyle())
                    } else if usage.report == nil {
                        ProgressView()
                    } else {
                        Image(systemName: "bubble.left.and.bubble.right").font(.system(size: 31))
                        Text("没有关联的会话")
                        if scope != .project {
                            Button("查看全部工作树") { usage.detail = .project }.buttonStyle(.link)
                        }
                    }
                }.font(.system(size: 16)).foregroundStyle(Ink.muted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity).workspaceSurface()
            }
        }
        .onChange(of: scope) { _, _ in search = ""; showAll = false }
        .onChange(of: search) { _, _ in usage.selectedSessionID = nil }
        .onChange(of: usage.report?.asOf, initial: true) { _, _ in
            guard let id = usage.selectedSessionID, let group else { return }
            if !entries(group).rows(expanded: false).contains(where: { $0.id == id }) { showAll = true }
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Button { usage.detail = nil } label: {
                Image(systemName: "chevron.left").font(.system(size: 16, weight: .semibold))
                    .frame(width: 35, height: 35).workspaceSurface(radius: 10)
            }.buttonStyle(.plain).accessibilityLabel("返回工作树").help("返回工作树 Esc")
            Text("用量明细").font(.system(size: 24, weight: .bold)).fixedSize()
            Spacer(minLength: 0)
            if !byTree {
                Menu {
                    Button("全部工作树") { usage.detail = .project }
                    Divider()
                    ForEach(board.trees) { tree in
                        Button(board.title(tree)) { usage.open(tree) }
                    }
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "arrow.triangle.branch")
                        Text(scopeTitle).lineLimit(1).truncationMode(.middle)
                        Image(systemName: "chevron.down").font(.system(size: 10, weight: .bold))
                    }.font(.system(size: 14, weight: .semibold)).foregroundStyle(Ink.main)
                        .padding(.horizontal, 10).frame(height: 32).workspaceSurface(radius: 9)
                }.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).frame(maxWidth: 244, alignment: .trailing)
                    .accessibilityLabel("选择工作树").accessibilityValue(scopeTitle).help(scopeTitle)
            }
            PeriodMenu(usage: usage)
            ReadingSizeControl(preferences: preferences)
                .padding(.horizontal, 3).frame(height: 35).workspaceSurface(radius: 9)
        }
    }

    private func ranking(_ list: UsageRanking) -> some View {
        let count = list.ranked.count + list.others.count
        let hasMore = count > UsageRanking.previewLimit || !list.others.isEmpty
        let query = !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let visible = list.rows(expanded: showAll || query)
        return VStack(spacing: 8) {
            ScopeSegments(label: "用量分组", selection: grouping).padding(.horizontal, 6)
            if count > UsageRanking.previewLimit || !search.isEmpty {
                ScopeSearch(placeholder: byTree ? "搜索分支或目录" : "搜索会话", query: $search, prominent: true)
                    .padding(.horizontal, 6)
            }
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(spacing: 3) {
                        ForEach(visible) { item in rank(item, peak: list.peak) }
                        if visible.isEmpty {
                            let noUsage = list.others.contains(where: { $0.total != nil }) ?
                                "所选时段没有新增用量" : "暂无本机用量记录"
                            let noMatch = byTree ? "没有匹配的工作树" : "没有匹配的会话"
                            Text(query ? noMatch : noUsage)
                                .font(.system(size: 15)).foregroundStyle(Ink.muted).padding(.vertical, 18)
                        }
                    }
                }.scrollBounceBehavior(.basedOnSize)
                    .onChange(of: usage.selectedSessionID, initial: true) { _, id in
                        if let id { reader.scrollTo(id) }
                    }
                    .onChange(of: showAll) { _, expanded in
                        if expanded, let id = usage.selectedSessionID { reader.scrollTo(id) }
                    }
            }.id(scope)
            if hasMore && !query {
                Button {
                    showAll.toggle()
                    if !showAll, let id = usage.selectedSessionID,
                       !list.rows(expanded: false).contains(where: { $0.id == id }) {
                        usage.selectedSessionID = nil
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text(showAll ? "收起" : byTree ? "显示全部工作树" : "显示全部会话")
                        Image(systemName: showAll ? "chevron.up" : "chevron.down").font(.system(size: 11, weight: .bold))
                    }.font(.system(size: 14, weight: .semibold)).foregroundStyle(Ink.accent)
                        .frame(maxWidth: .infinity, minHeight: 33).contentShape(Rectangle())
                }.buttonStyle(HoverRowStyle()).help("包含所选时段没有增长或没有本机记录的项目")
            }
        }.padding(.horizontal, 10).padding(.top, 16).padding(.bottom, 9)
    }

    private func rank(_ row: UsageRanking.Entry, peak: Int64) -> some View {
        let selected = usage.selectedSessionID == row.id
        let name = row.name
        let running = !byTree && !row.archived && board.activity.running.contains(row.id)
        let state = byTree ? "查看会话用量" : row.archived ? "已归档" : running ? "正在运行" : "历史会话"
        let symbol = byTree ? (row.tree.isLinked ? "arrow.triangle.branch" : "house") :
            (row.archived ? "archivebox" : running ? "play.circle.fill" : "clock")
        let total = row.total
        return Button {
            if byTree { usage.open(row.tree) }
            else { usage.selectedSessionID = selected ? nil : row.id }
        } label: {
            VStack(spacing: 7) {
                HStack(spacing: 8) {
                    Image(systemName: symbol)
                        .foregroundStyle(running ? Ink.green : Ink.muted).help(state)
                    Text(name).font(.system(size: preferences.readingSize.title, weight: .medium))
                        .truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading)
                    Text(total == nil ? "无记录" : UsageText.value(total))
                        .font(.system(size: preferences.readingSize.treeText, weight: .semibold))
                        .foregroundStyle((total ?? 0) > 0 ? Ink.accent : Ink.muted).monospacedDigit().fixedSize()
                }.lineLimit(1)
                if let total, total > 0 {
                    GeometryReader { proxy in
                        Capsule().fill(Ink.edge)
                            .overlay(alignment: .leading) {
                                Capsule().fill(Ink.chart)
                                    .frame(width: max(2, proxy.size.width * CGFloat(total) / CGFloat(peak)))
                            }
                    }.frame(height: 7).accessibilityHidden(true)
                }
            }.padding(.horizontal, 12)
                .containerRelativeFrame(.vertical) { available, _ in
                    let slots = CGFloat(UsageRanking.previewLimit)
                    return min(74, max(44, floor((available - 3 * (slots - 1)) / slots)))
                }
                .background(selected ? Ink.highlight : .clear, in: RoundedRectangle(cornerRadius: 9))
                .contentShape(Rectangle())
        }.buttonStyle(HoverRowStyle()).accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityLabel(name + "，" + state).accessibilityValue(UsageText.exact(total))
            .help(name + " · " + state + "\n" + UsageText.exact(total))
    }

    private func inspector(_ group: TokenGroup, selected: SessionTokens?, list: UsageRanking, available: CGFloat) -> some View {
        let data = selected == nil ? group.measurement : selected?.measurement
        let compact = available < 450
        return VStack(alignment: .leading, spacing: compact ? 12 : 18) {
            HStack(spacing: 7) {
                if selected != nil {
                    Button { usage.selectedSessionID = nil } label: {
                        Image(systemName: "chevron.left.circle.fill").font(.system(size: 21)).foregroundStyle(Ink.accent)
                    }.buttonStyle(.plain).accessibilityLabel("返回汇总").help("返回汇总")
                }
                let name = selected.map { list.entry($0.id)?.name ?? $0.session.name.singleLine } ??
                    (byTree || scope == .project ? "项目用量" : "工作树用量")
                Text(name).font(.system(size: preferences.readingSize.treeTitle, weight: .bold))
                    .lineLimit(2).truncationMode(.middle).help(name)
                Spacer(minLength: 0)
                let incomplete = selected == nil && usage.report?.incompleteScan == true
                let warning = incomplete || data?.partial == true || data?.estimatedBaseline == true
                Button { showInfo.toggle() } label: {
                    Image(systemName: warning ? "exclamationmark.circle.fill" : "info.circle")
                        .foregroundStyle(warning ? Ink.gold : Ink.muted)
                        .font(.system(size: 16, weight: .medium)).frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }.buttonStyle(.plain).help("记录时间与统计范围").accessibilityLabel("记录时间与统计范围")
                    .popover(isPresented: $showInfo) {
                        UsageFootnote(data: data, group: selected == nil ? group : nil, incomplete: incomplete)
                            .padding(18).frame(width: 300).foregroundStyle(Ink.main).background(Ink.paper)
                    }
            }
            if let selected, scope == .project {
                Label(board.title(selected.session.tree), systemImage: "arrow.triangle.branch")
                    .lineLimit(1).truncationMode(.middle).foregroundStyle(Ink.muted)
                    .font(.system(size: preferences.readingSize.treeText))
            }
            if let data {
                let height = available - (selected != nil && scope == .project ? 232 : 195)
                UsageBreakdown(data: data, period: usage.period, side: min(252, max(152, height)))
            } else {
                Label("没有可核对的本机记录", systemImage: "chart.bar.xaxis").foregroundStyle(Ink.muted)
            }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(compact ? 15 : 22)
            .id(selected?.id)
    }
}

struct UsageInfo: View {
    let group: TokenGroup
    let period: TokenPeriod
    let incomplete: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("项目用量 · " + period.rawValue).font(.system(size: 18, weight: .bold))
            if let data = group.measurement {
                UsageBreakdown(data: data, period: period, side: 175)
            }
            UsageFootnote(data: group.measurement, group: group, incomplete: incomplete)
        }.padding(21).frame(width: 376).foregroundStyle(Ink.main).background(Ink.paper)
    }
}

private struct UsageFootnote: View {
    let data: TokenMeasurement?
    let group: TokenGroup?
    let incomplete: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let group { Text(UsageText.coverage(group)) }
            if data != nil { Text(UsageText.span(data)) }
            if data == nil && group == nil { Text("暂无本机用量记录") }
            if incomplete || data?.partial == true {
                Label("部分记录无法核实", systemImage: "exclamationmark.triangle").foregroundStyle(Ink.gold)
            }
            if data?.estimatedBaseline == true { Text("派生会话仅计首条记录后的增长") }
            if let data, data.resets > 0 { Text("计数重置 \(data.resets) 次，已分段累计") }
        }.font(.system(size: 13)).foregroundStyle(Ink.muted).help("本机日志中的 Token 记录，不代表账户额度或积分")
    }
}

/// Select one component at a time. Reasoning is already included in output.
private struct UsageBreakdown: View {
    enum Component: String, CaseIterable {
        case cached = "缓存输入"
        case uncached = "非缓存输入"
        case output = "输出"

        var color: Color {
            switch self {
            case .cached: Ink.branch
            case .uncached: Ink.chart
            case .output: Ink.violet
            }
        }

        func value(_ counts: TokenCounts) -> Int64 {
            switch self {
            case .cached: counts.cached
            case .uncached: counts.uncached
            case .output: counts.output
            }
        }
    }
    let data: TokenMeasurement
    let period: TokenPeriod
    let side: CGFloat
    @State private var selection: Component?

    var body: some View {
        let counts = data.period
        let number = selection?.value(counts) ?? counts.total
        let label = selection?.rawValue ?? (period == .all ? "累计用量" : "时段用量")
        VStack(spacing: 16) {
            ZStack {
                Circle().strokeBorder(Ink.edge, lineWidth: side * 0.105)
                if counts.total > 0 {
                    ForEach(Component.allCases, id: \.self) { part in
                        slice(part, counts)
                    }
                }
                Button { selection = nil } label: {
                    VStack(spacing: 4) {
                        Text(label).font(.system(size: 14, weight: .medium)).foregroundStyle(Ink.muted)
                        Text(UsageText.value(number))
                            .font(.system(size: min(36, side * 0.17), weight: .bold, design: .rounded))
                            .monospacedDigit().lineLimit(1).minimumScaleFactor(0.57)
                            .foregroundStyle(Ink.main)
                    }.frame(width: side * 0.71).contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .help(selection == nil ? UsageText.periodTotal(data) : UsageText.exact(number) + " · 返回总量")
                    .accessibilityLabel(label).accessibilityValue(UsageText.exact(number))
            }.frame(width: side, height: side)
            if counts.total > 0 {
                HStack(spacing: 4) {
                    ForEach(Component.allCases, id: \.self) { part in
                        Button { select(part) } label: {
                            HStack(spacing: 5) {
                                Circle().fill(part.color).frame(width: 9, height: 9)
                                Text(part.rawValue).font(.system(size: 14, weight: .medium)).lineLimit(1)
                            }.padding(.horizontal, 6).frame(height: 31)
                                .background(selection == part ? Ink.inset : .clear, in: RoundedRectangle(cornerRadius: 8))
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityAddTraits(selection == part ? .isSelected : [])
                            .accessibilityValue(UsageText.exact(part.value(counts)))
                            .help(part.rawValue + " " + UsageText.exact(part.value(counts)))
                    }
                }.fixedSize()
            }
            if let selection {
                Hairline()
                VStack(spacing: 6) {
                    if selection == .output && counts.reasoning > 0 {
                        Text("其中推理输出 " + UsageText.value(counts.reasoning)).help(UsageText.exact(counts.reasoning))
                    } else {
                        let fraction = Double(number) / Double(max(1, counts.total))
                        Text("占总用量 " + fraction.formatted(.percent.precision(.fractionLength(0...1))))
                    }
                }
            } else if data.lifetime.total > counts.total || counts.cacheRate != nil {
                Hairline()
                HStack(spacing: 14) {
                    if data.lifetime.total > counts.total {
                        Text("累计 " + UsageText.value(data.lifetime.total))
                            .help(UsageText.exact(data.lifetime.total))
                    }
                    if counts.cacheRate != nil { Text("输入缓存率 " + UsageText.rate(counts)) }
                }
            }
        }.frame(maxWidth: .infinity)
            .font(.system(size: 14, weight: .medium)).foregroundStyle(Ink.muted).monospacedDigit()
            .contextMenu { Button("复制精确用量") { SystemAction.copy(UsageText.detail(data)) } }
            .onChange(of: counts.total) { _, newValue in
                if newValue == 0 { selection = nil }
            }
    }

    private func select(_ part: Component) {
        selection = selection == part ? nil : part
    }

    private func slice(_ part: Component, _ counts: TokenCounts) -> some View {
        let offset: Int64
        switch part {
        case .cached: offset = 0
        case .uncached: offset = counts.cached
        case .output: offset = counts.input
        }
        let start = CGFloat(offset) / CGFloat(counts.total)
        let end = CGFloat(offset + part.value(counts)) / CGFloat(counts.total)
        let weight = side * 0.105
        let arc = Circle().inset(by: weight / 2).trim(from: start, to: end)
            .stroke(style: StrokeStyle(lineWidth: weight))
        return Button { select(part) } label: {
            arc.fill(part.color).contentShape(arc)
        }.buttonStyle(.plain)
            .rotationEffect(.degrees(-90)).opacity(selection == nil || selection == part ? 1 : 0.22)
            .accessibilityHidden(true)
    }
}
