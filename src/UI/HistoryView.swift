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
    var file: CommitFile?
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
        file = nil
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

struct HistoryView: View {
    @Environment(\.workspaceSpacing) private var spacing
    let snapshot: GitSnapshot
    let git: GitClient
    let preferences: Preferences
    let browser: BrowserState
    @Bindable var reader: HistoryReader

    var body: some View {
        Group {
            if let file = reader.file, let commit = reader.selected {
                DiffPane(git: git, snapshot: snapshot, target: .commit(commit, file),
                         browser: browser, preferences: preferences, filesShown: false) {
                    reader.file = nil
                }
            } else { history }
        }
        .task(id: [reader.revision, reader.page]) {
            // A selection from the expanded menu already has the graph up to that commit.
            if reader.rows.isEmpty || reader.page > 0 { await reader.load(snapshot, git: git) }
        }
        .onDisappear { reader.clear() }
    }

    private var history: some View {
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
                    graph(columns: columns)
                }
                if let commit = reader.selected {
                    Hairline(vertical: side)
                    CommitInspector(commit: commit, reader: reader, size: preferences.readingSize, side: side)
                        .id(commit.id)
                        .frame(width: side ? panelWidth : nil,
                               height: side ? nil : min(330, max(183, size.size.height * 0.40)))
                        .background(Ink.canvas)
                        .task(id: commit.hash) {
                            if reader.details == nil { await reader.inspect(snapshot.tree, git: git, commit: commit) }
                        }
                }
            }
        }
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
            if reader.query.isEmpty, !reader.rows.isEmpty {
                Text(reader.finished ? "\(reader.rows.count) 条提交" : "已载入 \(reader.rows.count) 条")
                    .monospacedDigit().font(.system(size: 14, weight: .medium))
                    .foregroundStyle(Ink.muted).fixedSize()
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
            ReadingMenu(preferences: preferences)
        }.padding(.horizontal, 20).frame(height: spacing.toolbarHeight).background(Ink.paper)
    }

    private func graph(columns: HistoryColumns) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(reader.rows) { row in
                        let isSelected = reader.selected?.hash == row.id
                        CommitRow(row: row, size: preferences.readingSize, columns: columns, head: row.id == snapshot.head,
                                  branch: snapshot.branch, selected: isSelected, matched: row.id == reader.cursor) {
                            reader.toggle(row.commit)
                        }.id(row.id)
                    }
                    if let message = reader.error { ReadIssue(message: message).padding(.horizontal) }
                    if reader.fetching {
                        ProgressView().controlSize(.small).padding()
                    } else if !reader.finished {
                        Button(reader.error == nil ? "载入更早的提交" : "重试") { reader.page += 1 }
                            .buttonStyle(.link).padding()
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
    let branch: String?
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
    private var metaSize: CGFloat { size.meta }
    private var minimumHeight: CGFloat { columns.usesColumns ? 48 * size.title / 16 : size.line - 4 }
    private var reference: String? {
        if head { return branch.map { "refs/heads/" + $0 } }
        return commit.refs.first { $0.hasPrefix("refs/heads/") } ?? commit.refs.first
    }
    @ViewBuilder private var labels: some View {
        if let ref = reference {
            ReferenceLabel(ref: ref, meta: size.meta + 0.5,
                           branchColor: CommitGraphCell.referenceColor(row.colorIndex, lane: row.column), current: head)
                .help((head ? "当前 HEAD\n" : "") + commit.refs.joined(separator: "\n"))
        } else if head {
            Label("HEAD", systemImage: "scope").fontWeight(.semibold).foregroundStyle(Ink.accent)
                .help("分离 HEAD")
        }
        let extra = commit.refs.filter { $0 != reference }.count
        if extra > 0 {
            Text("+\(extra)").fixedSize().foregroundStyle(Ink.muted)
                .help(commit.refs.joined(separator: "\n"))
        }
    }

    private var date: some View {
        Group {
            if columns.shortDate || Calendar.current.isDate(commit.date, equalTo: .now, toGranularity: .year) {
                Text(commit.date, format: .dateTime.month(.twoDigits).day(.twoDigits).hour().minute())
            } else {
                Text(commit.date, format: .dateTime.year().month(.twoDigits).day(.twoDigits).hour().minute())
            }
        }.monospacedDigit().lineLimit(1).minimumScaleFactor(0.9)
            .help(Text(commit.date, format: .dateTime.year().month().day().hour().minute().second()))
    }

    private var author: some View {
        Text(commit.author.singleLine).lineLimit(1).truncationMode(.tail).help(commit.author)
    }

    private var hash: some View {
        HashButton(commit: commit, pointSize: size.meta).frame(width: columns.hashWidth)
    }

    private var title: some View {
        Text(subject).font(.system(size: size.title + 1, weight: head || selected ? .semibold : .regular))
            .foregroundStyle(Ink.main).lineLimit(1).truncationMode(.tail)
            .help(subject)
    }

    /// Keep short titles and refs together. Move the ref below a long subject
    /// before truncating either one, without moving the metadata in other rows.
    @ViewBuilder private var summary: some View {
        if head || reference != nil {
            ViewThatFits(in: .horizontal) {
                if !columns.separateRefs {
                    HStack(spacing: 10) {
                        title
                        HStack(spacing: 5) { labels }
                    }.fixedSize()
                }
                VStack(alignment: .leading, spacing: 4) {
                    title
                    HStack(spacing: 5) { labels }
                }
            }
        } else { title }
    }

    @ViewBuilder private var content: some View {
        if columns.usesColumns {
            HStack(spacing: 10) {
                summary.frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                author.frame(width: columns.authorWidth, alignment: .leading)
                hash
                date.frame(width: columns.timeWidth, alignment: .trailing)
            }
        } else {
            VStack(alignment: .leading, spacing: 4) {
                summary
                HStack(spacing: 11) {
                    hash
                    author
                    Spacer(minLength: 0)
                    date.fixedSize()
                }
            }
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            CommitGraphCell(row: row, isHead: head, expanded: selected, scale: size.title / 16, columns: columns)
            content
                .padding(.vertical, 9 * size.title / 16)
                .frame(minWidth: 0, maxWidth: .infinity, minHeight: minimumHeight, alignment: .leading)
            Image(systemName: selected ? "chevron.down" : "chevron.right")
                .foregroundStyle(selected ? Ink.accent : Ink.subtle)
                .font(.system(size: 11, weight: .semibold)).frame(width: 12)
                .opacity(selected || hovered ? 1 : 0)
        }
        .font(.system(size: metaSize)).foregroundStyle(Ink.muted)
        .padding(.horizontal, 17)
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
    let branchColor: Color
    var current = false
    private var tag: Bool { ref.hasPrefix("refs/tags/") }
    private var remote: Bool { ref.hasPrefix("refs/remotes/") }
    var body: some View {
        let name = ref.split(separator: "/", maxSplits: 2).last.map(String.init) ?? ref
        let color = tag ? Ink.gold : remote ? Ink.violet : branchColor
        HStack(spacing: 5) {
            Image(systemName: current ? "scope" : tag ? "tag.fill" : remote ? "cloud" : "arrow.triangle.branch")
            Text(current ? "HEAD → " + name : name).lineLimit(1).truncationMode(.middle)
        }.font(.system(size: meta, weight: .medium)).foregroundStyle(color)
            .frame(height: meta + 7)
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
                let ink = reader.rows.first(where: { $0.id == commit.hash }).map {
                    CommitGraphCell.referenceColor($0.colorIndex, lane: $0.column)
                } ?? Ink.accent
                ScrollView(.horizontal) {
                    HStack(spacing: 7) {
                        ForEach(commit.refs, id: \.self) { ref in
                            ReferenceLabel(ref: ref, meta: size.meta, branchColor: ink).fixedSize()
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
                let maximum = details.files.reduce(CGFloat(1)) {
                    max($0, CGFloat($1.additions ?? 0) + CGFloat($1.deletions ?? 0))
                }
                LazyVStack(spacing: 0) {
                    ForEach(details.files.indices, id: \.self) { index in
                        let file = details.files[index]
                        let path = file.displayPath
                        Button { reader.file = file } label: {
                            HStack(spacing: 9) {
                                Image(systemName: "doc.text").foregroundStyle(Ink.muted)
                                Text(path).lineLimit(1).truncationMode(.middle)
                                Spacer(minLength: 0)
                                if let added = file.additions, let removed = file.deletions {
                                    if details.files.count > 1 || details.truncated {
                                        let label = "新增 \(added) 行，删除 \(removed) 行"
                                        HStack(spacing: 0) {
                                            Rectangle().fill(Ink.branch).frame(width: 68 * CGFloat(added) / maximum)
                                            Rectangle().fill(Ink.red).frame(width: 68 * CGFloat(removed) / maximum)
                                        }.frame(width: 68, height: 6, alignment: .leading)
                                            .accessibilityElement().accessibilityLabel(label).help(label)
                                    }
                                } else {
                                    Text("二进制").foregroundStyle(Ink.muted)
                                }
                                Image(systemName: "chevron.right").foregroundStyle(Ink.subtle)
                            }.frame(height: 36).contentShape(Rectangle())
                        }.buttonStyle(HoverRowStyle()).help("查看差异 · " + path)
                            .contextMenu { Button("复制文件路径") { SystemAction.copy(file.path) } }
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
        LineDelta(added: sums.added, removed: sums.removed, size: meta)
    }
}
