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

    init(sessions: [SessionTokens], search: String, slice: TokenSlice? = nil) {
        let duplicates = Set(Dictionary(grouping: sessions, by: \.session.name).filter { $0.value.count > 1 }.keys)
        let entries = sessions.map { row in
            let suffix = duplicates.contains(row.session.name) ? " · " + row.id.suffix(6) : ""
            return Entry(id: row.id, name: row.session.name.singleLine + suffix, tree: row.session.tree,
                         total: row.counts(in: slice)?.total, archived: row.session.archived)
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
    let report: TokenReport
    let group: TokenGroup
    let size: ReadingSize
    private var usage: UsageBoard { board.usage }
    @State private var search = ""
    @State private var showAll = false
    @State private var searching = false
    @State private var info = false
    @FocusState private var typing: Bool

    private var grouping: Binding<UsageGrouping> {
        Binding(get: { usage.byTree ? .trees : .sessions }, set: { mode in
            if (mode == .trees) != usage.byTree { usage.showProject(byTree: mode == .trees) }
        })
    }

    private var entries: UsageRanking {
        if usage.byTree {
            let rows = board.trees.map { tree in
                UsageRanking.Entry(id: tree.id, name: board.title(tree), tree: tree,
                                   total: report.worktrees[tree]?.counts(in: usage.selection)?.total, archived: false)
            }
            return UsageRanking(entries: rows, search: search, byTree: true)
        }
        return UsageRanking(sessions: group.sessions, search: search, slice: usage.selection)
    }

    var body: some View {
        let list = entries
        let selected = usage.selectedSessionID.flatMap { id in group.sessions.first { $0.id == id } }
        GeometryReader { proxy in
            let gap = UsageLayout.columnGap(proxy.size.width)
            HStack(alignment: .top, spacing: gap) {
                ranking(list, height: proxy.size.height)
                    .frame(width: floor((proxy.size.width - gap) / 2))
                composition(selected, list: list)
            }
        }
        .onChange(of: usage.tree) { reset() }
        .onChange(of: usage.byTree) { reset() }
        .onChange(of: usage.selectedSessionID, initial: true) { _, id in
            guard let id else { return }
            reset()
            if !list.rows(expanded: false).contains(where: { $0.id == id }) { showAll = true }
        }
    }

    private func reset() {
        search = ""
        searching = false
        showAll = false
    }

    private func ranking(_ list: UsageRanking, height: CGFloat) -> some View {
        let count = list.ranked.count + list.others.count
        let hasMore = count > UsageRanking.previewLimit || !list.others.isEmpty
        let visible = list.rows(expanded: showAll || searching)
        let rows = UsageLayout.rankingRows(available: height, size: size)
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 10) {
                if searching {
                    Image(systemName: "magnifyingglass").foregroundStyle(Ink.muted)
                    TextField(usage.byTree ? "搜索分支或目录" : "搜索会话", text: $search)
                        .textFieldStyle(.plain).font(.system(size: 15)).focused($typing)
                        .onExitCommand { reset() }
                    IconButton("结束搜索", "xmark.circle.fill") { reset() }
                } else {
                    ScopeSegments(label: "用量分组", selection: grouping).frame(width: 165)
                    Spacer(minLength: 0)
                    if hasMore {
                        Button(showAll ? "收起" : "全部 \(count)") {
                            showAll.toggle()
                            if !showAll, let id = usage.selectedSessionID,
                               !list.rows(expanded: false).contains(where: { $0.id == id }) {
                                usage.selectedSessionID = nil
                            }
                        }.buttonStyle(.plain).font(.system(size: 14, weight: .medium))
                            .foregroundStyle(Ink.accent).help("包括没有新增用量和没有本机记录的项目")
                    }
                    IconButton(usage.byTree ? "搜索工作树" : "搜索会话", "magnifyingglass") {
                        searching = true
                        usage.selectedSessionID = nil
                        typing = true
                    }.foregroundStyle(Ink.muted)
                }
            }.frame(height: 34)
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(visible) { item in
                            rank(item, peak: list.peak).frame(height: rows.height)
                        }
                        if visible.isEmpty {
                            Text(searching ? "没有匹配项" : "所选时段没有新增用量")
                                .font(.system(size: 15)).foregroundStyle(Ink.muted).padding(.vertical, 18)
                        }
                    }
                }.frame(height: rows.height * CGFloat(rows.count)).scrollBounceBehavior(.basedOnSize)
                    .onChange(of: usage.selectedSessionID, initial: true) { _, id in
                        if let id { reader.scrollTo(id) }
                    }
                    .onChange(of: showAll) { _, expanded in
                        if expanded, let id = usage.selectedSessionID { reader.scrollTo(id) }
                    }
            }.id(usage.selection)
        }
    }

    private func rank(_ row: UsageRanking.Entry, peak: Int64) -> some View {
        let selected = usage.selectedSessionID == row.id
        let running = !usage.byTree && !row.archived && board.activity.running.contains(row.id)
        let state = usage.byTree ? "查看会话用量" : row.archived ? "已归档" : running ? "正在运行" : "历史会话"
        let icon = usage.byTree ? (row.tree.isLinked ? "arrow.triangle.branch" : "house") :
            (row.archived ? "archivebox" : running ? "play.circle.fill" : "clock")
        return Button {
            if usage.byTree { usage.open(row.tree) }
            else { usage.selectedSessionID = selected ? nil : row.id }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: icon).frame(width: 17).foregroundStyle(running ? Ink.green : Ink.muted)
                VStack(alignment: .leading, spacing: 4) {
                    Text(row.name).font(.system(size: size.treeText + 1, weight: selected ? .bold : .medium))
                        .lineLimit(1).truncationMode(.middle)
                    if let total = row.total, total > 0 {
                        GeometryReader { proxy in
                            Capsule().fill(Ink.inset).overlay(alignment: .leading) {
                                Capsule().fill(Ink.chart).frame(width: max(2, proxy.size.width * CGFloat(total) / CGFloat(peak)))
                            }
                        }.frame(height: 5)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                Text(row.total == nil ? "无记录" : UsageText.value(row.total))
                    .font(.system(size: size.treeText, weight: .semibold)).monospacedDigit()
                    .foregroundStyle((row.total ?? 0) > 0 ? Ink.accent : Ink.muted)
                    .lineLimit(1).minimumScaleFactor(0.8).frame(width: size.treeText * 5.5, alignment: .trailing)
            }.padding(.horizontal, 6).frame(maxHeight: .infinity)
                .background(selected ? Ink.highlight : .clear).contentShape(Rectangle())
        }.buttonStyle(HoverRowStyle()).accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityLabel(row.name + "，" + state).accessibilityValue(UsageText.exact(row.total))
            .help(row.name + " · " + state + "\n" + UsageText.exact(row.total))
    }


    private func scopeTitle(_ id: String) -> String {
        if let tree = usage.tree { return board.title(tree) }
        let trees = report.worktrees.filter { $0.value.sessions.contains { $0.id == id } }.keys
        if trees.count == 1, let tree = trees.first { return board.title(tree) }
        return "\(trees.count) 棵工作树"
    }

    private func composition(_ selected: SessionTokens?, list: UsageRanking) -> some View {
        let data = selected == nil ? group.measurement(in: usage.selection) : selected?.measurement(in: usage.selection)
        let range = usage.selection.map(report.describe) ?? report.period.rawValue
        let counts = selected == nil ? group.counts(in: usage.selection) : selected?.counts(in: usage.selection)
        let name = selected.map { list.entry($0.id)?.name ?? $0.session.name.singleLine } ?? "用量构成"
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                if selected != nil || usage.unavailableEditor {
                    Button { usage.stepBack() } label: {
                        Image(systemName: "chevron.left.circle.fill").font(.system(size: 18)).foregroundStyle(Ink.accent)
                    }.buttonStyle(.plain).help("返回汇总 Esc").accessibilityLabel("返回汇总")
                }
                Text(name).font(.system(size: size.treeTitle, weight: .bold))
                    .lineLimit(1).truncationMode(.middle).help(name)
                Spacer(minLength: 0)
                if usage.selection != usage.selection?.day.map(TokenSlice.day) || selected != nil {
                    Text(UsageText.value(counts?.total)).font(.system(size: size.title, weight: .bold))
                        .monospacedDigit().fixedSize().help(UsageText.exact(counts?.total))
                }
                if let selected {
                    IconButton("查看会话、所属工作树和精确用量", "info.circle") { info = true }
                        .foregroundStyle(Ink.muted)
                        .popover(isPresented: $info) {
                            UsageInfo(title: name + " · " + scopeTitle(selected.id), data: data,
                                      incomplete: false, range: range)
                        }
                }
            }.frame(height: 34)
            if usage.unavailableEditor {
                Text("该会话没有归属于此项目的用量记录").foregroundStyle(Ink.muted)
            } else if let counts, counts.total > 0 {
                UsageBreakdown(counts: counts, size: size)
                    .id(selected?.id).contextMenu {
                        if let data {
                            Button("复制精确用量") { SystemAction.copy(range + "\n" + UsageText.detail(data)) }
                        }
                    }
            } else {
                Text(counts == nil ? "没有可核对的本机记录" : "所选时段没有新增用量")
                    .foregroundStyle(Ink.muted).font(.system(size: 15)).padding(.top, 18)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The strip partitions all Tokens. The idle ring compares cached input to input alone.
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

    let counts: TokenCounts
    let size: ReadingSize
    @State private var selection: Component?

    var body: some View {
        GeometryReader { proxy in
            let side = min(206, proxy.size.height - 6, max(95, proxy.size.width * 0.44))
            HStack(spacing: min(32, max(12, proxy.size.width * 0.05))) {
                ring(side: side)
                VStack(spacing: 0) {
                    partsBar
                    ForEach(Component.allCases, id: \.self) { part in
                        let value = part.value(counts)
                        Button { select(part) } label: {
                            HStack(spacing: 6) {
                                Circle().fill(part.color).frame(width: 10, height: 10)
                                Text(part.rawValue).fontWeight(.medium)
                                Spacer(minLength: 0)
                                Text(UsageText.value(value)).fontWeight(.semibold).monospacedDigit()
                            }
                            .font(.system(size: min(size.treeText + 1, proxy.size.width / 22)))
                            .lineLimit(1).minimumScaleFactor(0.76)
                            .foregroundStyle(selection == part ? Ink.accent : Ink.main)
                            .frame(maxHeight: 44).contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityAddTraits(selection == part ? .isSelected : [])
                            .accessibilityLabel(part.rawValue).accessibilityValue(UsageText.exact(value))
                            .help(part.rawValue + " " + UsageText.exact(value, reasoning: part == .output ? counts.reasoning : nil))
                    }
                }.frame(maxHeight: min(proxy.size.height, side))
            }.frame(maxHeight: .infinity)
        }
    }

    private var partsBar: some View {
        GeometryReader { proxy in
            HStack(spacing: 0) {
                ForEach(Component.allCases, id: \.self) { part in
                    let width = proxy.size.width * CGFloat(part.value(counts)) / CGFloat(counts.total)
                    Rectangle().fill(part.color)
                        .frame(width: width)
                        .opacity(selection == nil || selection == part ? 1 : 0.3)
                        .onTapGesture { select(part) }
                }
            }.clipShape(Capsule())
        }.frame(height: 8).padding(.bottom, 7).accessibilityHidden(true)
    }

    private func ring(side: CGFloat) -> some View {
        let fraction = selection.map { Double($0.value(counts)) / Double(counts.total) } ?? counts.cacheRate
        let value = fraction?.formatted(.percent.precision(.fractionLength(0...1))) ?? "—"
        let caption = selection == nil ? "输入缓存率" : "占总用量"
        let color = selection?.color ?? Ink.branch
        let weight = side * 0.087
        return Button { selection = nil } label: {
            ZStack {
                Circle().strokeBorder(Ink.edge, lineWidth: weight)
                Circle().inset(by: weight / 2).trim(from: 0, to: CGFloat(fraction ?? 0))
                    .stroke(color, style: StrokeStyle(lineWidth: weight))
                    .rotationEffect(.degrees(-90))
                VStack(spacing: 3) {
                    Text(value).font(.system(size: min(32, side * 0.18), weight: .bold, design: .rounded))
                        .monospacedDigit().lineLimit(1).minimumScaleFactor(0.68)
                    Text(caption).font(.system(size: min(15, side * 0.114), weight: .medium)).foregroundStyle(Ink.muted)
                }.frame(width: side * 0.76)
            }.frame(width: side, height: side).contentShape(Circle())
        }.buttonStyle(.plain)
            .help(selection == nil ? "缓存输入占所有输入的比例" : "点按返回输入缓存率")
            .accessibilityLabel(caption).accessibilityValue(value)
    }

    private func select(_ part: Component) {
        selection = selection == part ? nil : part
    }
}
