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
            Rectangle().fill(Ink.edge).frame(width: 1, height: 15)
            resize("放大字号", direction: 1, points: 17)
        }.padding(.horizontal, 2).frame(height: 32).background(Ink.inset, in: RoundedRectangle(cornerRadius: 9))
    }

    private func resize(_ label: String, direction: Int, points: CGFloat) -> some View {
        let next = ReadingSize(rawValue: preferences.readingSize.rawValue + direction)
        return Button { if let next { preferences.readingSize = next } } label: {
            Text("A").font(.system(size: points, weight: .semibold))
                .frame(width: 30, height: 30).contentShape(Rectangle())
                .foregroundStyle(next == nil ? Ink.subtle.opacity(0.52) : Ink.main)
        }.buttonStyle(.plain).disabled(next == nil).accessibilityLabel(label)
            .help(label + " · 提交图与差异预览")
    }
}

struct HistoryView: View {
    let snapshot: GitSnapshot
    let git: GitClient
    let preferences: Preferences
    @Bindable var reader: HistoryReader

    var body: some View {
        GeometryReader { size in
            let side = size.size.width >= 962
            let panelWidth = min(420, max(354, size.size.width * 0.345))
            let listWidth = side && reader.selected != nil ? size.size.width - panelWidth - 1 : size.size.width
            let layout = side ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
            layout {
                VStack(spacing: 0) {
                    toolbar
                    Hairline()
                    graph(columns: HistoryColumns(width: listWidth, lanes: reader.rows.first?.batchWidth ?? 1,
                                                  size: preferences.readingSize))
                }
                if let commit = reader.selected {
                    Hairline(vertical: side)
                    CommitInspector(commit: commit, reader: reader, size: preferences.readingSize)
                        .id(commit.id)
                        .frame(width: side ? panelWidth : nil,
                               height: side ? nil : min(365, max(174, size.size.height * 0.43)))
                        .background(Ink.sidebar)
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
                HStack(spacing: 5) {
                    Text(reader.allLocal ? "全部本地分支" : "当前 HEAD")
                    Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold))
                }.font(.system(size: 13.5, weight: .medium)).foregroundStyle(Ink.main)
                    .frame(height: 32)
            }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help("选择图中包含的提交范围 · 刷新后更新分支")
            if reader.query.isEmpty {
                Text("\(reader.rows.count) 条").foregroundStyle(Ink.muted).font(.system(size: 13.5)).fixedSize()
            }
            Spacer(minLength: 0)
            ScopeSearch(placeholder: "搜索已载入的提交、分支或作者", query: $reader.query) { reader.step(1) }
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
        }.padding(.horizontal, 19).frame(height: 52)
    }

    private func graph(columns: HistoryColumns) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(reader.rows) { row in
                        let isSelected = reader.selected?.hash == row.id
                        CommitRow(row: row, size: preferences.readingSize, columns: columns, head: row.id == snapshot.head,
                                  selected: isSelected, matched: row.id == reader.cursor) {
                            reader.select(isSelected ? nil : row.commit)
                        }.id(row.id)
                    }
                    if let message = reader.error { ReadIssue(message: message).padding(.horizontal) }
                    if reader.fetching {
                        ProgressView().controlSize(.small).padding()
                    } else if !reader.finished {
                        Button(reader.error == nil ? "载入更早的提交" : "重试") { reader.page += 1 }
                            .buttonStyle(ScopeButtonStyle()).padding()
                    } else {
                        Text(reader.rows.isEmpty ? "尚无提交" : "已加载到最早的提交")
                            .font(.system(size: 13.5)).foregroundStyle(Ink.muted).padding(20)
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
        columns.separateRefs && (head || !commit.refs.isEmpty || commit.parents.count != 1)
    }

    private var title: some View {
        Text(subject).font(.system(size: size.title, weight: .medium))
            .foregroundStyle(Ink.main).lineLimit(1).truncationMode(.tail)
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading).help(subject)
    }

    @ViewBuilder private var headBadge: some View {
        if head {
            Text("HEAD").font(.system(size: size.meta - 1, weight: .semibold, design: .monospaced))
                .foregroundStyle(Ink.paper).padding(.horizontal, 7).frame(height: size.meta + 9)
                .background(Ink.main, in: RoundedRectangle(cornerRadius: 5)).fixedSize()
        }
    }

    @ViewBuilder private var references: some View {
        if let ref = commit.refs.first {
            ReferenceLabel(ref: ref, meta: size.meta)
                .frame(maxWidth: stacked ? nil : min(214, columns.available * 0.34), alignment: .trailing)
                .layoutPriority(stacked ? 0 : 1)
                .help(commit.refs.joined(separator: "\n"))
            if commit.refs.count > 1 {
                Text("+\(commit.refs.count - 1)")
                    .font(.system(size: size.meta, weight: .medium)).foregroundStyle(Ink.accent).fixedSize()
                    .help(commit.refs.joined(separator: "\n"))
            }
        }
    }

    @ViewBuilder private var relation: some View {
        if commit.parents.count > 1 {
            Label("合并", systemImage: "arrow.triangle.merge").foregroundStyle(Ink.violet)
                .fontWeight(.medium).fixedSize()
        } else if commit.parents.isEmpty {
            Text("根提交").foregroundStyle(Ink.violet).fixedSize()
        }
    }

    private var metadata: some View {
        HStack(spacing: 10) {
            Button { SystemAction.copy(commit.hash) } label: {
                Text(commit.shortHash).font(.system(size: size.meta, weight: .medium, design: .monospaced))
                    .foregroundStyle(Ink.muted)
            }.buttonStyle(.plain).fixedSize().help("复制完整哈希 · " + commit.hash)
            Text(commit.author.singleLine).lineLimit(1).help(commit.author)
            if !stacked { relation }
            Spacer(minLength: 0)
            Group {
                if columns.shortDate {
                    Text(commit.date, format: .dateTime.month(.twoDigits).day(.twoDigits).hour().minute())
                } else {
                    Text(commit.date, format: .dateTime.year().month().day().hour().minute())
                }
            }.monospacedDigit().lineLimit(1).fixedSize()
                .help(Text(commit.date, format: .dateTime.year().month().day().hour().minute().second()))
        }.font(.system(size: size.meta)).foregroundStyle(Ink.muted)
    }

    var body: some View {
        HStack(spacing: 12) {
            CommitGraphCell(row: row, isHead: head, expanded: selected, scale: size.title / 16, columns: columns)
            VStack(alignment: .leading, spacing: 5) {
                if stacked {
                    title
                    HStack(spacing: 7) {
                        headBadge
                        references
                        relation
                        Spacer(minLength: 0)
                    }.font(.system(size: size.meta))
                } else {
                    HStack(spacing: 8) {
                        title
                        references
                        headBadge
                    }
                }
                metadata
            }
            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .overlay(alignment: .bottom) { Hairline() }
            Image(systemName: selected ? "chevron.down" : "chevron.right")
                .foregroundStyle(selected ? Ink.accent : hovered ? Ink.main : Ink.subtle.opacity(0.65)).font(.system(size: 12, weight: .semibold))
                .frame(width: 12)
        }
        .padding(.horizontal, 17).frame(height: size.line + (stacked ? size.meta + 8 : 0))
        .background(color).contentShape(Rectangle()).onTapGesture(perform: open)
        .onHover { hovered = $0 }.accessibilityElement(children: .contain)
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
            .padding(.horizontal, 7).frame(height: meta + 9).background(color.opacity(0.1), in: RoundedRectangle(cornerRadius: 5))
            .help(ref)
    }
}

private struct CommitInspector: View {
    let commit: Commit
    @Bindable var reader: HistoryReader
    let size: ReadingSize

    @ViewBuilder private var authorAndDate: some View {
        Text(commit.author.singleLine).lineLimit(1).textSelection(.enabled).help(commit.author)
        Text(commit.date, format: .dateTime.year().month().day().hour().minute().second())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Text("提交详情").font(.system(size: 15, weight: .semibold))
                HashButton(commit: commit, pointSize: size.meta)
                Spacer(minLength: 0)
                IconButton("关闭提交详情", "xmark") { reader.select(nil) }.foregroundStyle(Ink.muted)
            }.padding(.horizontal, 17).frame(height: 52)
            Hairline()
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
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
                    if let details = reader.details {
                        if !details.body.isEmpty {
                            Text(details.body).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        }
                        if details.truncated {
                            Label("只显示了部分正文或文件，统计仅覆盖已显示的内容。", systemImage: "exclamationmark.circle")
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
                            }.padding(.top, 9)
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
                                }.frame(height: 37)
                            }
                        }
                    } else if let error = reader.detailError {
                        ReadIssue(message: error)
                    } else {
                        ProgressView("读取文件变更…").controlSize(.small)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 19).padding(.vertical, 12)
                    .font(.system(size: size.meta))
            }
        }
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

struct RelatedTreesView: View {
    let model: ScopeModel
    let snapshot: GitSnapshot
    let browser: BrowserState
    @State private var rows: [TreeListing] = []
    @State private var loading = true
    @State private var message: String?
    @State private var opening: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Text("\(rows.count) 个工作树").font(.system(size: 15, weight: .semibold))
                Spacer()
                if loading { ProgressView().controlSize(.small) }
            }.padding(.horizontal, 19).frame(height: 52)
            Hairline()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if let message { ReadIssue(message: message).padding() }
                    ForEach(rows, id: \.path) { row in entry(row) }
                    if !loading && rows.isEmpty && message == nil {
                        Text("没有工作树登记记录").foregroundStyle(Ink.muted).padding()
                    }
                }
            }
        }
        .task(id: snapshot.readAt) {
            do {
                let items = try await model.git.worktrees(snapshot.tree)
                try Task.checkCancellation()
                rows = items
                message = nil
            } catch is CancellationError { return }
            catch { message = error.localizedDescription }
            loading = false
        }
        .task(id: opening) {
            guard let path = opening else { return }
            do {
                let result = try await model.resolver.scan(path, options: model.library.options, force: true)
                try Task.checkCancellation()
                if let found = result.trees.first(where: {
                    $0.repositoryID == snapshot.tree.repositoryID && samePath($0.root, path)
                }), model.library.allows(found) {
                    if !model.groups.contains(where: { $0.id == found.repositoryID }) {
                        model.library.setProject(ProjectGroup(directory: found.root, trees: [found], nested: false))
                    }
                    model.syncRepositories()
                    browser.select(found, model: model)
                } else { message = result.warnings.first ?? "工作树已变化或不在允许范围内。" }
            } catch is CancellationError { return }
            catch { message = error.localizedDescription }
            opening = nil
        }
    }

    private func entry(_ row: TreeListing) -> some View {
        let current = samePath(row.path, snapshot.tree.root)
        let tone = row.prunable ? Ink.red : current ? Ink.accent : Ink.green
        return HStack(spacing: 14) {
            Image(systemName: row.prunable ? "exclamationmark.triangle" : row.locked ? "lock" : "arrow.triangle.branch")
                .font(.system(size: 19, weight: .semibold)).foregroundStyle(tone)
                .frame(width: 28, height: 32)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 9) {
                    Text(row.bare ? "裸仓库" : row.branch ?? "分离 HEAD")
                        .font(.system(size: 16, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                    if let hash = row.head {
                        Button(String(hash.prefix(8))) { SystemAction.copy(hash) }
                            .font(Ink.mono).buttonStyle(.plain).foregroundStyle(Ink.accent).help("复制完整哈希 · " + hash)
                    }
                    if row.locked { ScopeBadge(text: "已锁定", color: Ink.gold) }
                    if row.prunable { ScopeBadge(text: "路径已失效", color: Ink.red) }
                }
                Text(row.path.singleLine).lineLimit(1).truncationMode(.middle)
                    .font(.system(size: 14)).foregroundStyle(Ink.muted).help(row.path).textSelection(.enabled)
            }.frame(maxWidth: .infinity, alignment: .leading)
            if current {
                ScopeBadge(text: "正在浏览", symbol: "checkmark")
            } else if !row.prunable {
                if opening == row.path { ProgressView().controlSize(.small) }
                Button("查看") { opening = row.path }.disabled(opening != nil).buttonStyle(ScopeButtonStyle(compact: true))
            }
        }
        .padding(.horizontal, 19).frame(height: 87)
        .overlay(alignment: .bottom) { Hairline().padding(.leading, 75) }
        .contextMenu { Button("复制工作树路径") { SystemAction.copy(row.path) } }
    }

    private func samePath(_ lhs: String, _ rhs: String) -> Bool {
        WorkspaceScope.stablePath(lhs) == WorkspaceScope.stablePath(rhs)
    }
}
