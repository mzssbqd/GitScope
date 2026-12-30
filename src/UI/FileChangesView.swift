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

    var hasBothVersions: Bool { staged && (unstaged || alsoUntracked) }

    var stageTitle: String {
        if conflict || untracked { return status.label }
        if hasBothVersions { return "部分暂存" }
        return staged ? "已暂存" : "未暂存"
    }

    var description: String {
        if conflict || untracked || hasBothVersions { return stageTitle }
        return stageTitle + " · " + status.label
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
    @Environment(\.workspaceSpacing) private var spacing
    let snapshot: GitSnapshot
    @Bindable var browser: BrowserState
    let git: GitClient
    let preferences: Preferences
    @State private var filtered: [FileChange] = []
    @State private var completed: FileQuery?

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
                    let roomy = proxy.size.width >= 990
                    let showing = browser.fileListShown ?? roomy
                    HStack(spacing: 0) {
                        if showing {
                            files(compact: !roomy)
                                .frame(width: min(272, max(194, floor(proxy.size.width * 0.205))))
                            Hairline(vertical: true)
                        }
                        if let selected {
                            DiffPane(git: git, snapshot: snapshot, target: .file(selected), browser: browser,
                                     preferences: preferences, filesShown: showing) {
                                browser.fileListShown = !showing
                            }
                        } else {
                            Button("清除文件筛选") { browser.fileQuery = "" }.buttonStyle(.link)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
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
                Button {
                    browser.history.select(commit)
                    browser.page = .history
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "clock.arrow.circlepath")
                        Text("查看最近提交")
                        Text(commit.subject.singleLine).lineLimit(1).truncationMode(.tail)
                        Image(systemName: "chevron.right")
                    }.font(.system(size: 15, weight: .medium)).foregroundStyle(Ink.accent)
                }.buttonStyle(.plain).help(commit.subject).frame(maxWidth: 560)
            } else { Text("尚无提交").foregroundStyle(Ink.muted) }
            Spacer(minLength: 0)
        }.padding(20).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func files(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                ScopeSearch(placeholder: "筛选文件", query: $browser.fileQuery, prominent: true)
                if !query.term.isEmpty || items.count > 999 {
                    Text("\(items.count)").font(Ink.caption).monospacedDigit()
                        .foregroundStyle(Ink.muted).fixedSize().help("当前列表的改动文件数")
                }
            }.padding(.horizontal, 16).frame(height: spacing.toolbarHeight)
            if items.isEmpty {
                if completed == query {
                    Text("没有匹配的文件").font(.system(size: 14)).foregroundStyle(Ink.muted)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else { ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity) }
            } else {
                ChangeTable(files: items, date: snapshot.readAt, term: query.term,
                            selection: selected?.id, size: preferences.readingSize) { change in
                    browser.selectedFile = change.id
                    if compact { browser.fileListShown = nil }
                }.padding(.bottom, 6)
            }
        }
    }
}

struct LineDelta: View {
    let added: Int
    let removed: Int
    let size: CGFloat

    var body: some View {
        HStack(spacing: 8) {
            Text("+\(added)").foregroundStyle(Ink.green)
            Text("−\(removed)").foregroundStyle(Ink.red)
        }.font(.system(size: size, weight: .semibold, design: .monospaced)).fixedSize()
            .accessibilityElement(children: .ignore).accessibilityLabel("新增 \(added) 行，删除 \(removed) 行")
    }
}

struct DiffPane: View {
    @Environment(\.workspaceSpacing) private var spacing
    let git: GitClient
    let snapshot: GitSnapshot
    let target: PatchTarget
    @Bindable var browser: BrowserState
    let preferences: Preferences
    let filesShown: Bool
    let navigate: () -> Void
    @State private var loaded: (request: DiffRequest, content: PatchPages.Result)?
    @State private var currentPage = 0
    @State private var jump = 0
    @State private var copied = false

    private var request: DiffRequest {
        let staged: Bool
        if case .file(let file) = target {
            staged = file.hasBothVersions ? browser.cachedPatch : file.staged
        } else { staged = false }
        let stamp: Date
        if case .commit = target { stamp = .distantPast }
        else { stamp = snapshot.readAt }
        return DiffRequest(tree: snapshot.tree, readAt: stamp, target: target, staged: staged)
    }

    /// Retain the same file while a background status refresh is in flight.
    /// Never let its code appear under a different path, object or staging area.
    private var content: PatchPages.Result? {
        guard let loaded, loaded.request.samePreview(as: request) else { return nil }
        return loaded.content
    }

    private func mode(_ patch: PatchPages, width: CGFloat) -> PatchMode {
        if browser.rawPatch || !patch.layout.hasHunks { return .raw }
        if let split = browser.splitPatch { return split ? .split : .unified }
        let both = patch.comparison.blocks.contains { $0.added > 0 } && patch.comparison.blocks.contains { $0.removed > 0 }
        return both && width >= 56 * preferences.readingSize.code ? .split : .unified
    }

    var body: some View {
        GeometryReader { frame in
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 11) {
                    navigation
                    Text(target.title).font(.system(size: preferences.readingSize.title + 1, weight: .semibold))
                        .lineLimit(1).truncationMode(.middle).textSelection(.enabled).help(target.title)
                        .contextMenu { Button("复制文件路径") { SystemAction.copy(target.path) } }
                    if case .patch(let patch) = content, let added = patch.layout.additions,
                       let removed = patch.layout.deletions, frame.size.width >= 465 {
                        LineDelta(added: added, removed: removed, size: preferences.readingSize.meta)
                    }
                    Spacer(minLength: 0)
                    scope
                    if case .patch(let patch) = content {
                        controls(patch, mode: mode(patch, width: frame.size.width))
                    }
                }.padding(.horizontal, 15).frame(height: spacing.toolbarHeight)
                Hairline()
                switch content {
                case nil:
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
                case .notice(let message):
                    VStack(spacing: 15) {
                        Image(systemName: "doc.text.magnifyingglass").font(.system(size: 36)).foregroundStyle(Ink.muted)
                        Text(message).font(.system(size: 16, weight: .medium)).foregroundStyle(Ink.muted)
                            .multilineTextAlignment(.center)
                    }.padding().frame(maxWidth: .infinity, maxHeight: .infinity)
                case .patch(let patch):
                    preview(patch, mode: mode(patch, width: frame.size.width))
                }
            }
        }
        .onChange(of: browser.rawPatch) { _, _ in currentPage = 0 }
        .task(id: request) {
            let key = request
            if loaded?.request.samePreview(as: key) != true {
                loaded = nil
                currentPage = 0
                copied = false
            }
            do {
                let next = try await PatchPages.load(git: git, request: key)
                try Task.checkCancellation()
                loaded = (key, next)
            } catch is CancellationError { return }
            catch { if !Task.isCancelled { loaded = (key, .notice(error.localizedDescription)) } }
        }
        .task(id: copied) {
            if copied {
                do { try await Task.sleep(for: .seconds(1.35)) } catch { return }
                copied = false
            }
        }
    }

    @ViewBuilder private var navigation: some View {
        if case .commit = target {
            IconButton("返回提交详情", "chevron.left", action: navigate)
        } else {
            IconButton(filesShown ? "收起文件列表" : "显示文件列表", "list.bullet", action: navigate)
                .foregroundStyle(filesShown ? Ink.accent : Ink.muted)
        }
    }

    @ViewBuilder private var scope: some View {
        switch target {
        case .commit(let commit, _):
            HashButton(commit: commit, pointSize: preferences.readingSize.meta)
                .fixedSize().help(commit.subject)
        case .file(let file):
            if file.hasBothVersions {
                let working = file.alsoUntracked ? "未跟踪" : "未暂存"
                Menu {
                    Picker("差异范围", selection: $browser.cachedPatch) {
                        Text(working).tag(false)
                        Text("已暂存").tag(true)
                    }.pickerStyle(.inline)
                } label: {
                    HStack(spacing: 6) {
                        Text(browser.cachedPatch ? "已暂存" : working)
                        Image(systemName: "chevron.down").font(.system(size: 11, weight: .bold))
                    }.font(.system(size: 14, weight: .semibold)).foregroundStyle(Ink.accent)
                        .frame(height: 32).contentShape(Rectangle())
                }.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel("差异范围").help("切换工作区和暂存区的差异")
            } else {
                Text(file.stageTitle)
                    .font(.system(size: 14, weight: .medium)).foregroundStyle(file.conflict ? Ink.red : Ink.muted)
                    .fixedSize().help(file.description)
            }
        }
    }

    @ViewBuilder private func controls(_ patch: PatchPages, mode: PatchMode) -> some View {
        if patch.layout.hasHunks {
            if mode == .raw {
                Button("返回对照") { browser.rawPatch = false }.buttonStyle(.link).fixedSize()
            } else {
                IconButton(mode == .split ? "切换到单列差异" : "左右对照",
                           mode == .split ? "rectangle.split.1x2" : "rectangle.split.2x1") {
                    browser.splitPatch = mode != .split
                }.foregroundStyle(Ink.muted)
            }
        }
        Menu {
            if patch.layout.hasHunks {
                if mode != .raw && patch.comparison.blocks.count > 1 {
                    Button("上一处改动") { jump -= 1 }.keyboardShortcut(.upArrow, modifiers: [.command, .option])
                    Button("下一处改动") { jump += 1 }.keyboardShortcut(.downArrow, modifiers: [.command, .option])
                    Divider()
                }
                Button(mode == .raw ? "显示代码差异" : "显示原始补丁") { browser.rawPatch.toggle() }
                if browser.splitPatch != nil {
                    Button("自动选择对照方式") { browser.splitPatch = nil; browser.rawPatch = false }
                }
            }
            Button(patch.truncated ? "复制已载入的补丁" : "复制原始补丁") {
                SystemAction.copy(patch.pages.joined())
                copied = true
            }
            Button("复制文件路径") { SystemAction.copy(target.path) }
            Divider()
            ReadingChoices(preferences: preferences)
        } label: {
            Image(systemName: copied ? "checkmark" : "ellipsis")
                .font(.system(size: 17, weight: .semibold)).foregroundStyle(copied ? Ink.green : Ink.muted)
                .frame(width: 30, height: 32).contentShape(Rectangle())
        }.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("更多差异操作").help("定位改动、原始补丁和字号")
    }

    @ViewBuilder private func preview(_ patch: PatchPages, mode: PatchMode) -> some View {
        let count = mode == .raw ? patch.pages.count : 1
        let page = min(currentPage, max(0, count - 1))
        if count > 0 {
            PatchCanvas(patch: patch, request: loaded?.request ?? request, page: page, mode: mode,
                        size: preferences.readingSize, jump: jump)
        }
        if count > 1 || patch.truncated || patch.layout.exceededLimit {
            Hairline()
            HStack(spacing: 6) {
                if patch.truncated { Text("已截断至 512 KiB").foregroundStyle(Ink.gold) }
                if patch.layout.exceededLimit { Text("大补丁 · 原文").foregroundStyle(Ink.muted) }
                Spacer(minLength: 0)
                if count > 1 {
                    IconButton("上一页", "chevron.left") { currentPage = max(0, page - 1) }.disabled(page == 0)
                    Text("\(page + 1) / \(count)").monospacedDigit()
                    IconButton("下一页", "chevron.right") { currentPage = min(count - 1, page + 1) }
                        .disabled(page + 1 >= count)
                }
            }.font(Ink.caption).padding(.horizontal, 12).frame(height: 38)
        }
    }
}
