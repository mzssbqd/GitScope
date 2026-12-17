import SwiftUI

struct HistoryView: View {
    let snapshot: GitSnapshot
    let git: GitClient
    @State private var loaded: [Commit] = []
    @State private var rows: [CommitGraphRow] = []
    @State private var request = 0
    @State private var fetching = true
    @State private var complete = false
    @State private var message: String?
    private let pageSize = 60

    var body: some View {
        if snapshot.head == nil {
            ContentUnavailableView("尚无提交", systemImage: "clock")
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(rows) { row in
                        HStack(spacing: 12) {
                            CommitGraphCell(row: row)
                            VStack(alignment: .leading, spacing: 5) {
                                Text(row.commit.subject.singleLine).font(.body.weight(.medium))
                                    .lineLimit(1).help(row.commit.subject).textSelection(.enabled)
                                HStack(spacing: 9) {
                                    HashButton(commit: row.commit)
                                    Text(row.commit.author.singleLine).lineLimit(1)
                                    if row.commit.parents.count > 1 {
                                        Label("合并", systemImage: "arrow.triangle.merge").foregroundStyle(.teal)
                                    }
                                    Spacer(minLength: 0)
                                    Text(row.commit.date, format: .dateTime.year().month().day().hour().minute())
                                        .font(.caption.monospacedDigit()).lineLimit(1).fixedSize()
                                }.font(.caption).foregroundStyle(.secondary)
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(.horizontal, 17).frame(height: 54)
                        .background(row.commit.hash == snapshot.head ? Color.accentColor.opacity(0.065) : Color.clear)
                        .contextMenu {
                            Button("复制提交哈希") { SystemAction.copy(row.commit.hash) }
                            Button("复制提交摘要") { SystemAction.copy(row.commit.subject) }
                        }
                    }
                    if let message {
                        ReadIssue(message: message).padding(.horizontal)
                    }
                    if fetching { ProgressView().controlSize(.small).padding() }
                    else if !complete {
                        Button(message == nil ? "载入更早的提交" : "重试") { request += 1 }.padding()
                    } else {
                        Text("已显示 \(loaded.count) 条提交").font(.caption).foregroundStyle(.secondary).padding()
                    }
                }
            }
            .task(id: request) {
                fetching = true
                message = nil
                do {
                    let chunk = try await git.history(snapshot.tree, from: snapshot.head, skip: loaded.count, limit: pageSize)
                    try Task.checkCancellation()
                    loaded.append(contentsOf: chunk)
                    rows = CommitGraph.rows(for: loaded)
                    complete = chunk.count < pageSize
                } catch is CancellationError { return }
                catch { message = error.localizedDescription }
                fetching = false
            }
        }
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
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if loading { ProgressView("正在核对工作树…").padding() }
                if let message { ReadIssue(message: message).padding() }
                ForEach(rows, id: \.path) { row in
                    HStack(spacing: 12) {
                        Image(systemName: row.prunable ? "exclamationmark.triangle" :
                            (row.locked ? "lock" : "arrow.triangle.branch"))
                            .foregroundStyle(row.prunable ? Color.orange : .accentColor)
                        VStack(alignment: .leading, spacing: 5) {
                            HStack {
                                Text(row.bare ? "裸仓库" : row.branch ?? "分离 HEAD")
                                    .font(.body.weight(.semibold)).lineLimit(1)
                                if let hash = row.head {
                                    Text(String(hash.prefix(8))).font(.system(.caption, design: .monospaced))
                                        .foregroundStyle(.secondary).help(hash)
                                }
                                if row.locked { Text("已锁定").font(.caption).foregroundStyle(.orange) }
                                if row.prunable { Text("路径已失效").font(.caption).foregroundStyle(.red) }
                            }
                            Text(row.path.singleLine).lineLimit(1).truncationMode(.middle)
                                .font(.callout).foregroundStyle(.secondary).help(row.path).textSelection(.enabled)
                        }
                        Spacer()
                        if samePath(row.path, snapshot.tree.root) {
                            Text("正在浏览").font(.caption).foregroundStyle(Color.accentColor)
                        } else if !row.prunable {
                            if opening == row.path { ProgressView().controlSize(.small) }
                            Button("查看") { opening = row.path }.disabled(opening != nil)
                        }
                    }.padding(.horizontal, 18).padding(.vertical, 14)
                    Divider()
                }
                Text("来自本地 Git 工作树登记表。查看其他工作树不会修改菜单栏的跟随选择。")
                    .font(.caption).foregroundStyle(.secondary).padding()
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
                    $0.commonDir == snapshot.tree.commonDir && samePath($0.root, path)
                }), model.library.allows(found) {
                    model.library.setProject(ProjectGroup(directory: found.root, trees: [found], nested: false))
                    browser.select(found, model: model)
                } else { message = result.warnings.first ?? "工作树已变化或不在允许范围内。" }
            } catch is CancellationError { return }
            catch { message = error.localizedDescription }
            opening = nil
        }
    }

    private func samePath(_ lhs: String, _ rhs: String) -> Bool {
        func stable(_ path: String) -> String {
            if path.hasPrefix("/private/tmp/") || path.hasPrefix("/private/var/") {
                return String(path.dropFirst(8))
            }
            return path
        }
        return stable(lhs) == stable(rhs)
    }
}
