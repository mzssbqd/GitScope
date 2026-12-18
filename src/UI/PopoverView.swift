import SwiftUI

enum DetailPage: String, CaseIterable {
    case changes = "文件改动"
    case history = "提交历史"
    case worktrees = "工作树"
}

@MainActor
struct WindowActions {
    var overview: (Worktree?, DetailPage) -> Void
    var settings: () -> Void
    var selectFolder: () -> Void
    var addCandidate: () -> Void
    var dismiss: () -> Void
    var entryChecks: () -> [CheckItem]
    var exit: () -> Void
}

struct PopoverView: View {
    let model: ScopeModel
    let actions: WindowActions

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            if model.inPicker || model.focus.phase == .choice {
                if let session = model.focus.session {
                    CandidateSelector(model: model, session: session, actions: actions).id(session.key)
                        .padding(14).island(radius: 18)
                }
            } else {
                switch model.focus.phase {
                case .identifying: progress("正在识别工作树…").island(radius: 18)
                case .unavailable, .inactive: empty
                case .ready:
                    if model.focus.targets.count == 1, let tree = model.focus.targets.first {
                        summary(tree)
                    } else { groupSummary }
                case .choice: EmptyView()
                }
            }
            if let warning = model.storeWarning ?? model.watcherWarning {
                ReadIssue(message: warning).font(Ink.caption).lineLimit(3).padding(.horizontal, 8)
            }
            footer
        }
        .padding(9).frame(width: 418).background(Ink.canvas)
        .foregroundStyle(Ink.main).tint(Ink.blue).fixedSize(horizontal: false, vertical: true)
        .onExitCommand {
            if model.inPicker { model.closePicker() }
            else { actions.dismiss() }
        }
    }

    private var header: some View {
        HStack(spacing: 11) {
            ScopeMark(side: 24).frame(width: 40, height: 40)
                .background(LinearGradient(colors: [Color(nsColor: .scope(0x53bafa)), Ink.focus],
                                           startPoint: .topLeading, endPoint: .bottomTrailing), in: Circle())
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(model.focus.mode.rawValue).font(.system(size: 14, weight: .semibold)).help(model.focus.evidence)
                    if model.focus.mode == .recent {
                        Text("未核验标题").font(.system(size: 12)).foregroundStyle(Ink.muted)
                            .help(model.focus.evidence)
                    }
                }
                if let session = model.focus.session {
                    Text(session.name?.isEmpty == false ? session.name!.singleLine : "本地会话")
                        .lineLimit(1).truncationMode(.middle).font(.system(size: 13))
                        .foregroundStyle(Ink.muted).help(session.cwd)
                } else {
                    Text("GitScope").font(.system(size: 13)).foregroundStyle(Ink.muted)
                }
            }
            Spacer(minLength: 0)
            Group {
                if model.inPicker {
                    Button("返回") { model.closePicker() }
                } else if model.library.pinned != nil {
                    Button("恢复跟随") { model.unpin() }
                } else if model.focus.session != nil && model.focus.phase != .choice {
                    Button("更换仓库") { model.openPicker() }
                }
            }.buttonStyle(ScopeButtonStyle(compact: true)).fixedSize()
        }.padding(.leading, 9).padding(.trailing, 12).frame(height: 59).island(radius: 25)
    }

    private func progress(_ message: String) -> some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small)
            Text(message).foregroundStyle(Ink.muted)
        }.frame(maxWidth: .infinity, minHeight: 60)
    }

    @ViewBuilder private func summary(_ tree: Worktree) -> some View {
        let snapshot = model.focusedSnapshot(tree)
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 11) {
                RepositoryIcon(tree: tree, side: 46)
                VStack(alignment: .leading, spacing: 4) {
                    Text(tree.displayName).font(.system(size: 18.5, weight: .semibold))
                        .lineLimit(1).truncationMode(.middle).help(tree.root)
                    Label(snapshot?.branchLabel ?? tree.kind, systemImage: tree.isBare ? "archivebox" : "arrow.triangle.branch")
                        .lineLimit(1).truncationMode(.middle).font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(Ink.blue).help(snapshot?.branchLabel ?? tree.root)
                }
                Spacer(minLength: 0)
                if model.loading.contains(tree) { ProgressView().controlSize(.mini) }
                if model.library.pinned == nil {
                    IconButton("固定此工作树", "pin") { model.pin(tree) }
                }
                IconButton("在 Finder 中显示", "folder") { SystemAction.reveal(tree.root) }
            }
            HStack(spacing: 6) {
                Text(tree.kind)
                if let snapshot { Text("·"); RelativeRead(date: snapshot.readAt) }
                if let key = model.focus.session?.key, model.library.shared(tree, by: key) {
                    Text("· 共用工作树").foregroundStyle(Ink.gold)
                }
            }.font(.system(size: 13)).foregroundStyle(Ink.muted).lineLimit(1)
            Text(model.focus.reason).font(.system(size: 13)).foregroundStyle(Ink.muted)
                .lineLimit(2).help(model.focus.reason + "\n" + tree.root)
            if let error = model.errors[tree] {
                ReadIssue(message: error, last: model.snapshots[tree]?.readAt).lineLimit(4).help(error)
                Text(tree.root).font(Ink.caption).textSelection(.enabled).lineLimit(2).truncationMode(.middle)
            } else if let snapshot {
                Hairline()
                HStack {
                    Image(systemName: snapshot.glyph).foregroundStyle(snapshot.conflicts > 0 ? Ink.red :
                                            snapshot.files.isEmpty ? Ink.teal : Ink.blue)
                        .font(.system(size: snapshot.files.isEmpty || snapshot.conflicts > 0 ? 15 : 9))
                    Text(snapshot.headline).font(.system(size: 14.5, weight: .semibold))
                    Spacer()
                    if !snapshot.files.isEmpty {
                        Button("查看差异") { actions.overview(tree, .changes) }
                            .buttonStyle(ScopeButtonStyle(kind: .primary, compact: true))
                    }
                }
                if !tree.isBare {
                    ChangeCounts(value: snapshot)
                    UpstreamLine(value: snapshot.upstream).foregroundStyle(Ink.muted)
                    if case .tracking = snapshot.upstream {
                        Text("基于本地跟踪记录").font(Ink.caption).foregroundStyle(Ink.muted)
                    }
                }
            } else { progress("正在读取 Git 状态…") }
        }.padding(15).island(radius: 19)
        if let snapshot, model.errors[tree] == nil {
            RecentCommits(snapshot: snapshot, summary: model.summaries[tree]?.text) { actions.overview(tree, .history) }
        }
    }

    private var groupSummary: some View {
        let values = model.focus.targets.compactMap(model.focusedSnapshot)
        let count = model.focus.targets.count
        let dirty = values.filter { !$0.files.isEmpty }.count
        return VStack(alignment: .leading, spacing: 9) {
            Text(values.count == count ? "\(count) 仓 · \(dirty) 仓有改动" : "\(count) 仓 · 已读取 \(values.count) 仓")
                .font(.system(size: 16, weight: .semibold))
            Text(model.focus.reason).font(.system(size: 13)).lineLimit(2).foregroundStyle(Ink.muted)
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(model.focus.targets) { tree in
                        HStack {
                            Button { actions.overview(tree, .changes) } label: {
                                TreeSnippet(model: model, tree: tree, relativeTo: model.focus.session?.cwd,
                                            focused: true).contentShape(Rectangle())
                            }.buttonStyle(.plain)
                            IconButton("固定此工作树", "pin") { model.pin(tree) }
                        }.frame(height: 61).overlay(alignment: .bottom) { Hairline().padding(.leading, 49) }
                    }
                }
            }.frame(height: min(330, CGFloat(count) * 61))
        }.padding(15).island(radius: 19)
    }

    private var empty: some View {
        VStack(alignment: .leading, spacing: 14) {
            if model.focus.phase == .unavailable {
                ReadIssue(message: model.focus.reason).lineLimit(5).help(model.focus.reason)
            } else {
                Label(model.focus.reason, systemImage: "rectangle.on.rectangle.slash").font(.system(size: 14.5, weight: .medium))
            }
            Text("从“全部仓库”选择工作树，也可以添加本地项目并固定。")
                .font(.system(size: 13.5)).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("添加项目…", action: actions.selectFolder)
                if model.focus.phase == .unavailable {
                    Button("重新识别") { model.poll(refresh: true) }
                }
            }.buttonStyle(ScopeButtonStyle(compact: true))
        }.frame(maxWidth: .infinity, alignment: .leading).padding(17).island()
    }

    private var footer: some View {
        HStack(spacing: 11) {
            Button { actions.overview(nil, .changes) } label: {
                Label("全部仓库", systemImage: "rectangle.split.3x1")
                    .font(.system(size: 14, weight: .semibold)).foregroundStyle(Ink.blue)
            }.buttonStyle(.plain).keyboardShortcut("1").help("全部仓库 ⌘1")
            Spacer()
            IconButton("刷新 ⌘R", "arrow.clockwise") { model.poll(refresh: true) }.keyboardShortcut("r")
            IconButton("设置 ⌘,", "gearshape", action: actions.settings).keyboardShortcut(",")
            IconButton("退出 GitScope ⌘Q", "power", action: actions.exit).keyboardShortcut("q")
        }.padding(.leading, 17).padding(.trailing, 11).frame(height: 46).island(radius: 24)
    }
}

private struct RecentCommits: View {
    let snapshot: GitSnapshot
    let summary: String?
    let open: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("最近提交").font(.system(size: 15.5, weight: .semibold))
                Spacer(minLength: 0)
                if let summary { Text(summary).font(Ink.caption).lineLimit(1).help(summary).foregroundStyle(Ink.muted) }
                Button("提交图", action: open).buttonStyle(ScopeButtonStyle(compact: true))
            }.padding(.bottom, 3)
            if snapshot.commits.isEmpty { Text("尚无提交").foregroundStyle(Ink.muted) }
            ForEach(snapshot.commits) { item in
                HStack(spacing: 9) {
                    HashButton(commit: item).fixedSize()
                    Button(action: open) {
                        Text(item.subject.singleLine).font(.system(size: 13.5)).lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading).help(item.subject).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    Text(item.date, format: .dateTime.month(.twoDigits).day(.twoDigits).hour().minute())
                        .font(.system(size: 12.5).monospacedDigit()).foregroundStyle(Ink.muted).fixedSize()
                        .help(item.author + " · " + item.date.formatted(date: .abbreviated, time: .standard))
                }.frame(height: 25)
            }
        }.padding(.horizontal, 15).padding(.vertical, 12).island(radius: 19)
    }
}

struct TreeSnippet: View {
    let model: ScopeModel
    let tree: Worktree
    let relativeTo: String?
    var focused = false

    var body: some View {
        let snapshot = focused ? model.focusedSnapshot(tree).map(WorktreeSummary.init) : model.overviewStatus(tree)
        HStack(spacing: 10) {
            RepositoryIcon(tree: tree, side: 37)
            VStack(alignment: .leading, spacing: 3) {
                Text(tree.relativeName(to: relativeTo)).font(.system(size: 14.5, weight: .semibold)).lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: 5) {
                    if let problem = model.errors[tree] {
                        Text(problem).foregroundStyle(Ink.red)
                    } else {
                        Text(tree.kind)
                        if let snapshot, !tree.isBare { Text("·"); Text(snapshot.branchLabel) }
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
                        Text("干净").font(Ink.caption).foregroundStyle(Ink.teal).fixedSize().accessibilityLabel("工作区干净")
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

struct CandidateSelector: View {
    let model: ScopeModel
    let session: LocalSession
    let actions: WindowActions
    @State private var chosen: Set<Worktree> = []

    private var choices: [Worktree] {
        model.inPicker ? model.pickerChoices : model.focus.candidates
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("\(choices.count) 个候选仓库").font(.system(size: 16, weight: .semibold))
                Spacer()
                Button(chosen.count == choices.count && !choices.isEmpty ? "取消全选" : "选择整组") {
                    chosen = chosen.count == choices.count ? [] : Set(choices)
                }.buttonStyle(.link).disabled(choices.isEmpty)
            }
            if let message = model.pickerWarning ?? (model.focus.phase == .choice ? model.focus.reason : nil) {
                Text(message).font(.system(size: 13)).foregroundStyle(Ink.muted).lineLimit(4)
                    .help(message).textSelection(.enabled)
            }
            if choices.isEmpty && model.pickerWarning == nil {
                ProgressView("正在扫描…").controlSize(.small).frame(maxWidth: .infinity, minHeight: 56)
            } else if !choices.isEmpty {
                ScrollView {
                    LazyVStack(spacing: 3) {
                        ForEach(choices) { tree in
                            let selected = chosen.contains(tree)
                            Button {
                                if selected { chosen.remove(tree) } else { chosen.insert(tree) }
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                        .font(.system(size: 17)).foregroundStyle(selected ? Ink.blue : Ink.muted)
                                    TreeSnippet(model: model, tree: tree, relativeTo: session.cwd)
                                }
                                .padding(8).background(Ink.blue.opacity(selected ? 0.11 : 0),
                                                       in: RoundedRectangle(cornerRadius: 14))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityValue(selected ? "已选择" : "未选择")
                        }
                    }
                }.frame(height: min(292, CGFloat(choices.count) * 60))
            }
            HStack {
                Button("添加目录…", action: actions.addCandidate)
                Button("包含嵌套仓库") { model.openPicker(nested: true) }
                Spacer()
                Button("重新扫描") { model.openPicker() }.buttonStyle(.link)
            }.buttonStyle(ScopeButtonStyle(compact: true))
            Hairline()
            HStack {
                Text("仅记住此会话").font(.system(size: 13)).foregroundStyle(Ink.muted)
                Spacer()
                Button(chosen.isEmpty ? "确认选择" : "确认选择（\(chosen.count)）") {
                    model.bind(choices.filter(chosen.contains), key: session.key)
                }.disabled(chosen.isEmpty).buttonStyle(ScopeButtonStyle(kind: .primary, compact: true)).keyboardShortcut(.defaultAction)
            }
        }
        .onChange(of: choices, initial: true) { _, list in
            chosen.formIntersection(list)
        }
    }
}
