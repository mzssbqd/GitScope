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
    var exit: () -> Void
}

struct PopoverView: View {
    let model: ScopeModel
    let actions: WindowActions

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                if model.inPicker || model.focus.phase == .choice {
                    if let session = model.focus.session {
                        CandidateSelector(model: model, session: session, actions: actions)
                            .id(session.key)
                    }
                } else {
                    switch model.focus.phase {
                    case .identifying: progress("正在识别工作树…")
                    case .unavailable, .inactive: empty
                    case .ready:
                        if model.focus.targets.count == 1, let tree = model.focus.targets.first {
                            summary(tree)
                        } else { groupSummary }
                    case .choice: EmptyView()
                    }
                }
                if let warning = model.storeWarning ?? model.watcherWarning {
                    ReadIssue(message: warning).font(.caption)
                }
            }.padding(.horizontal, 16).padding(.vertical, 14)
            Divider()
            footer
        }
        .frame(width: 396)
        .background(Color(nsColor: .windowBackgroundColor))
        .fixedSize(horizontal: false, vertical: true)
        .onExitCommand {
            if model.inPicker { model.closePicker() }
            else { actions.dismiss() }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                Image(systemName: headerImage)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(model.focus.mode == .current ? .green : Color.accentColor)
                Text(model.focus.mode.rawValue).font(.callout.weight(.medium))
                    .help(model.focus.evidence)
                if model.focus.mode == .recent {
                    Text("未核验标题").font(.caption).foregroundStyle(.secondary)
                        .help(model.focus.evidence)
                }
                Spacer()
                if model.inPicker {
                    Button("返回") { model.closePicker() }.buttonStyle(.link)
                } else if model.library.pinned != nil {
                    Button("恢复跟随") { model.unpin() }.buttonStyle(.link)
                } else if model.focus.session != nil {
                    if model.focus.phase != .choice {
                        Button("更换仓库") { model.openPicker() }.buttonStyle(.link)
                    }
                    if model.focus.targets.count == 1, let tree = model.focus.targets.first {
                        IconButton("固定此工作树", "pin") { model.pin(tree) }
                    }
                }
            }.frame(minHeight: 26)
            if let session = model.focus.session {
                Text(session.name?.isEmpty == false ? session.name!.singleLine : "本地会话")
                    .lineLimit(1).truncationMode(.middle).font(.body.weight(.medium))
                    .help(session.cwd)
            }
        }.padding(.horizontal, 16).padding(.vertical, 10)
    }

    private var headerImage: String {
        switch model.focus.mode {
        case .fixed: "pin.fill"
        case .current: "checkmark.circle.fill"
        case .last, .recent: "clock"
        case .idle: "scope"
        }
    }

    private func progress(_ message: String) -> some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small)
            Text(message).foregroundStyle(.secondary)
        }.frame(minHeight: 54)
    }

    @ViewBuilder private func summary(_ tree: Worktree) -> some View {
        let snapshot = model.focusedSnapshot(tree)
        HStack(spacing: 7) {
            Text(tree.displayName).font(.system(size: 18, weight: .semibold)).lineLimit(1)
                .truncationMode(.middle).layoutPriority(1).help(tree.root)
            if let snapshot, !tree.isBare {
                Text("/").foregroundStyle(.tertiary)
                Text(snapshot.branchLabel).font(.system(.body, design: .monospaced)).lineLimit(1)
                    .truncationMode(.middle).help(snapshot.branchLabel)
            }
            Spacer(minLength: 0)
            if model.loading.contains(tree) { ProgressView().controlSize(.mini) }
            IconButton("在 Finder 中显示", "folder") { SystemAction.reveal(tree.root) }
        }
        HStack(spacing: 6) {
            Text(tree.kind)
            if let snapshot { Text("·"); RelativeRead(date: snapshot.readAt) }
            if let key = model.focus.session?.key, model.library.shared(tree, by: key) {
                Text("· 共用工作树").foregroundStyle(.orange)
            }
        }.font(.caption).foregroundStyle(.secondary).lineLimit(1)
        Text(model.focus.reason).font(.caption).foregroundStyle(.secondary)
            .lineLimit(2).help(model.focus.reason + "\n" + tree.root)
        if let error = model.errors[tree] {
            ReadIssue(message: error, last: model.snapshots[tree]?.readAt)
            Text(tree.root).font(.caption).textSelection(.enabled)
        } else if let snapshot {
            Divider()
            HStack {
                Label {
                    Text(snapshot.headline).font(.body.weight(.semibold))
                } icon: {
                    Image(systemName: snapshot.glyph).foregroundStyle(snapshot.tone)
                        .font(.system(size: snapshot.files.isEmpty || snapshot.conflicts > 0 ? 13 : 9))
                }
                Spacer()
                if !snapshot.files.isEmpty {
                    Button("查看差异 ›") { actions.overview(tree, .changes) }.buttonStyle(.link)
                }
            }
            if !tree.isBare {
                ChangeCounts(value: snapshot)
                UpstreamLine(value: snapshot.upstream)
                if case .tracking = snapshot.upstream {
                    Text("基于本地跟踪记录").font(.caption).foregroundStyle(.secondary)
                }
            }
            Divider()
            HStack {
                Text("最近提交").font(.callout.weight(.semibold))
                Spacer()
                if let summary = model.summaries[tree] {
                    Text(summary.text).font(.caption).lineLimit(1).foregroundStyle(.secondary)
                }
                IconButton("查看提交历史", "chevron.right") { actions.overview(tree, .history) }
            }
            if snapshot.commits.isEmpty { Text("尚无提交").foregroundStyle(.secondary) }
            ForEach(snapshot.commits) { item in
                HStack(spacing: 9) {
                    HashButton(commit: item).frame(width: 57, alignment: .leading)
                    Text(item.subject.singleLine).font(.callout).lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading).help(item.subject)
                    Text(item.date, format: .dateTime.month(.twoDigits).day(.twoDigits).hour().minute())
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        .help(item.author + " · " + item.date.formatted(date: .abbreviated, time: .standard))
                }
            }
        } else { progress("正在读取 Git 状态…") }
    }

    private var groupSummary: some View {
        let values = model.focus.targets.compactMap(model.focusedSnapshot)
        let count = model.focus.targets.count
        let dirty = values.filter { !$0.files.isEmpty }.count
        return VStack(alignment: .leading, spacing: 9) {
            Text(values.count == count ? "\(count) 仓 · \(dirty) 仓有改动" : "\(count) 仓 · 已读取 \(values.count) 仓")
                .font(.headline)
            Text(model.focus.reason).font(.caption).foregroundStyle(.secondary)
            ScrollView {
                LazyVStack(spacing: 3) {
                    ForEach(model.focus.targets) { tree in
                        HStack {
                            Button { actions.overview(tree, .changes) } label: {
                                TreeSnippet(model: model, tree: tree, relativeTo: model.focus.session?.cwd,
                                            focused: true).contentShape(Rectangle())
                            }.buttonStyle(.plain)
                            IconButton("固定此工作树", "pin") { model.pin(tree) }
                        }.padding(.vertical, 5)
                    }
                }
            }.frame(height: min(325, CGFloat(count) * 55))
        }
    }

    private var empty: some View {
        VStack(alignment: .leading, spacing: 12) {
            if model.focus.phase == .unavailable {
                ReadIssue(message: model.focus.reason).lineLimit(5).help(model.focus.reason)
            } else {
                Label(model.focus.reason, systemImage: "rectangle.on.rectangle.slash")
                    .foregroundStyle(.secondary)
            }
            Text("可从“全部仓库”选择已有工作树，或添加本机项目后固定。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("添加项目…", action: actions.selectFolder)
                if model.focus.phase == .unavailable {
                    Button("重新识别") { model.poll(refresh: true) }
                }
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 7) {
            Button { actions.overview(nil, .changes) } label: {
                Label("全部仓库", systemImage: "rectangle.split.3x1")
                    .font(.callout.weight(.medium))
            }.buttonStyle(.plain).keyboardShortcut("1").help("全部仓库 ⌘1")
            Spacer()
            IconButton("刷新 ⌘R", "arrow.clockwise") { model.poll(refresh: true) }
                .keyboardShortcut("r")
            IconButton("设置 ⌘,", "gearshape", action: actions.settings)
                .keyboardShortcut(",")
            IconButton("退出 GitScope ⌘Q", "power", action: actions.exit)
                .keyboardShortcut("q")
        }.padding(.horizontal, 16).padding(.vertical, 9)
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
            Image(systemName: tree.isLinked ? "arrow.triangle.branch" : tree.isBare ? "archivebox" : "folder")
                .frame(width: 18).foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 3) {
                Text(tree.relativeName(to: relativeTo)).font(.body.weight(.medium)).lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: 5) {
                    if let problem = model.errors[tree] {
                        Text(problem).foregroundStyle(.red)
                    } else {
                        Text(tree.kind)
                        if let snapshot, !tree.isBare { Text("·"); Text(snapshot.branchLabel) }
                    }
                }.font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 2)
            if let snapshot, model.errors[tree] == nil {
                if snapshot.conflicts > 0 {
                    Label("\(snapshot.conflicts)", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red).font(.caption)
                } else if !tree.isBare {
                    if snapshot.fileCount == 0 {
                        Image(systemName: "checkmark.circle").foregroundStyle(.green).accessibilityLabel("工作区干净")
                    } else {
                        Text("• \(snapshot.fileCount)").font(.callout.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.orange).accessibilityLabel(snapshot.headline)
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
                Text("\(choices.count) 个候选仓库").font(.headline)
                Spacer()
                Button(chosen.count == choices.count && !choices.isEmpty ? "取消全选" : "选择整组") {
                    chosen = chosen.count == choices.count ? [] : Set(choices)
                }.buttonStyle(.link).disabled(choices.isEmpty)
            }
            if let message = model.pickerWarning ?? (model.focus.phase == .choice ? model.focus.reason : nil) {
                Text(message).font(.callout).foregroundStyle(.secondary).lineLimit(4)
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
                                        .foregroundStyle(selected ? Color.accentColor : .secondary)
                                    TreeSnippet(model: model, tree: tree, relativeTo: session.cwd)
                                }
                                .padding(8).background(Color.accentColor.opacity(selected ? 0.11 : 0),
                                                       in: RoundedRectangle(cornerRadius: 8))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityValue(selected ? "已选择" : "未选择")
                        }
                    }
                }.frame(height: min(288, CGFloat(choices.count) * 56))
            }
            HStack {
                Button("添加目录…", action: actions.addCandidate)
                Button("包含嵌套仓库") { model.openPicker(nested: true) }
                Spacer()
                Button("重新扫描") { model.openPicker() }.buttonStyle(.link)
            }.controlSize(.small)
            Divider()
            HStack {
                Text("仅记住此会话").font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button(chosen.isEmpty ? "确认选择" : "确认选择（\(chosen.count)）") {
                    model.bind(choices.filter(chosen.contains), key: session.key)
                }.disabled(chosen.isEmpty).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
        }
        .onChange(of: choices, initial: true) { _, list in
            chosen.formIntersection(list)
        }
    }
}
