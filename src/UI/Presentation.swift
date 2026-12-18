import AppKit
import SwiftUI

extension String {
    var singleLine: String {
        replacingOccurrences(of: "\n", with: "↵").replacingOccurrences(of: "\r", with: "␍")
            .replacingOccurrences(of: "\t", with: "⇥")
    }

    func shortened(to limit: Int) -> String {
        guard count > limit else { return self }
        let left = max(1, (limit - 1) / 2)
        return String(prefix(left)) + "…" + suffix(max(1, limit - 1 - left))
    }
}

extension Upstream {
    var text: String {
        switch self {
        case .none: "未设置上游"
        case .detached: "HEAD 已分离，无当前分支"
        case .unborn: "尚无提交"
        case .unknown: "上游状态暂不可知"
        case .gone(let name): "上游已失效 · " + name
        case let .tracking(name, ahead, behind): "\(name)   ↑ 领先 \(ahead)   ↓ 落后 \(behind)"
        }
    }
    var indicators: String {
        switch self {
        case .tracking(_, let ahead, let behind):
            return (ahead > 0 ? " ↑\(ahead)" : "") + (behind > 0 ? " ↓\(behind)" : "")
        case .gone: return " ↛"
        default: return ""
        }
    }
}

extension Worktree {
    /// Codex checkouts often reuse the main repository's last path component.
    /// Keep the enclosing checkout folder visible even with a detached HEAD.
    var displayName: String {
        let title = name.singleLine
        guard isLinked, URL(fileURLWithPath: commonDir).deletingLastPathComponent().lastPathComponent == name
        else { return title }
        let parent = URL(fileURLWithPath: root).deletingLastPathComponent().lastPathComponent.singleLine
        return title + " · " + parent.shortened(to: 10)
    }

    func relativeName(to folder: String?) -> String {
        if let folder {
            let prefix = folder.hasSuffix("/") ? folder : folder + "/"
            if root.hasPrefix(prefix) { return String(root.dropFirst(prefix.count)).singleLine }
            if root != folder, !folder.hasPrefix(root + "/") {
                return "…/" + root.split(separator: "/").suffix(2).joined(separator: "/").singleLine
            }
        }
        return displayName
    }
}

extension WorktreeSummary {
    var headline: String {
        if isBare { return "裸仓库 · 无工作区" }
        if conflicts > 0 { return "\(conflicts) 个冲突 · \(fileCount) 个文件有改动" }
        if fileCount == 0 { return "工作区干净" }
        return "\(fileCount) 个文件有改动"
    }
}

extension GitSnapshot {
    var headline: String { WorktreeSummary(self).headline }

    var tone: Color {
        if tree.isBare { return .secondary }
        return conflicts > 0 ? .red : files.isEmpty ? .green : .orange
    }

    var glyph: String {
        if tree.isBare { return "archivebox" }
        if conflicts > 0 { return "exclamationmark.triangle.fill" }
        return files.isEmpty ? "checkmark.circle.fill" : "circle.fill"
    }
}

struct MenuLabel: Equatable {
    let symbol: String
    let title: String
    let help: String

    @MainActor
    static func compose(_ model: ScopeModel, width: CGFloat = 215) -> MenuLabel {
        let focus = model.focus
        let density = model.preferences.density
        let snapshots = focus.targets.compactMap(model.focusedSnapshot)
        let conflicts = snapshots.reduce(0) { $0 + $1.conflicts }
        let pinned = model.library.pinned != nil
        let titleOnly = density == .icon
        let primaryIcon = pinned ? "pin.fill" : "arrow.triangle.branch"
        let symbol = conflicts > 0 ? "exclamationmark.triangle.fill" : primaryIcon
        let prefix = focus.mode == .last ? "上次 " : (focus.mode == .recent ? "最近 " : "")
        var text: String
        var icon: String
        var help = focus.mode.rawValue + " · " + focus.reason
        switch focus.phase {
        case .identifying:
            text = "识别中"
            icon = "scope"
        case .inactive:
            text = "GitScope"
            icon = "arrow.triangle.branch"
        case .unavailable:
            text = "待确认"
            icon = "questionmark.circle"
        case .choice:
            text = "\(focus.candidates.count) 个候选仓库"
            icon = "square.stack.3d.up"
        case .ready:
            icon = symbol
            let count = focus.targets.count
            let failed = focus.targets.filter { model.errors[$0] != nil }.count
            if let tree = focus.targets.first, count == 1 {
                let value = snapshots.first
                let suffix: String
                if failed != 0 {
                    icon = "exclamationmark.circle"
                    suffix = " 读取失败"
                } else if let value {
                    suffix = (conflicts > 0 ? " !\(conflicts)" : "") +
                        (value.files.isEmpty ? "" : " •\(value.files.count)") + value.upstream.indicators
                    help += "\n" + value.branchLabel + " · " + value.headline + "\n" + value.upstream.text
                } else { suffix = " …" }
                let branch = density == .full ? value.map { " / " + $0.branchLabel.singleLine.shortened(to: 20) } ?? "" : ""
                let name = tree.displayName
                text = prefix + name.shortened(to: 22) + branch + suffix
                let font = NSFont.menuBarFont(ofSize: 0)
                func fits(_ value: String) -> Bool {
                    (value as NSString).size(withAttributes: [.font: font]).width <= width
                }
                if !fits(text) { text = prefix + name.shortened(to: 22) + suffix }
                var limit = min(21, name.count - 1)
                while limit > 2 && !fits(text) {
                    text = prefix + name.shortened(to: limit) + suffix
                    limit -= 1
                }
                if !fits(text) { text = name.shortened(to: 3) + (conflicts > 0 ? " !\(conflicts)" : suffix) }
                help += "\n" + tree.root
            } else {
                let dirty = snapshots.filter { !$0.files.isEmpty }.count
                text = prefix + "\(count) 仓"
                if conflicts > 0 { text += " !\(conflicts)" }
                if failed > 0 { text += " · \(failed) 仓异常" }
                else if snapshots.count != count { text += " …" }
                else { text += " · \(dirty) 仓有改动" }
                help += "\n" + text
            }
        }
        if pinned && conflicts > 0 { text = "固定 " + text }
        return MenuLabel(symbol: icon, title: titleOnly ? "" : text, help: help)
    }
}

@MainActor
enum SystemAction {
    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    static func reveal(_ path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    static func folder(title: String, onChoose: @escaping (String) -> Void) {
        let panel = NSOpenPanel()
        panel.title = title
        panel.prompt = "选择"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        panel.begin { response in
            if response == .OK, let url = panel.url {
                onChoose(url.resolvingSymlinksInPath().path)
            }
        }
    }
}

struct IconButton: View {
    var label: String
    var image: String
    var action: () -> Void
    @State private var hovered = false
    init(_ label: String, _ image: String, action: @escaping () -> Void) {
        self.label = label
        self.image = image
        self.action = action
    }
    var body: some View {
        Button(action: action) {
            Image(systemName: image).font(.system(size: 16, weight: .medium))
                .frame(width: 30, height: 30)
                .background(.primary.opacity(hovered ? 0.08 : 0), in: Circle())
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(label)
        .accessibilityLabel(label)
    }
}

struct ReadIssue: View {
    var message: String
    var last: Date?
    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 4) {
                Text(message).fixedSize(horizontal: false, vertical: true)
                if let last {
                    Text("上次成功读取 · " + last.formatted(date: .abbreviated, time: .standard))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct ChangeCounts: View {
    let value: GitSnapshot
    var body: some View {
        HStack(spacing: 16) {
            if value.conflicts > 0 { count("冲突", value.conflicts, Ink.red) }
            count("已暂存", value.staged, Ink.teal)
            count("未暂存", value.unstaged, Ink.gold)
            count("未跟踪", value.untracked, Ink.blue)
        }
        .lineLimit(1).minimumScaleFactor(0.88)
        .help("按路径统计。部分暂存的文件同时计入已暂存和未暂存。")
    }

    private func count(_ label: String, _ number: Int, _ tone: Color) -> some View {
        HStack(spacing: 6) {
            Circle().fill(tone).frame(width: 7, height: 7)
            Text(label).font(.system(size: 12, weight: .medium)).foregroundStyle(Ink.muted)
            Text("\(number)").font(.system(size: 13, weight: .bold, design: .rounded)).monospacedDigit()
                .foregroundStyle(Ink.main)
        }.accessibilityElement(children: .combine)
    }
}

struct UpstreamLine: View {
    let value: Upstream
    var body: some View {
        Label(value.text, systemImage: "arrow.up.arrow.down")
            .lineLimit(1).truncationMode(.middle)
            .font(.system(size: 13).monospacedDigit()).help(value.text + " · 仅基于本地跟踪记录")
    }
}

struct HashButton: View {
    let commit: Commit
    var pointSize: CGFloat = 12.5
    @State private var copied = false
    var body: some View {
        Button {
            SystemAction.copy(commit.hash)
            copied = true
        } label: {
            Text(copied ? "已复制" : commit.shortHash)
                .font(.system(size: pointSize, weight: .semibold, design: .monospaced))
                .foregroundStyle(copied ? Ink.teal : Ink.blue)
        }.buttonStyle(.plain)
        .help("复制完整哈希 · " + commit.hash)
        .accessibilityLabel("复制提交哈希 " + commit.shortHash)
        .task(id: copied) {
            if copied {
                do { try await Task.sleep(for: .seconds(1.3)) } catch { return }
                copied = false
            }
        }
    }
}

struct RelativeRead: View {
    let date: Date
    var body: some View {
        TimelineView(.periodic(from: date, by: 5)) { current in
            let seconds = max(0, Int(current.date.timeIntervalSince(date)))
            Text(seconds < 5 ? "刚刚读取" : seconds < 60 ? "\(seconds) 秒前读取" :
                    seconds < 3600 ? "\(seconds / 60) 分钟前读取" : "\(seconds / 3600) 小时前读取")
                .help(date.formatted(date: .abbreviated, time: .standard))
        }
    }
}
