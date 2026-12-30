import SwiftUI

/// Owns one loaded prefix of the inspected HEAD. Search keeps non-matching
/// rows in place so that a line can never appear to connect unrelated commits.
@MainActor @Observable
final class HistoryReader {
    var rows: [CommitGraphRow]
    var query = "" {
        didSet { if query != oldValue { find() } }
    }
    private(set) var matches: [String] = []
    private(set) var position = 0
    var cursor: String? { matches.indices.contains(position) ? matches[position] : nil }
    var selected: Commit?
    var details: CommitDetails?
    var detailError: String?
    var page = 0
    private(set) var allLocal = false
    private var tips: [String]?
    private(set) var revision = 0

    func refresh(allLocal: Bool) {
        clear()
        self.allLocal = allLocal
        revision &+= 1
    }
    var fetching = false
    var finished = false
    var error: String?
    private let pageSize = 60

    init(rows: [CommitGraphRow] = []) {
        self.rows = rows
        finished = rows.last?.continuesBeyondPage == false
    }

    func find() {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        position = 0
        matches = term.isEmpty ? [] : rows.compactMap { row in
            let item = row.commit
            return item.subject.localizedCaseInsensitiveContains(term) ||
                item.hash.localizedCaseInsensitiveContains(term) ||
                item.author.localizedCaseInsensitiveContains(term) ||
                item.refs.contains(where: { $0.localizedCaseInsensitiveContains(term) }) ? item.hash : nil
        }
    }

    func step(_ offset: Int) {
        guard !matches.isEmpty else { return }
        position = (position + offset + matches.count) % matches.count
    }

    func toggle(_ commit: Commit) {
        select(selected?.hash == commit.hash ? nil : commit)
    }

    func select(_ commit: Commit?) {
        guard commit != selected else { return }
        details = nil
        detailError = nil
        selected = commit
    }

    func load(_ snapshot: GitSnapshot, git: GitClient) async {
        fetching = true
        error = nil
        do {
            let start = rows.count
            if tips == nil {
                let roots: [String]
                if allLocal { roots = try await git.localHistoryTips(snapshot.tree, including: snapshot.head) }
                else { roots = snapshot.head.map { [$0] } ?? [] }
                try Task.checkCancellation()
                tips = roots
            }
            let chunk = try await git.history(snapshot.tree, tips: tips ?? [], skip: start, limit: pageSize)
            try Task.checkCancellation()
            let items = rows.map(\.commit) + chunk
            let layout = await Task.detached(priority: .userInitiated) { CommitGraph.rows(for: items) }.value
            try Task.checkCancellation()
            rows = layout
            finished = chunk.count < pageSize
            if !query.isEmpty { find() }
        } catch is CancellationError { return }
        catch { self.error = error.localizedDescription }
        fetching = false
    }

    func inspect(_ tree: Worktree, git: GitClient, commit: Commit) async {
        do {
            let value = try await git.commitDetails(tree, commit: commit)
            try Task.checkCancellation()
            if selected == commit { details = value }
        } catch is CancellationError { return }
        catch { if selected == commit { detailError = error.localizedDescription } }
    }

    func clear() {
        select(nil)
        query = ""
        page = 0
        rows = []
        tips = nil
        finished = false
        fetching = false
        error = nil
    }
}

struct ReadingSizeControl: View {
    let preferences: Preferences

    var body: some View {
        HStack(spacing: 1) {
            resize("缩小字号", direction: -1, points: 12)
            Hairline(vertical: true).frame(height: 14)
            resize("放大字号", direction: 1, points: 17)
        }.frame(height: 28)
    }

    private func resize(_ label: String, direction: Int, points: CGFloat) -> some View {
        let next = ReadingSize(rawValue: preferences.readingSize.rawValue + direction)
        return Button { if let next { preferences.readingSize = next } } label: {
            Text("A").font(.system(size: points, weight: .semibold))
                .frame(width: 26, height: 28).contentShape(Rectangle())
                .foregroundStyle(next == nil ? Ink.subtle.opacity(0.52) : Ink.main)
        }.buttonStyle(.plain).disabled(next == nil).accessibilityLabel(label)
            .help(label + " · 工作树、提交图与差异预览")
    }
}

struct HistoryView: View {
    @Environment(\.workspaceSpacing) private var spacing
    let snapshot: GitSnapshot
    let git: GitClient
    let preferences: Preferences
    @Bindable var reader: HistoryReader

    var body: some View {
        GeometryReader { size in
            let panelWidth = min(420, max(354, size.size.width * 0.30))
            let side = HistoryColumns(width: size.size.width - panelWidth - 1,
                                      lanes: reader.rows.first?.batchWidth ?? 1,
                                      size: preferences.readingSize).usesColumns
            let listWidth = side && reader.selected != nil ? size.size.width - panelWidth - 1 : size.size.width
            let layout = side ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
            layout {
                VStack(spacing: 0) {
                    toolbar
                    Hairline()
                    let columns = HistoryColumns(width: listWidth, lanes: reader.rows.first?.batchWidth ?? 1,
                                                 size: preferences.readingSize)
                    if columns.usesColumns && !reader.rows.isEmpty { header(columns) }
                    graph(columns: columns)
                }
                if let commit = reader.selected {
                    Hairline(vertical: side)
                    CommitInspector(commit: commit, reader: reader, size: preferences.readingSize, side: side)
                        .id(commit.id)
                        .frame(width: side ? panelWidth : nil,
                               height: side ? nil : min(330, max(183, size.size.height * 0.40)))
                        .background(Ink.canvas)
                        .task(id: commit.hash) { await reader.inspect(snapshot.tree, git: git, commit: commit) }
                }
            }
        }
        .task(id: [reader.revision, reader.page]) {
            // A selection from the expanded menu already has the graph up to that commit.
            if reader.rows.isEmpty || reader.page > 0 { await reader.load(snapshot, git: git) }
        }
        .onDisappear { reader.clear() }
    }

    private var toolbar: some View {
        HStack(spacing: 13) {
            Menu {
                Button("当前 HEAD") { reader.refresh(allLocal: false) }
                Button("全部本地分支") { reader.refresh(allLocal: true) }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: reader.allLocal ? "arrow.triangle.branch" : "point.topleft.down.to.point.bottomright.curvepath")
                        .foregroundStyle(Ink.accent)
                    Text(reader.allLocal ? "全部本地分支" : "当前 HEAD")
                    Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold))
                }.font(.system(size: 17, weight: .bold)).foregroundStyle(Ink.main)
                    .frame(height: 35).contentShape(Rectangle())
            }.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                .help("选择图中包含的提交范围 · 刷新后更新分支")
            if reader.query.isEmpty {
                Text("\(reader.rows.count)").font(.system(size: 15, weight: .bold, design: .rounded))
                    .foregroundStyle(Ink.accent).padding(.horizontal, 9).frame(height: 25)
                    .background(Ink.selected, in: Capsule()).fixedSize()
                    .help("已载入的提交数").accessibilityLabel("已载入 \(reader.rows.count) 条提交")
            }
            Spacer(minLength: 0)
            ScopeSearch(placeholder: "搜索提交、分支或作者", query: $reader.query, prominent: true) { reader.step(1) }
                .frame(maxWidth: 296)
            if !reader.query.isEmpty {
                Text(reader.matches.isEmpty ? "无匹配" : "\(reader.position + 1)/\(reader.matches.count)")
                    .font(.system(size: 13).monospacedDigit()).foregroundStyle(Ink.muted).fixedSize()
                HStack(spacing: 0) {
                    IconButton("上一个匹配", "chevron.up") { reader.step(-1) }
                    IconButton("下一个匹配", "chevron.down") { reader.step(1) }
                }.disabled(reader.matches.count < 2)
            }
            ReadingSizeControl(preferences: preferences)
                .padding(.horizontal, 3).frame(height: 35).workspaceSurface(radius: 9)
        }.padding(.horizontal, 17).frame(height: spacing.toolbarHeight).background(Ink.canvas)
    }

    private func header(_ columns: HistoryColumns) -> some View {
        HStack(spacing: 12) {
            Color.clear.frame(width: columns.graphWidth)
            HStack(spacing: 10) {
                Text("提交").frame(maxWidth: .infinity, alignment: .leading)
                Text("作者").frame(width: columns.authorWidth, alignment: .leading)
                Text("哈希").frame(width: columns.hashWidth, alignment: .leading)
                Text("提交时间").frame(width: columns.timeWidth, alignment: .trailing)
            }
            Color.clear.frame(width: 12)
        }.font(.system(size: 13, weight: .semibold)).foregroundStyle(Ink.muted)
            .frame(height: 32).padding(.horizontal, 17).background(Ink.paper)
            .overlay(alignment: .bottom) { Hairline() }
    }

    private func graph(columns: HistoryColumns) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(reader.rows) { row in
                        let isSelected = reader.selected?.hash == row.id
                        CommitRow(row: row, size: preferences.readingSize, columns: columns, head: row.id == snapshot.head,
                                  selected: isSelected, matched: row.id == reader.cursor) {
                            reader.toggle(row.commit)
                        }.id(row.id)
                    }
                    if let message = reader.error { ReadIssue(message: message).padding(.horizontal) }
                    if reader.fetching {
                        ProgressView().controlSize(.small).padding()
                    } else if !reader.finished {
                        Button(reader.error == nil ? "载入更早的提交" : "重试") { reader.page += 1 }
                            .buttonStyle(ScopeButtonStyle()).padding()
                    } else if reader.rows.isEmpty {
                        Text("尚无提交").font(.system(size: 13.5)).foregroundStyle(Ink.muted).padding(20)
                    }
                }
            }
            .onChange(of: reader.cursor) { _, hash in if let hash { proxy.scrollTo(hash, anchor: .center) } }
            .onChange(of: reader.selected?.hash, initial: true) { _, hash in
                if let hash { proxy.scrollTo(hash, anchor: .center) }
            }
        }
    }
}

private struct CommitRow: View {
    let row: CommitGraphRow
    let size: ReadingSize
    let columns: HistoryColumns
    let head: Bool
    let selected: Bool
    let matched: Bool
    let open: () -> Void
    @State private var hovered = false

    private var commit: Commit { row.commit }
    private var subject: String { commit.subject.isEmpty ? "（无提交标题）" : commit.subject.singleLine }
    private var color: Color {
        if matched { return Ink.gold.opacity(0.13) }
        if selected { return Ink.selected }
        return hovered ? Ink.inset : .clear
    }
    private var stacked: Bool {
        columns.separateRefs && (head || !commit.refs.isEmpty)
    }
    private var metaSize: CGFloat { size.meta }
    private var rowHeight: CGFloat {
        if columns.usesColumns { return 44 * size.title / 16 }
        return size.line - 4 + (stacked ? size.meta + 8 : 0)
    }

    private var title: some View {
        Text(subject).font(.system(size: size.title, weight: head || selected ? .semibold : .regular))
            .foregroundStyle(Ink.main).lineLimit(1).truncationMode(.tail)
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading).help(subject)
    }

    @ViewBuilder private var headBadge: some View {
        if head {
            Text("HEAD").font(.system(size: size.meta - 2.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(Ink.paper).padding(.horizontal, 5).frame(height: size.meta + 6)
                .background(Ink.main, in: RoundedRectangle(cornerRadius: 5)).fixedSize()
        }
    }

    @ViewBuilder private var references: some View {
        if let ref = commit.refs.first {
            ReferenceLabel(ref: ref, meta: metaSize)
                .frame(maxWidth: stacked ? nil : min(204, columns.available * (columns.usesColumns ? 0.21 : 0.34)),
                       alignment: .leading)
                .fixedSize(horizontal: !stacked, vertical: false)
                .layoutPriority(1)
                .help(commit.refs.joined(separator: "\n"))
            if commit.refs.count > 1 {
                Text("+\(commit.refs.count - 1)")
                    .font(.system(size: size.meta, weight: .medium)).foregroundStyle(Ink.accent).fixedSize()
                    .help(commit.refs.joined(separator: "\n"))
            }
        }
    }

    private var hash: some View {
        Button { SystemAction.copy(commit.hash) } label: {
            Text(commit.shortHash).font(.system(size: metaSize, weight: .medium, design: .monospaced))
                .foregroundStyle(Ink.muted)
        }.buttonStyle(.plain).fixedSize().help("复制完整哈希 · " + commit.hash)
            .accessibilityLabel("复制提交哈希 " + commit.shortHash)
    }

    private var date: some View {
        Group {
            if columns.shortDate {
                Text(commit.date, format: .dateTime.month(.twoDigits).day(.twoDigits).hour().minute())
            } else {
                Text(commit.date, format: .dateTime.year().month(.twoDigits).day(.twoDigits).hour().minute())
            }
        }.monospacedDigit().lineLimit(1).minimumScaleFactor(0.85)
            .help(Text(commit.date, format: .dateTime.year().month().day().hour().minute().second()))
    }

    private var author: some View {
        Text(commit.author.singleLine).lineLimit(1).truncationMode(.tail).help(commit.author)
    }

    @ViewBuilder private var labels: some View {
        headBadge
        references
    }

    private var compact: some View {
        VStack(alignment: .leading, spacing: 4) {
            if stacked {
                title
                HStack(spacing: 6) { labels }
            } else {
                HStack(spacing: 6) {
                    title
                    labels
                }
            }
            HStack(spacing: 10) {
                hash
                author
                Spacer(minLength: 0)
                date.fixedSize()
            }
        }
    }

    private var aligned: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                labels
                title
            }.frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            author.frame(width: columns.authorWidth, alignment: .leading)
            hash.frame(width: columns.hashWidth, alignment: .leading)
            date.frame(width: columns.timeWidth, alignment: .trailing)
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            CommitGraphCell(row: row, isHead: head, expanded: selected, scale: size.title / 16, columns: columns)
            Group {
                if columns.usesColumns { aligned } else { compact }
            }.font(.system(size: metaSize)).foregroundStyle(Ink.muted)
                .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            Image(systemName: selected ? "chevron.down" : "chevron.right")
                .foregroundStyle(selected ? Ink.accent : hovered ? Ink.main : Ink.subtle)
                .font(.system(size: 10, weight: .semibold)).frame(width: 12)
                .opacity(selected || hovered || !columns.usesColumns ? 1 : 0.45)
        }
        .padding(.horizontal, 17).frame(height: rowHeight)
        .background(color).contentShape(Rectangle()).onTapGesture(perform: open)
        .onHover { hovered = $0 }
        .focusable()
        .onKeyPress(.return) { open(); return .handled }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityAction(named: selected ? "收起详情" : "查看提交详情", open)
        .contextMenu {
            Button(selected ? "收起详情" : "查看提交详情", action: open)
            Button("复制提交哈希") { SystemAction.copy(commit.hash) }
            Button("复制提交摘要") { SystemAction.copy(commit.subject) }
        }
    }
}

private struct ReferenceLabel: View {
    let ref: String
    let meta: CGFloat
    private var tag: Bool { ref.hasPrefix("refs/tags/") }
    private var remote: Bool { ref.hasPrefix("refs/remotes/") }
    var body: some View {
        let name = ref.split(separator: "/", maxSplits: 2).last.map(String.init) ?? ref
        let color = tag ? Ink.gold : remote ? Ink.violet : Ink.green
        HStack(spacing: 5) {
            Image(systemName: tag ? "tag.fill" : remote ? "cloud" : "arrow.triangle.branch")
            Text(name).lineLimit(1).truncationMode(.middle)
        }.font(.system(size: meta, weight: .medium)).foregroundStyle(color)
            .padding(.horizontal, 6).frame(height: meta + 7).background(color.opacity(0.1), in: RoundedRectangle(cornerRadius: 4))
            .help(ref)
    }
}

private struct CommitInspector: View {
    @Environment(\.workspaceSpacing) private var spacing
    let commit: Commit
    @Bindable var reader: HistoryReader
    let size: ReadingSize
    let side: Bool

    @ViewBuilder private var authorAndDate: some View {
        Text(commit.author.singleLine).lineLimit(1).textSelection(.enabled).help(commit.author)
        Text(commit.date, format: .dateTime.year().month().day().hour().minute().second())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Label(commit.parents.count > 1 ? "合并提交" : commit.parents.isEmpty ? "根提交" : "提交",
                      systemImage: commit.parents.count > 1 ? "arrow.triangle.merge" : "point.topleft.down.to.point.bottomright.curvepath")
                    .font(.system(size: 13, weight: .medium)).foregroundStyle(Ink.muted)
                HashButton(commit: commit, pointSize: size.meta)
                Spacer(minLength: 0)
                IconButton("关闭提交详情", "xmark") { reader.select(nil) }.foregroundStyle(Ink.muted)
            }.padding(.horizontal, 15).frame(height: side ? spacing.toolbarHeight : 34)
            Hairline()
            if side {
                ScrollView {
                    metadata
                    Hairline()
                    files.padding(.horizontal, 16).padding(.vertical, 10)
                }
            } else {
                HStack(spacing: 0) {
                    ScrollView { metadata }
                    Hairline(vertical: true)
                    ScrollView { files.padding(.horizontal, 16).padding(.vertical, 10) }
                }
            }
        }.font(.system(size: size.meta))
    }

    private var metadata: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(commit.subject.isEmpty ? "（无提交标题）" : commit.subject)
                .font(.system(size: size.title, weight: .medium)).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { authorAndDate }.fixedSize()
                VStack(alignment: .leading, spacing: 4) { authorAndDate }
            }.foregroundStyle(Ink.muted)
            if !commit.refs.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 7) {
                        ForEach(commit.refs, id: \.self) { ref in
                            ReferenceLabel(ref: ref, meta: size.meta).fixedSize()
                        }
                    }
                }
            }
            if !commit.parents.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 10) {
                        Text("父提交").foregroundStyle(Ink.muted)
                        ForEach(commit.parents.indices, id: \.self) { index in
                            let parent = commit.parents[index]
                            Button { SystemAction.copy(parent) } label: {
                                Text(String(parent.prefix(8)))
                                    .font(.system(size: size.meta, weight: .medium, design: .monospaced))
                            }.buttonStyle(.plain).foregroundStyle(Ink.accent).help("复制父提交哈希 · " + parent)
                        }
                    }
                }
            }
            if let details = reader.details, !details.body.isEmpty {
                Text(details.body).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.vertical, 11)
    }

    private var files: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let details = reader.details {
                if details.truncated {
                    Label("仅统计已载入的文件。", systemImage: "exclamationmark.circle")
                        .foregroundStyle(Ink.gold)
                } else if details.files.isEmpty { Text("此提交没有文件变更").foregroundStyle(Ink.muted) }
                if !details.files.isEmpty {
                    HStack(spacing: 8) {
                        Text("\(details.files.count) 个文件").fontWeight(.semibold)
                        if commit.parents.count > 1 {
                            Text("对比首个父提交").font(Ink.caption).foregroundStyle(Ink.muted)
                        }
                        Spacer(minLength: 0)
                        if !details.truncated, details.files.contains(where: { $0.additions != nil }) {
                            ChangeTotals(files: details.files, meta: size.meta)
                        }
                    }.frame(minHeight: 21)
                }
                LazyVStack(spacing: 0) {
                    ForEach(details.files.indices, id: \.self) { index in
                        let file = details.files[index]
                        let path = (file.originalPath.map { $0.singleLine + " → " } ?? "") + file.path.singleLine
                        Hairline()
                        HStack(spacing: 9) {
                            Image(systemName: "doc.text").foregroundStyle(Ink.muted)
                            Text(path).lineLimit(1).truncationMode(.middle).help(path).textSelection(.enabled)
                            Spacer(minLength: 0)
                            if let added = file.additions, let removed = file.deletions {
                                LineCounts(added: added, removed: removed, meta: size.meta)
                            } else {
                                Text("二进制").foregroundStyle(Ink.muted)
                            }
                        }.frame(height: 30)
                    }
                }
            } else if let error = reader.detailError {
                ReadIssue(message: error)
            } else {
                ProgressView("读取文件变更…").controlSize(.small)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct ChangeTotals: View {
    let files: [CommitFile]
    let meta: CGFloat
    var body: some View {
        let sums = files.reduce(into: (added: 0, removed: 0)) { result, file in
            result.added += file.additions ?? 0
            result.removed += file.deletions ?? 0
        }
        LineCounts(added: sums.added, removed: sums.removed, meta: meta)
    }
}

struct LineCounts: View {
    let added: Int
    let removed: Int
    var meta: CGFloat = 13.5
    var body: some View {
        HStack(spacing: 8) {
            Text("+\(added)").foregroundStyle(Ink.green)
            Text("−\(removed)").foregroundStyle(Ink.red)
        }.font(.system(size: meta, weight: .semibold, design: .monospaced)).fixedSize()
            .accessibilityElement(children: .ignore).accessibilityLabel("新增 \(added) 行，删除 \(removed) 行")
    }
}
