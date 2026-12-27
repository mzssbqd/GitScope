import SwiftUI

enum DetailPage: String, CaseIterable {
    case changes = "文件改动"
    case history = "提交历史"
    case worktrees = "工作树"
}

enum MenuPreview {
    case file(Data)
    case commit(String)
}

@MainActor
struct WindowActions {
    var overview: (Worktree?, DetailPage) -> Void
    var preview: (Worktree, MenuPreview) -> Void
    var settings: () -> Void
    var selectFolder: () -> Void
    var addCandidate: () -> Void
    var dismiss: () -> Void
    var entryChecks: () -> [CheckItem]
    var exit: () -> Void
}

@MainActor @Observable
final class MenuPanelState {
    var showingOrigin = false
    let selection = CandidateSelection()
    private var expanded: (tree: Worktree, branch: String?, reader: HistoryReader)?

    func history(for snapshot: GitSnapshot) -> HistoryReader? {
        guard let expanded, expanded.tree == snapshot.tree, expanded.branch == snapshot.branch,
              expanded.reader.rows.first?.id == snapshot.head else { return nil }
        return expanded.reader
    }

    func toggleHistory(_ snapshot: GitSnapshot) {
        if history(for: snapshot) != nil {
            expanded = nil
            return
        }
        let rows = CommitGraph.rows(for: snapshot.commits)
        guard rows.last?.continuesBeyondPage == true else { return }
        expanded = (snapshot.tree, snapshot.branch, HistoryReader(rows: rows))
    }

    func reset() {
        showingOrigin = false
        expanded = nil
        selection.reset()
    }
}

struct PopoverView: View {
    let model: ScopeModel
    let actions: WindowActions

    let panel: MenuPanelState

    private var single: Worktree? {
        guard !model.inPicker, model.focus.phase == .ready, model.focus.targets.count == 1 else { return nil }
        return model.focus.targets.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let tree = single {
                HStack(spacing: 12) {
                    ScopeMark(side: 30).frame(width: 46, height: 46)
                        .background(Ink.graphite, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    identity(tree, snapshot: model.focusedSnapshot(tree))
                }
                .padding(.horizontal, 17).padding(.top, 16).padding(.bottom, 12)
            }
            session.padding(.horizontal, 17).padding(.vertical, 8).background(Ink.sidebar)
            Hairline()
            if let active = model.focus.session, model.inPicker || model.focus.phase == .choice {
                CandidateSelector(model: model, session: active, actions: actions, selection: panel.selection).id(active.key)
                    .padding(16)
            } else {
                switch model.focus.phase {
                case .identifying: progress("正在识别工作树…")
                case .unavailable, .inactive: empty
                case .ready:
                    if let tree = single {
                        if panel.showingOrigin { origin(tree) }
                        else { summary(tree) }
                    } else { groupSummary }
                case .choice: EmptyView()
                }
            }
            if let warning = model.storeWarning ?? model.watcherWarning {
                ReadIssue(message: warning).font(Ink.caption).lineLimit(3).padding(.horizontal, 16).padding(.bottom, 8)
            }
            Hairline()
            footer
        }
        .frame(width: 416).background(Ink.paper)
        .foregroundStyle(Ink.main).tint(Ink.accent).fixedSize(horizontal: false, vertical: true)
        .onChange(of: single) { panel.reset() }
        .onChange(of: model.focus.session?.key) { panel.reset() }
        .onExitCommand {
            if panel.showingOrigin { panel.showingOrigin = false }
            else if model.inPicker { model.closePicker() }
            else { actions.dismiss() }
        }
    }

    private var session: some View {
        let focus = model.focus
        let caution = focus.phase == .choice || focus.phase == .unavailable
        let subtitle = focus.session?.name?.singleLine ?? ""
        let tone = caution ? Ink.gold : focus.mode == .current ? Ink.green : Ink.main
        return HStack(spacing: 9) {
            let badge = HStack(spacing: 5) {
                Image(systemName: focus.symbol).font(.system(size: 12, weight: .medium))
                Text(focus.mode == .idle ? "GitScope" : focus.mode.rawValue)
                    .font(.system(size: 12.5, weight: .medium))
                if single != nil {
                    Image(systemName: panel.showingOrigin ? "chevron.up" : "chevron.down").font(.system(size: 9, weight: .bold))
                }
            }.fixedSize().foregroundStyle(tone)
                .frame(height: 25).contentShape(Rectangle())
            if single != nil {
                Button { panel.showingOrigin.toggle() } label: { badge }.buttonStyle(.plain)
                    .accessibilityValue(panel.showingOrigin ? "已展开" : "已收起").help("核对会话来源和工作树路径")
            } else { badge }
            if !subtitle.isEmpty {
                Text(subtitle).font(.system(size: 13, weight: .regular)).foregroundStyle(Ink.muted).lineLimit(1)
                    .truncationMode(.middle).help(subtitle + "\n" + (focus.session?.cwd ?? ""))
            }
            Spacer(minLength: 1)
            Group {
                if model.inPicker {
                    Button("返回") { model.closePicker() }
                } else if model.library.pinned != nil {
                    Button("恢复跟随") { model.unpin() }
                } else if model.focus.session != nil && focus.phase != .choice {
                    Button { model.openPicker() } label: {
                        HStack(spacing: 4) {
                            Text("更换仓库")
                            Image(systemName: "chevron.up.chevron.down").font(.system(size: 10, weight: .semibold))
                        }
                    }
                }
            }.buttonStyle(.plain).font(.system(size: 13, weight: .medium)).foregroundStyle(Ink.main).fixedSize()
        }
        .frame(height: 25)
        .help((focus.mode == .recent ? "按最近写入的路由识别，未核验窗口标题。\n" : "") + focus.evidence)
    }

    private func identity(_ tree: Worktree, snapshot: GitSnapshot?) -> some View {
        let concurrent = snapshot == nil ? nil : model.concurrentSessionCount
        let label = concurrent.map { "\($0) 个会话同时工作" } ?? tree.kind
        let hint = concurrent.map { "检测到 \($0) 个正在执行任务的会话共用此工作树，请留意同时修改同一文件的风险。\n" } ?? ""
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Button { actions.overview(tree, .changes) } label: {
                    Text(tree.displayName).font(.system(size: 23, weight: .bold))
                        .lineLimit(1).truncationMode(.middle)
                }.buttonStyle(.plain).help(tree.root + "\n" + model.focus.reason)
                    .contextMenu { Button("复制完整路径") { SystemAction.copy(tree.root) } }
                if !tree.isBare {
                    Button { actions.overview(tree, .worktrees) } label: {
                        Text(label)
                            .font(.system(size: 12.5, weight: .medium)).foregroundStyle(concurrent != nil ? Ink.gold : Ink.muted)
                    }.buttonStyle(.plain).fixedSize().help(hint + "查看工作树\n" + tree.root)
                }
                Spacer(minLength: 0)
                if model.loading.contains(tree) { ProgressView().controlSize(.mini) }
                if model.library.pinned == nil {
                    IconButton("固定此工作树", "pin") { model.pin(tree) }
                }
                IconButton("在 Finder 中显示\n" + tree.root, "folder") { SystemAction.reveal(tree.root) }
            }
            if let snapshot {
                BranchLine(snapshot: snapshot) { actions.overview(tree, .worktrees) }
            }
        }
    }

    private func origin(_ tree: Worktree) -> some View {
        VStack(alignment: .leading, spacing: 13) {
            if let session = model.focus.session {
                if let title = session.name, !title.isEmpty {
                    Text(title.singleLine).font(.system(size: 15, weight: .semibold)).lineLimit(3).help(title)
                }
                if !model.focus.evidence.isEmpty {
                    Label(model.focus.evidence, systemImage: model.focus.mode == .current ? "checkmark.circle" : "info.circle")
                        .foregroundStyle(Ink.muted).lineLimit(3)
                }
                sourcePath("会话目录", session.cwd)
                Hairline()
            }
            sourcePath("工作树路径", tree.root)
            if !model.focus.reason.isEmpty {
                Text(model.focus.reason).foregroundStyle(Ink.muted).lineLimit(3).help(model.focus.reason)
            }
            Button { panel.showingOrigin = false } label: {
                Label("返回 Git 状态", systemImage: "chevron.left")
            }.buttonStyle(.plain).foregroundStyle(Ink.accent)
        }.font(.system(size: 13.5)).padding(17).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func sourcePath(_ label: String, _ path: String) -> some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(label).font(.system(size: 13, weight: .semibold))
                Text(path).font(.system(size: 13, design: .monospaced))
                    .lineLimit(4).truncationMode(.middle).textSelection(.enabled).help(path)
            }
            Spacer(minLength: 0)
            IconButton("复制" + label, "doc.on.doc") { SystemAction.copy(path) }
        }
    }

    private func progress(_ message: String) -> some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small)
            Text(message).foregroundStyle(Ink.muted)
        }.frame(maxWidth: .infinity, minHeight: 74)
    }

    @ViewBuilder private func summary(_ tree: Worktree) -> some View {
        if let error = model.errors[tree] {
            VStack(alignment: .leading, spacing: 12) {
                ReadIssue(message: error, last: model.snapshots[tree]?.readAt).lineLimit(4).help(error)
                Button("重新读取") { model.request(tree, priority: true) }.buttonStyle(ScopeButtonStyle(compact: true))
            }.padding(17)
        } else if let snapshot = model.focusedSnapshot(tree) {
            if !tree.isBare {
                MenuChanges(snapshot: snapshot, actions: actions)
                Hairline().padding(.horizontal, 17)
            }
            RecentCommits(snapshot: snapshot, summary: model.summaries[tree], actions: actions,
                          panel: panel, git: model.git)
        } else { progress("正在读取 Git 状态…") }
    }

    private var groupSummary: some View {
        let values = model.focus.targets.compactMap(model.focusedSnapshot)
        let count = model.focus.targets.count
        let dirty = values.filter { !$0.files.isEmpty }.count
        let errors = model.focus.targets.filter { model.errors[$0] != nil }.count
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 10) {
                Text("\(count) 个仓库").font(.system(size: 19, weight: .bold))
                Text(values.count == count ? (dirty == 0 ? "无文件改动" : "\(dirty) 仓有改动") : "已读取 \(values.count) 仓")
                    .foregroundStyle(values.count == count ? (dirty == 0 ? Ink.green : Ink.gold) : Ink.muted)
                if errors > 0 { Text("\(errors) 仓异常").foregroundStyle(Ink.red) }
            }.help(model.focus.reason).padding(.horizontal, 9)
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(model.focus.targets) { tree in
                        HStack(spacing: 4) {
                            Button { actions.overview(tree, .changes) } label: {
                                TreeSnippet(model: model, tree: tree, relativeTo: model.focus.session?.cwd,
                                            focused: true).frame(height: 55).padding(.horizontal, 9)
                                    .contentShape(Rectangle())
                            }.buttonStyle(MenuRowStyle())
                            IconButton("固定此工作树", "pin") { model.pin(tree) }
                        }.frame(height: 58)
                    }
                }
            }.frame(height: min(348, CGFloat(count) * 58))
        }.padding(.horizontal, 9).padding(.top, 16).padding(.bottom, 10)
    }

    private var empty: some View {
        let unavailable = model.focus.phase == .unavailable
        return VStack(alignment: .leading, spacing: 11) {
            Label(unavailable ? "需要确认工作树" : "暂无本地会话",
                  systemImage: unavailable ? "exclamationmark.circle" : "rectangle.on.rectangle.slash")
                .font(.system(size: 17.5, weight: .semibold)).foregroundStyle(unavailable ? Ink.gold : Ink.main)
            Text(model.focus.reason).font(.system(size: 14)).foregroundStyle(Ink.muted).lineLimit(5)
                .fixedSize(horizontal: false, vertical: true).help(model.focus.reason)
            HStack {
                if unavailable { Button("重新识别") { model.poll(refresh: true) } }
                Button("添加项目…", action: actions.selectFolder)
            }.buttonStyle(ScopeButtonStyle(compact: true))
        }.frame(maxWidth: .infinity, alignment: .leading).padding(18)
    }

    private var footer: some View {
        HStack(spacing: 7) {
            Button { actions.overview(nil, .changes) } label: {
                Label("全部仓库", systemImage: "sidebar.left")
                    .font(.system(size: 13.5, weight: .medium)).foregroundStyle(Ink.main)
            }.buttonStyle(.plain).keyboardShortcut("1").help("全部仓库 ⌘1")
            Spacer(minLength: 0)
            if let tree = single, let snapshot = model.focusedSnapshot(tree) {
                RelativeRead(date: snapshot.readAt).font(.system(size: 12.5)).foregroundStyle(Ink.muted)
            }
            IconButton("刷新 ⌘R", "arrow.clockwise") { model.poll(refresh: true) }.keyboardShortcut("r")
            Hairline(vertical: true).frame(height: 16)
            IconButton("设置 ⌘,", "gearshape", action: actions.settings).keyboardShortcut(",")
            IconButton("退出 GitScope ⌘Q", "power", action: actions.exit).keyboardShortcut("q")
        }.padding(.leading, 17).padding(.trailing, 11).frame(height: 45).background(Ink.sidebar)
    }
}

private struct BranchLine: View {
    let snapshot: GitSnapshot
    let open: () -> Void

    private var local: some View {
        Button(action: open) {
            HStack(spacing: 5) {
                Image(systemName: snapshot.tree.isBare ? "archivebox" : "arrow.triangle.branch")
                Text(snapshot.branchLabel.singleLine).lineLimit(1).truncationMode(.middle)
            }.font(.system(size: 13, weight: .medium, design: .monospaced)).foregroundStyle(Ink.main)
        }.buttonStyle(.plain).help(snapshot.branchLabel + "\n" + snapshot.tree.root)
    }

    var body: some View {
        Group {
            if case let .tracking(name, ahead, behind) = snapshot.upstream {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 7) {
                        local.fixedSize()
                        upstream(name, ahead: ahead, behind: behind, compact: true)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        local
                        upstream(name, ahead: ahead, behind: behind, compact: false)
                    }
                }
            } else {
                HStack(spacing: 7) {
                    local
                    if !snapshot.tree.isBare && snapshot.upstream != .detached && snapshot.upstream != .unborn {
                        Text("·")
                        Text(snapshot.upstream.text).lineLimit(1).truncationMode(.middle)
                    }
                }
            }
        }.font(.system(size: 13, weight: .regular)).foregroundStyle(Ink.muted).frame(minHeight: 22)
            .help(snapshot.upstream.text + "\n仅依据本地跟踪记录，未向远端查询")
    }

    private func upstream(_ name: String, ahead: Int, behind: Int, compact: Bool) -> some View {
        HStack(spacing: 7) {
            Image(systemName: "arrow.left.arrow.right").font(.system(size: 11))
            Text(name.singleLine).lineLimit(1).truncationMode(.middle).fixedSize(horizontal: compact, vertical: true)
            Spacer(minLength: 0)
            HStack(spacing: 8) {
                if ahead == 0 && behind == 0 {
                    Text("本地记录一致").foregroundStyle(Ink.green)
                } else {
                    if ahead > 0 { Text("↑ 领先 \(ahead)").foregroundStyle(Ink.green) }
                    if behind > 0 { Text("↓ 落后 \(behind)").foregroundStyle(Ink.gold) }
                }
            }.fixedSize().font(.system(size: 13.5, weight: .semibold)).monospacedDigit()
        }
    }
}

private struct MenuRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Row(label: configuration.label, pressed: configuration.isPressed)
    }

    private struct Row: View {
        let label: ButtonStyleConfiguration.Label
        let pressed: Bool
        @State private var hovered = false

        var body: some View {
            label.background(pressed ? Ink.selected : hovered ? Ink.inset : .clear,
                             in: RoundedRectangle(cornerRadius: 8))
                .onHover { hovered = $0 }
        }
    }
}

private struct MenuLink: View {
    let title: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(title)
                Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold))
            }.font(.system(size: 12.5, weight: .medium)).foregroundStyle(Ink.accent)
                .frame(height: 25).contentShape(Rectangle())
        }.buttonStyle(.plain).fixedSize()
    }
}

private struct MenuChanges: View {
    let snapshot: GitSnapshot
    let actions: WindowActions

    var body: some View {
        let files = snapshot.menuFiles
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                if files.isEmpty {
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 16)).foregroundStyle(Ink.green)
                }
                if files.isEmpty {
                    Text("工作区干净").font(.system(size: 15, weight: .semibold))
                } else {
                    Text("文件改动").font(.system(size: 15, weight: .semibold))
                    Text("\(snapshot.files.count)").font(.system(size: 13, weight: .semibold)).monospacedDigit()
                        .foregroundStyle(Ink.muted).padding(.horizontal, 5).frame(minWidth: 19, minHeight: 19)
                        .background(Ink.inset, in: RoundedRectangle(cornerRadius: 5)).accessibilityLabel("\(snapshot.files.count) 个文件有改动")
                    if snapshot.conflicts > 0 {
                        Text("\(snapshot.conflicts) 个冲突").font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(Ink.red)
                    }
                }
                Spacer(minLength: 2)
                if !files.isEmpty {
                    MenuLink(title: snapshot.files.count > files.count ? "查看全部" : "查看差异") {
                        actions.overview(snapshot.tree, .changes)
                    }
                }
            }.frame(minHeight: 25).padding(.horizontal, 8)
            if !files.isEmpty || snapshot.stash > 0 {
                HStack(spacing: 14) {
                    if snapshot.staged > 0 { metric("已暂存", snapshot.staged) }
                    if snapshot.unstaged > 0 { metric("未暂存", snapshot.unstaged) }
                    if snapshot.untracked > 0 { metric("未跟踪", snapshot.untracked) }
                    if snapshot.stash > 0 { metric("贮藏", snapshot.stash) }
                }.lineLimit(1).padding(.horizontal, 8).padding(.top, 4).padding(.bottom, 4)
                    .help("改动总数按路径去重，部分暂存的文件同时计入已暂存和未暂存。")
            }
            if !files.isEmpty {
                ForEach(files) { file in
                    Button { actions.preview(snapshot.tree, .file(file.id)) } label: {
                        HStack(spacing: 9) {
                            let status = file.status
                            Image(systemName: status.symbol).font(.system(size: 14, weight: .medium))
                                .foregroundStyle(status.color).frame(width: 18)
                            Text(file.displayPath).lineLimit(1).truncationMode(.middle)
                                .font(.system(size: 14, weight: .regular)).foregroundStyle(Ink.main)
                            Spacer(minLength: 0)
                            Text(file.description).font(.system(size: 12.5, weight: .medium)).foregroundStyle(status.color)
                                .lineLimit(1).fixedSize()
                        }.padding(.horizontal, 8).frame(height: 31).contentShape(Rectangle())
                    }.buttonStyle(MenuRowStyle()).help(file.displayPath + "\n" + file.description)
                }
            }
        }.padding(.horizontal, 9).padding(.vertical, 12)
    }

    private func metric(_ name: String, _ number: Int) -> some View {
        HStack(spacing: 4) {
            Text(name).font(.system(size: 12.5)).foregroundStyle(Ink.muted)
            Text("\(number)").font(.system(size: 13.5, weight: .semibold)).monospacedDigit().foregroundStyle(Ink.main)
        }.accessibilityElement(children: .combine)
    }
}

private struct RecentCommits: View {
    let snapshot: GitSnapshot
    let summary: VisitSummary?
    let actions: WindowActions
    let panel: MenuPanelState
    let git: GitClient
    private let visibleRows = 5
    private let rowHeight: CGFloat = 60

    var body: some View {
        let reader = panel.history(for: snapshot)
        let rows = reader?.rows ?? CommitGraph.rows(for: snapshot.commits)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 9) {
                Text("最近提交").font(.system(size: 15, weight: .semibold)).fixedSize()
                if let summary, summary != .first, summary != .noBaseline {
                    Text(summary.text).font(.system(size: 12.5, weight: .medium)).lineLimit(1)
                        .foregroundStyle(tone(summary)).help(summary.text)
                }
                Spacer(minLength: 0)
                MenuLink(title: "提交图") { actions.overview(snapshot.tree, .history) }
            }.padding(.horizontal, 8).padding(.bottom, 4)
            if rows.isEmpty {
                Text("尚无提交").foregroundStyle(Ink.muted).padding(.horizontal, 8)
            } else if let reader, rows.count > visibleRows {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        commitRows(rows, reader: reader)
                    }
                }
                .frame(height: CGFloat(visibleRows) * rowHeight)
                .scrollIndicatorsFlash(onAppear: true)
            } else {
                commitRows(rows)
            }
            if let reader {
                ZStack(alignment: .leading) {
                    disclosure(expanded: true).frame(maxWidth: .infinity)
                    if let message = reader.error {
                        Button("读取失败，重试") { reader.page += 1 }.help(message)
                    } else if reader.fetching {
                        ProgressView().controlSize(.small)
                    } else if rows.count > visibleRows {
                        Label("已载入 \(rows.count) 条", systemImage: "arrow.up.arrow.down").monospacedDigit()
                    }
                }
                .font(.system(size: 12.5)).foregroundStyle(Ink.muted).padding(.horizontal, 8)
                .padding(.top, 4)
                .task(id: reader.page) {
                    if !reader.finished { await reader.load(snapshot, git: git) }
                }
            } else if rows.last?.continuesBeyondPage == true {
                disclosure(expanded: false).frame(maxWidth: .infinity)
            }
        }.padding(.horizontal, 9).padding(.top, 11).padding(.bottom, 12)
    }

    private func disclosure(expanded: Bool) -> some View {
        Button { panel.toggleHistory(snapshot) } label: {
            HStack(spacing: 5) {
                Text(expanded ? "收起" : "展开更多")
                Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.system(size: 11, weight: .semibold))
            }.font(.system(size: 12.5, weight: .medium)).foregroundStyle(Ink.accent)
                .frame(height: 25).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private func commitRows(_ rows: [CommitGraphRow], reader: HistoryReader? = nil) -> some View {
        let columns = HistoryColumns(width: 382, lanes: rows.first?.batchWidth ?? 1, size: .normal)
        return Group {
            ForEach(rows) { row in
                let item = row.commit
                HStack(spacing: 5) {
                    CommitGraphCell(row: row, isHead: item.hash == snapshot.head, scale: 0.87, columns: columns)
                    Button { actions.preview(snapshot.tree, .commit(item.hash)) } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.subject.singleLine).font(.system(size: 14, weight: .medium))
                                .lineLimit(2).fixedSize(horizontal: false, vertical: true).foregroundStyle(Ink.main)
                            HStack(spacing: 6) {
                                Text(item.author.singleLine).lineLimit(1)
                                Text("·")
                                Text(item.date, format: .dateTime.month(.twoDigits).day(.twoDigits).hour().minute())
                                    .monospacedDigit().fixedSize()
                            }.font(.system(size: 12.5)).foregroundStyle(Ink.muted)
                        }.padding(.horizontal, 5).padding(.vertical, 4)
                            .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
                            .contentShape(Rectangle())
                    }.buttonStyle(MenuRowStyle())
                        .help(item.subject + "\n" + item.author + " · " + item.date.formatted(date: .abbreviated, time: .standard))
                    HashButton(commit: item, pointSize: 12.5).fixedSize().frame(minWidth: 69).padding(.trailing, 8)
                }.frame(height: reader == nil ? nil : rowHeight)
                    .onAppear {
                        guard let reader, row.continuesBeyondPage, !reader.finished,
                              !reader.fetching, reader.error == nil else { return }
                        reader.page += 1
                    }
            }
        }
    }

    private func tone(_ summary: VisitSummary) -> Color {
        switch summary {
        case .added: Ink.green
        case .rewritten, .unavailable: Ink.gold
        default: Ink.muted
        }
    }
}

struct TreeSnippet: View {
    let model: ScopeModel
    let tree: Worktree
    let relativeTo: String?
    var focused = false
    var showIcon = true

    var body: some View {
        let snapshot = focused ? model.focusedSnapshot(tree).map(WorktreeSummary.init) : model.overviewStatus(tree)
        HStack(spacing: 10) {
            if showIcon { RepositoryIcon(tree: tree, side: 22) }
            VStack(alignment: .leading, spacing: 4) {
                let path = tree.relativeName(to: relativeTo)
                HStack(alignment: .lastTextBaseline, spacing: 6) {
                    Text(tree.displayName).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                        .truncationMode(.middle).layoutPriority(1)
                    if tree.displayName == tree.name.singleLine, path != tree.displayName, let end = path.lastIndex(of: "/") {
                        Text(path[..<end]).font(.system(size: 12.5)).foregroundStyle(Ink.muted).lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                HStack(spacing: 5) {
                    if let problem = model.errors[tree] {
                        Text(problem).foregroundStyle(Ink.red)
                    } else {
                        if let snapshot, !tree.isBare {
                            Image(systemName: "arrow.triangle.branch").font(.system(size: 11.5))
                            Text(snapshot.branchLabel)
                            Text("·")
                        }
                        Text(tree.kind).fixedSize()
                    }
                }.font(Ink.caption).foregroundStyle(Ink.muted).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 2)
            if let snapshot, model.errors[tree] == nil {
                if snapshot.conflicts > 0 {
                    Label("\(snapshot.conflicts)", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(Ink.red).font(.caption)
                } else if !tree.isBare {
                    if snapshot.fileCount == 0 {
                        Text("干净").font(Ink.caption).foregroundStyle(Ink.green).fixedSize().accessibilityLabel("工作区干净")
                    } else {
                        Text("\(snapshot.fileCount) 项").font(.system(size: 13, weight: .semibold).monospacedDigit())
                            .foregroundStyle(Ink.gold).accessibilityLabel(snapshot.headline)
                    }
                }
            } else if model.loading.contains(tree) { ProgressView().controlSize(.mini) }
        }
        .help(tree.root + "\n" + (model.errors[tree] ?? snapshot?.headline ?? tree.kind))
        .onAppear {
            if !focused && snapshot == nil && model.errors[tree] == nil {
                model.request(tree, priority: false, maxAge: 20)
            }
        }
    }
}

/// Each picker owns its selection. Filtering changes only the visible subset.
@MainActor @Observable
final class CandidateSelection {
    private(set) var chosen: Set<Worktree> = []
    var search = ""

    func reset() { chosen = []; search = "" }

    func update(_ choices: [Worktree]) {
        chosen.formIntersection(choices)
        if choices.count <= 6 { search = "" }
    }

    func matches(_ choices: [Worktree], model: ScopeModel) -> [Worktree] {
        let query = choices.count > 6 ? search.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        guard !query.isEmpty else { return choices }
        return choices.filter {
            $0.root.localizedCaseInsensitiveContains(query) ||
                model.overviewStatus($0)?.branchLabel.localizedCaseInsensitiveContains(query) == true
        }
    }

    func toggle(_ visible: [Worktree]) {
        if visible.allSatisfy(chosen.contains) { chosen.subtract(visible) }
        else { chosen.formUnion(visible) }
    }

    func confirm(_ choices: [Worktree], model: ScopeModel, key: SessionKey) {
        model.bind(choices.filter(chosen.contains), key: key)
    }
}

struct CandidateSelector: View {
    let model: ScopeModel
    let session: LocalSession
    let actions: WindowActions
    @State var selection = CandidateSelection()

    private var choices: [Worktree] {
        model.inPicker ? model.pickerChoices : model.focus.candidates
    }

    var body: some View {
        let chosen = selection.chosen
        let visible = selection.matches(choices, model: model)
        let filtered = visible.count != choices.count
        let allChecked = !visible.isEmpty && visible.allSatisfy(chosen.contains)
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("\(choices.count) 个候选仓库").font(.system(size: 17, weight: .semibold))
                Spacer()
                Button(allChecked ? (filtered ? "取消所选结果" : "取消全选") : (filtered ? "全选结果" : "选择整组")) {
                    selection.toggle(visible)
                }.buttonStyle(.plain).font(.system(size: 13.5, weight: .medium)).foregroundStyle(Ink.accent)
                    .disabled(visible.isEmpty)
            }
            if let message = model.pickerWarning ?? (model.focus.phase == .choice ? model.focus.reason : nil) {
                Text(message).font(.system(size: 13)).foregroundStyle(Ink.muted).lineLimit(4)
                    .help(message).textSelection(.enabled)
            }
            if choices.count > 6 {
                ScopeSearch(placeholder: "筛选仓库、路径或分支", query: $selection.search)
            }
            if choices.isEmpty && model.pickerWarning == nil {
                ProgressView("正在扫描…").controlSize(.small).frame(maxWidth: .infinity, minHeight: 56)
            } else if !choices.isEmpty {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        if visible.isEmpty { Text("没有匹配的仓库").foregroundStyle(Ink.muted).padding(.top, 18) }
                        ForEach(visible) { tree in
                            let selected = chosen.contains(tree)
                            Button {
                                selection.toggle([tree])
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                        .font(.system(size: 17)).foregroundStyle(selected ? Ink.accent : Ink.muted)
                                    TreeSnippet(model: model, tree: tree, relativeTo: session.cwd, showIcon: false)
                                }
                                .padding(.horizontal, 9).frame(height: 54)
                                .background(selected ? Ink.selected : .clear, in: RoundedRectangle(cornerRadius: 9))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(MenuRowStyle())
                            .accessibilityValue(selected ? "已选择" : "未选择")
                        }
                    }
                }.frame(height: min(278, CGFloat(choices.count) * 56 - 2))
            }
            HStack {
                Button(action: actions.addCandidate) { Label("添加目录…", systemImage: "folder.badge.plus") }
                Spacer()
                Button("包含嵌套仓库") { model.openPicker(nested: true) }
                IconButton("重新扫描", "arrow.clockwise") { model.openPicker() }
            }.buttonStyle(.plain).font(.system(size: 13)).foregroundStyle(Ink.main)
            Hairline()
            HStack {
                Text("仅记住此会话").font(.system(size: 13)).foregroundStyle(Ink.muted)
                Spacer()
                Button(chosen.isEmpty ? "确认选择" : "确认选择（\(chosen.count)）") {
                    selection.confirm(choices, model: model, key: session.key)
                }.disabled(chosen.isEmpty).buttonStyle(ScopeButtonStyle(kind: .primary, compact: true)).keyboardShortcut(.defaultAction)
            }
        }
        .onChange(of: choices, initial: true) { _, list in selection.update(list) }
        .onDisappear { selection.reset() }
    }
}
