import SwiftUI

extension FileChange {
    var description: String {
        if conflict { return "合并冲突" }
        if alsoUntracked { return "已暂存删除 · 新文件未跟踪" }
        if untracked { return "未跟踪" }
        if staged && unstaged { return "部分暂存" }
        let type: String
        switch staged ? index : working {
        case "R": type = "重命名"
        case "C": type = "复制"
        case "A": type = "新增"
        case "D": type = "删除"
        case "T": type = "类型变更"
        default: type = "修改"
        }
        return (staged ? "已暂存" : "未暂存") + " · " + type
    }

    var color: Color {
        if conflict { return .red }
        if untracked { return .secondary }
        if staged && !unstaged { return .green }
        return .orange
    }

    var displayPath: String {
        guard let originalPath else { return path.singleLine }
        return String(decoding: originalPath, as: UTF8.self).singleLine + " → " + path.singleLine
    }
}

struct FileChangesView: View {
    let snapshot: GitSnapshot
    @Bindable var browser: BrowserState
    let git: GitClient

    private var selected: FileChange? {
        if let id = browser.selectedFile, let value = snapshot.files.first(where: { $0.rawPath == id }) {
            return value
        }
        return snapshot.files.first
    }

    var body: some View {
        if snapshot.tree.isBare {
            ContentUnavailableView("裸仓库没有工作区", systemImage: "archivebox",
                                   description: Text("可在“提交历史”中查看本地记录。"))
        } else if snapshot.files.isEmpty {
            VStack(spacing: 12) {
                Image(systemName: "checkmark.circle.fill").font(.system(size: 33)).foregroundStyle(.green)
                Text("工作区干净").font(.title3.weight(.semibold))
                if let commit = snapshot.commits.first {
                    HStack {
                        HashButton(commit: commit)
                        Text(commit.subject.singleLine).lineLimit(1).truncationMode(.tail)
                    }.frame(maxWidth: 420)
                    Text(commit.date, format: .dateTime.year().month().day().hour().minute().second())
                        .font(.caption).foregroundStyle(.secondary)
                    Button("查看提交历史") { browser.page = .history }.buttonStyle(.link)
                } else { Text("尚无提交").foregroundStyle(.secondary) }
            }.frame(maxWidth: .infinity, maxHeight: .infinity).padding(20)
        } else {
            GeometryReader { proxy in
                if proxy.size.width < 615 {
                    if browser.compactDetail {
                        VStack(alignment: .leading, spacing: 0) {
                            Button("‹ 返回文件列表") { browser.compactDetail = false }
                                .buttonStyle(.link).padding(.horizontal, 15).frame(height: 36)
                            Divider()
                            diff
                        }
                    } else { files(compact: true) }
                } else {
                    HSplitView {
                        files(compact: false).frame(minWidth: 205, idealWidth: 245, maxWidth: 298)
                        diff.frame(minWidth: 300, maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
        }
    }

    private func files(compact: Bool) -> some View {
        ChangeTable(snapshot: snapshot, selection: browser.selectedFile, compact: compact) { change in
            browser.selectedFile = change.id
            browser.compactDetail = compact
        }
    }

    @ViewBuilder private var diff: some View {
        if let selected {
            DiffPane(git: git, snapshot: snapshot, change: selected).id(selected.id)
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

    init(_ text: String, truncated: Bool, size: Int = 32 * 1024) {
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

struct DiffPane: View {
    let git: GitClient
    let snapshot: GitSnapshot
    let change: FileChange
    @State private var cached = false
    @State private var content: PatchPages.Result?
    @State private var currentPage = 0

    private var staged: Bool {
        if change.staged && (change.unstaged || change.alsoUntracked) { return cached }
        return change.staged
    }

    var body: some View {
        let request = DiffRequest(tree: snapshot.tree, readAt: snapshot.readAt, path: change.id, staged: staged)
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(change.displayPath).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
                    .textSelection(.enabled).help(change.displayPath)
                Spacer()
                if change.staged && (change.unstaged || change.alsoUntracked) {
                    Picker("差异区域", selection: $cached) {
                        Text(change.alsoUntracked ? "未跟踪" : "未暂存").tag(false)
                        Text("已暂存").tag(true)
                    }.pickerStyle(.segmented).labelsHidden().frame(width: 128)
                } else {
                    Text(change.description).font(.caption).foregroundStyle(change.color).lineLimit(1)
                }
            }.padding(.horizontal, 12).frame(height: 42).background(.bar)
            Divider()
            switch content {
            case nil:
                ProgressView("正在读取差异…").controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            case .notice(let message):
                ContentUnavailableView {
                    Label("差异预览", systemImage: "doc.text.magnifyingglass")
                } description: { Text(message) }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .patch(let patch):
                if patch.pages.indices.contains(currentPage) {
                    DiffTextView(text: patch.pages[currentPage])
                }
                if patch.pages.count > 1 || patch.truncated {
                    Divider()
                    HStack(spacing: 6) {
                        if patch.truncated { Text("已截断至 512 KiB").foregroundStyle(.orange) }
                        Spacer(minLength: 0)
                        IconButton("上一页", "chevron.left") { currentPage -= 1 }.disabled(currentPage == 0)
                        Text("\(currentPage + 1) / \(patch.pages.count)").monospacedDigit()
                        IconButton("下一页", "chevron.right") { currentPage += 1 }
                            .disabled(currentPage + 1 >= patch.pages.count)
                    }.font(.caption).padding(.horizontal, 12).frame(height: 35)
                }
            }
        }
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
    }
}

/// NSTextView offers native selection and scrolling without building a SwiftUI view per line.
struct DiffTextView: NSViewRepresentable {
    let text: String

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        let editor = NSTextView(frame: .zero)
        editor.isEditable = false
        editor.isSelectable = true
        editor.isAutomaticLinkDetectionEnabled = false
        editor.allowsUndo = false
        editor.usesFindBar = true
        editor.isHorizontallyResizable = true
        editor.isVerticallyResizable = true
        editor.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        editor.textContainerInset = NSSize(width: 10, height: 12)
        editor.textContainer?.widthTracksTextView = false
        editor.textContainer?.containerSize = editor.maxSize
        editor.layoutManager?.allowsNonContiguousLayout = true
        editor.autoresizingMask = [.width]
        scroll.documentView = editor
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let editor = scroll.documentView as? NSTextView, editor.string != text else { return }
        let value = NSMutableAttributedString(string: text, attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular),
            .foregroundColor: NSColor.labelColor
        ])
        let source = text as NSString
        var cursor = 0
        while cursor < source.length {
            let range = source.lineRange(for: NSRange(location: cursor, length: 0))
            let color: NSColor?
            switch source.character(at: cursor) {
            case 43: color = .systemGreen
            case 45: color = .systemRed
            case 64: color = .systemBlue
            default: color = nil
            }
            if let color {
                value.addAttribute(.backgroundColor, value: color.withAlphaComponent(0.115), range: range)
            }
            cursor = NSMaxRange(range)
        }
        editor.textStorage?.setAttributedString(value)
        editor.scrollToBeginningOfDocument(nil)
    }
}
