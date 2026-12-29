import SwiftUI

extension FileChange {
    // A partially staged file initially opens the working-tree diff.
    var status: (label: String, symbol: String, color: Color) {
        if conflict { return ("合并冲突", "exclamationmark.triangle.fill", Ink.red) }
        if alsoUntracked { return ("已暂存删除 · 新文件未跟踪", "arrow.left.arrow.right.square", Ink.muted) }
        if untracked { return ("未跟踪", "questionmark.square", Ink.green) }
        switch unstaged ? working : index {
        case "A": return ("新增", "plus.square", Ink.green)
        case "C": return ("复制", "plus.square.on.square", Ink.green)
        case "D": return ("删除", "minus.square", Ink.red)
        case "R": return ("重命名", "arrow.right.square", Ink.violet)
        case "T": return ("类型变更", "pencil", Ink.gold)
        default: return ("修改", "pencil", Ink.gold)
        }
    }

    var description: String {
        if conflict || untracked { return status.label }
        if staged && unstaged { return "部分暂存" }
        return (staged ? "已暂存" : "未暂存") + " · " + status.label
    }

    var displayPath: String {
        guard let originalPath else { return path.singleLine }
        return String(decoding: originalPath, as: UTF8.self).singleLine + " → " + path.singleLine
    }
}

private struct FileQuery: Hashable {
    let date: Date
    let term: String

    func matching(_ files: [FileChange]) async throws -> [FileChange] {
        var result: [FileChange] = []
        for (index, file) in files.enumerated() {
            if index.isMultiple(of: 128) { try Task.checkCancellation() }
            if file.displayPath.localizedCaseInsensitiveContains(term) { result.append(file) }
        }
        return result
    }
}

struct FileChangesView: View {
    let snapshot: GitSnapshot
    @Bindable var browser: BrowserState
    let git: GitClient
    let preferences: Preferences
    @State private var filtered: [FileChange] = []
    @State private var completed: FileQuery?

    private var editedPaths: Set<Data> {
        let target = ActivityTarget(tree: snapshot.tree, branch: ActivityBranch(snapshot.branch))
        return Set(browser.board.activity.matches(target).flatMap { $0.link.files.map(\.id) })
    }

    private var query: FileQuery { FileQuery(date: snapshot.readAt, term: browser.fileQuery) }
    private var items: [FileChange] {
        if query.term.isEmpty { return snapshot.files }
        return completed == query ? filtered : []
    }

    private var selected: FileChange? {
        if let id = browser.selectedFile, let value = items.first(where: { $0.rawPath == id }) { return value }
        return items.first
    }

    var body: some View {
        Group {
            if snapshot.tree.isBare || snapshot.files.isEmpty {
                clean
            } else {
                GeometryReader { proxy in
                    if proxy.size.width < 628 {
                        if browser.compactDetail {
                            VStack(alignment: .leading, spacing: 0) {
                                Button { browser.compactDetail = false } label: {
                                    Label("文件列表", systemImage: "chevron.left")
                                }.buttonStyle(.link).padding(.horizontal, 15).frame(height: 36)
                                Hairline()
                                diff
                            }
                        } else { files(compact: true) }
                    } else {
                        HStack(spacing: 0) {
                            files(compact: false)
                                .frame(width: min(300, max(228, proxy.size.width * 0.265)))
                                .background(Ink.canvas)
                            Hairline(vertical: true)
                            diff.frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }
                }
            }
        }
        .task(id: query) {
            let key = query
            guard !key.term.isEmpty else { filtered = []; completed = nil; return }
            do {
                if snapshot.files.count > 200 { try await Task.sleep(for: .milliseconds(85)) }
                let results = try await key.matching(snapshot.files)
                try Task.checkCancellation()
                filtered = results
                completed = key
            } catch { return } // Cancellation on every superseded query.
        }
    }

    private var clean: some View {
        VStack(spacing: 13) {
            Spacer(minLength: 0)
            Image(systemName: snapshot.tree.isBare ? "archivebox.fill" : "checkmark.circle.fill")
                .font(.system(size: 38, weight: .medium)).foregroundStyle(Ink.green)
            Text(snapshot.headline).font(.system(size: 22, weight: .bold))
            if let commit = snapshot.commits.first {
                Text(commit.subject.singleLine).font(.system(size: 16, weight: .medium)).lineLimit(2)
                    .multilineTextAlignment(.center).help(commit.subject)
                HStack(spacing: 11) {
                    HashButton(commit: commit)
                    Text(commit.author.singleLine).lineLimit(1)
                    Text(commit.date, format: .dateTime.year().month().day().hour().minute())
                }.font(.system(size: 13.5)).foregroundStyle(Ink.muted)
                Button { browser.page = .history } label: {
                    Label("查看提交图", systemImage: "arrow.triangle.branch")
                }.buttonStyle(ScopeButtonStyle(kind: .primary)).padding(.top, 9)
            } else { Text("尚无提交").foregroundStyle(Ink.muted) }
            Spacer(minLength: 0)
        }.padding(20).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func files(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                ScopeSearch(placeholder: "筛选文件", query: $browser.fileQuery)
                if !query.term.isEmpty || items.count > 999 {
                    Text("\(items.count)").font(Ink.caption).monospacedDigit()
                        .foregroundStyle(Ink.muted).fixedSize().help("当前列表的改动文件数")
                }
            }.padding(.horizontal, 13).frame(height: 52)
            if items.isEmpty {
                if completed == query {
                    Text("没有匹配的文件").font(.system(size: 14)).foregroundStyle(Ink.muted)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else { ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity) }
            } else {
                ChangeTable(files: items, date: snapshot.readAt, term: query.term,
                            selection: browser.selectedFile, edited: editedPaths, compact: compact) { change in
                    browser.selectedFile = change.id
                    browser.compactDetail = compact
                }.padding(.bottom, 6)
            }
        }
    }

    @ViewBuilder private var diff: some View {
        if let selected {
            GeometryReader { proxy in
                DiffPane(git: git, snapshot: snapshot, change: selected, browser: browser,
                         preferences: preferences, wide: proxy.size.width >= 590)
                    .id(selected.id)
            }
        } else {
            Label("选择文件查看差异", systemImage: "doc.text.magnifyingglass")
                .font(.system(size: 15)).foregroundStyle(Ink.muted)
        }
    }
}

private struct DiffRequest: Hashable {
    let tree: Worktree
    let readAt: Date
    let path: Data
    let staged: Bool
}

/// Page very large patches before handing them to TextKit. Never split a UTF-8 scalar.
struct PatchPages: Equatable, Sendable {
    let pages: [String]
    let truncated: Bool
    let layout: PatchLayout

    init(_ text: String, truncated: Bool, size: Int = 32 * 1024) {
        layout = PatchLayout(text, truncated: truncated)
        let data = Array(text.utf8)
        var result: [String] = []
        var offset = 0
        while offset < data.count {
            var end = min(offset + max(8, size), data.count)
            if end < data.count {
                let tail = data[(offset + (end - offset) / 2)..<end]
                if let lf = tail.lastIndex(of: 10) { end = lf + 1 }
                while data[end] & 0xc0 == 0x80 { end -= 1 }
            }
            result.append(String(decoding: data[offset..<end], as: UTF8.self))
            offset = end
        }
        pages = result
        self.truncated = truncated
    }

    static func load(git: GitClient, snapshot: GitSnapshot, change: FileChange, staged: Bool) async throws -> Result {
        let diff = try await git.diff(snapshot.tree, file: change, staged: staged)
        try Task.checkCancellation()
        switch diff {
        case .notice(let message): return .notice(message)
        case .text(let text, let truncated):
            return .patch(PatchPages(text, truncated: truncated))
        }
    }

    enum Result: Sendable {
        case notice(String), patch(PatchPages)
    }
}

private struct DiffPane: View {
    let git: GitClient
    let snapshot: GitSnapshot
    let change: FileChange
    @Bindable var browser: BrowserState
    let preferences: Preferences
    let wide: Bool
    @State private var content: PatchPages.Result?
    @State private var currentPage = 0
    @State private var copied = false

    private var partial: Bool { change.staged && (change.unstaged || change.alsoUntracked) }
    private var staged: Bool { partial ? browser.cachedPatch : change.staged }
    private var request: DiffRequest {
        DiffRequest(tree: snapshot.tree, readAt: snapshot.readAt, path: change.id, staged: staged)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 9) {
                Text(change.displayPath).font(.system(size: 14, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                    .textSelection(.enabled).help(change.displayPath)
                Spacer(minLength: 0)
                if partial {
                    HStack(spacing: 2) {
                        ScopeChoice(label: change.alsoUntracked ? "未跟踪" : "未暂存", selected: !staged) {
                            browser.cachedPatch = false
                        }
                        ScopeChoice(label: "已暂存", selected: staged) { browser.cachedPatch = true }
                    }.padding(3).frame(width: 137).background(Ink.inset, in: RoundedRectangle(cornerRadius: 10))
                } else if !wide {
                    ScopeBadge(text: change.description, color: change.status.color)
                }
                if wide, case .patch(let patch) = content {
                    Hairline(vertical: true).frame(height: 19).padding(.horizontal, 3)
                    controls(patch, expanded: false)
                }
            }.padding(.horizontal, 16).frame(height: 52)
            Hairline()
            sessionHistory
            switch content {
            case nil:
                ProgressView("正在读取差异…").controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            case .notice(let message):
                VStack(spacing: 14) {
                    Image(systemName: "doc.text.magnifyingglass").font(.system(size: 34)).foregroundStyle(Ink.accent)
                    Text(message).font(.system(size: 14)).foregroundStyle(Ink.muted).multilineTextAlignment(.center)
                }.padding().frame(maxWidth: .infinity, maxHeight: .infinity)
            case .patch(let patch):
                preview(patch)
            }
        }
        .onChange(of: browser.rawPatch) { _, _ in currentPage = 0 }
        .task(id: request) {
            content = nil
            currentPage = 0
            do {
                let next = try await PatchPages.load(git: git, snapshot: snapshot, change: change, staged: request.staged)
                try Task.checkCancellation()
                content = next
            } catch is CancellationError { return }
            catch { content = .notice(error.localizedDescription) }
        }
        .task(id: copied) {
            if copied {
                do { try await Task.sleep(for: .seconds(1.35)) } catch { return }
                copied = false
            }
        }
    }

    @ViewBuilder private var sessionHistory: some View {
        let target = ActivityTarget(tree: snapshot.tree, branch: ActivityBranch(snapshot.branch))
        let matches = browser.board.activity.matches(target, file: change.id)
        if let first = matches.first {
            Button {
                browser.showFileHistory(change.id, snapshot: snapshot)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "sparkles")
                    Text("AI 编辑记录").fixedSize()
                    Metric(value: matches.count, tone: Ink.violet)
                    Text(first.session.name.singleLine).foregroundStyle(Ink.main).lineLimit(1)
                    Spacer(minLength: 0)
                    if wide { ActivityTime(date: first.date) }
                    Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold))
                }.font(Ink.caption).foregroundStyle(Ink.violet)
                    .padding(.horizontal, 16).frame(height: 36).background(Ink.violet.opacity(0.055))
                    .contentShape(Rectangle())
            }.buttonStyle(.plain).help("查看这个分支上编辑过该文件的会话，包含已提交的编辑")
        }
    }

    private func controls(_ patch: PatchPages, expanded: Bool) -> some View {
        let raw = browser.rawPatch || !patch.layout.hasHunks
        return HStack(spacing: 8) {
            if let added = patch.layout.additions, let removed = patch.layout.deletions {
                LineCounts(added: added, removed: removed)
            } else {
                Text(patch.layout.exceededLimit ? "大补丁 · 原文" : "差异")
                    .font(Ink.caption).foregroundStyle(Ink.muted).lineLimit(1)
            }
            if expanded { Spacer(minLength: 0) }
            if patch.layout.hasHunks {
                Button(raw ? "行号视图" : "原文") {
                    browser.rawPatch.toggle()
                }.buttonStyle(.plain).foregroundStyle(Ink.muted).fixedSize().help(raw ? "查看前后行号和增删" : "查看原始补丁")
            }
            ReadingSizeControl(preferences: preferences)
            IconButton(patch.truncated ? "复制当前已读取的原文" : "复制原始补丁", copied ? "checkmark" : "doc.on.doc") {
                SystemAction.copy(patch.pages.joined())
                copied = true
            }.foregroundStyle(copied ? Ink.green : Ink.muted)
        }
    }

    private func preview(_ patch: PatchPages) -> some View {
        let raw = browser.rawPatch || !patch.layout.hasHunks
        let count = raw ? patch.pages.count : (patch.layout.lines.count + DiffTextView.pageLength - 1) / DiffTextView.pageLength
        let page = min(currentPage, max(0, count - 1))
        return VStack(alignment: .leading, spacing: 0) {
            if !wide {
                controls(patch, expanded: true).padding(.horizontal, 14).frame(height: 44)
            }
            if count > 0 {
                DiffTextView(patch: patch, request: request, page: page, raw: raw, size: preferences.readingSize)
            }
            if count > 1 || patch.truncated {
                Hairline()
                HStack(spacing: 6) {
                    if patch.truncated { Text("已截断至 512 KiB").foregroundStyle(Ink.gold) }
                    Spacer(minLength: 0)
                    IconButton("上一页", "chevron.left") { currentPage = max(0, page - 1) }.disabled(page == 0)
                    Text("\(page + 1) / \(count)").monospacedDigit()
                    IconButton("下一页", "chevron.right") { currentPage = min(count - 1, page + 1) }
                        .disabled(page + 1 >= count)
                }.font(Ink.caption).padding(.horizontal, 12).frame(height: 39)
            }
        }
    }
}

/// Native TextKit selection stays available without instantiating a view for each changed line.
final class PatchEditor: NSTextView {
    fileprivate var request: DiffRequest?
    fileprivate var page = -1
    fileprivate var raw = false
    fileprivate var size: ReadingSize?
    fileprivate var scheme: ColorScheme?
}

private struct DiffTextView: NSViewRepresentable {
    let patch: PatchPages
    let request: DiffRequest
    let page: Int
    let raw: Bool
    let size: ReadingSize
    static let pageLength = 256
    @Environment(\.colorScheme) private var scheme
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        let editor = PatchEditor(frame: .zero)
        scroll.drawsBackground = false
        editor.drawsBackground = false
        editor.isEditable = false
        editor.isSelectable = true
        editor.isAutomaticLinkDetectionEnabled = false
        editor.allowsUndo = false
        editor.usesFindBar = true
        editor.isHorizontallyResizable = true
        editor.isVerticallyResizable = true
        editor.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        editor.textContainerInset = NSSize(width: 12, height: 12)
        editor.textContainer?.widthTracksTextView = false
        editor.textContainer?.containerSize = editor.maxSize
        editor.layoutManager?.allowsNonContiguousLayout = true
        editor.autoresizingMask = [.width]
        scroll.documentView = editor
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let editor = scroll.documentView as? PatchEditor else { return }
        let changed = editor.request != request || page != editor.page || raw != editor.raw
        guard changed || size != editor.size || scheme != editor.scheme else { return }
        editor.request = request
        editor.page = page
        editor.raw = raw
        editor.size = size
        editor.scheme = scheme
        let format = NSMutableParagraphStyle()
        format.minimumLineHeight = size.code + 10
        format.lineBreakMode = .byClipping
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: size.code, weight: .regular),
            .foregroundColor: NSColor(Ink.main), .paragraphStyle: format
        ]
        let value: NSAttributedString
        if raw {
            value = NSAttributedString(string: patch.pages[page], attributes: attrs)
        } else {
            value = numbered(attrs)
        }
        editor.textStorage?.setAttributedString(value)
        if changed { editor.scrollToBeginningOfDocument(nil) }
    }

    private func numbered(_ attrs: [NSAttributedString.Key: Any]) -> NSAttributedString {
        let result = NSMutableAttributedString(string: "")
        let start = page * Self.pageLength
        let lines = patch.layout.lines[start..<min(patch.layout.lines.count, start + Self.pageLength)]
        let width = max(2, String(lines.map { max($0.oldNumber ?? 0, $0.newNumber ?? 0) }.max() ?? 0).count)
        let lineColor = NSColor(Ink.subtle)
        let plus = NSColor.scope(0xe6ffec, 0x12261e)
        let minus = NSColor.scope(0xffebe9, 0x301a20)
        let hunk = NSColor(Ink.inset)
        func column(_ n: Int?) -> String {
            let label = n.map(String.init) ?? ""
            return String(repeating: " ", count: max(0, width - label.count)) + label
        }
        let addedGutter = NSColor.scope(0xccffd8, 0x1b4726)
        let removedGutter = NSColor.scope(0xffcecb, 0x56222a)
        for line in lines {
            var style = attrs
            switch line.kind {
            case .header: continue
            case .hunk:
                style[.foregroundColor] = NSColor(Ink.muted)
                style[.backgroundColor] = hunk
            case .note:
                style[.foregroundColor] = lineColor
            case .added, .removed, .context:
                var gutter = attrs
                if line.kind == .added {
                    style[.backgroundColor] = plus
                    gutter[.backgroundColor] = addedGutter
                    gutter[.foregroundColor] = NSColor(Ink.green)
                } else if line.kind == .removed {
                    style[.backgroundColor] = minus
                    gutter[.backgroundColor] = removedGutter
                    gutter[.foregroundColor] = NSColor(Ink.red)
                } else {
                    gutter[.backgroundColor] = NSColor(Ink.sidebar)
                    gutter[.foregroundColor] = lineColor
                }
                let prefix = " " + column(line.oldNumber) + "  " + column(line.newNumber) + "  "
                result.append(NSAttributedString(string: prefix, attributes: gutter))
                // Keep the patch text intact. Git's one-byte marker belongs visually to the gutter.
                let marker = result.length
                result.append(NSAttributedString(string: line.text + "\n", attributes: style))
                if !line.text.isEmpty {
                    gutter[.kern] = size.code * 0.75
                    result.addAttributes(gutter, range: NSRange(location: marker, length: 1))
                }
                continue
            }
            result.append(NSAttributedString(string: line.text + "\n", attributes: style))
        }
        return result
    }
}
