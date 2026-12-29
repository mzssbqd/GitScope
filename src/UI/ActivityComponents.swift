import SwiftUI

extension ActivityBranch {
    var label: String {
        switch self {
        case .named(let name): name.singleLine
        case .detached: "分离 HEAD"
        case .unknown: "分支待确认"
        }
    }

    var symbol: String {
        switch self {
        case .named: "arrow.triangle.branch"
        case .detached: "point.3.connected.trianglepath.dotted"
        case .unknown: "questionmark.circle"
        }
    }
}

extension SessionLink {
    var label: String {
        switch evidence {
        case .edited: "编辑 \(files.count) 个文件"
        case .command: "运行过命令"
        case .associated: "仅关联"
        }
    }

    var icon: String {
        switch evidence {
        case .edited: "pencil.line"
        case .command: "terminal"
        case .associated: "link"
        }
    }
}

struct Metric: View {
    let value: Int
    var tone = Ink.muted
    var body: some View {
        Text(value.formatted(.number.grouping(.never)))
            .font(.system(size: 12, weight: .semibold, design: .rounded)).monospacedDigit()
            .foregroundStyle(tone).padding(.horizontal, 6).frame(minWidth: 20, minHeight: 19)
            .background(tone.opacity(0.10), in: Capsule()).fixedSize()
    }
}

struct SymbolTile: View {
    let symbol: String
    let tone: Color
    var side: CGFloat = 34

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: side * 0.48, weight: .semibold))
            .foregroundStyle(tone).frame(width: side, height: side)
            .background(tone.opacity(0.10), in: RoundedRectangle(cornerRadius: side * 0.3, style: .continuous))
            .accessibilityHidden(true)
    }
}

struct RunningMark: View {
    var compact = false
    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(Ink.success).frame(width: 7, height: 7)
                .background(Circle().fill(Ink.success.opacity(0.14)).padding(-3))
            if !compact { Text("运行中").font(.system(size: 12, weight: .medium)).foregroundStyle(Ink.green) }
        }.fixedSize().help("这条会话有正在执行的任务，最近 90 秒内有活动")
            .accessibilityElement(children: .ignore).accessibilityLabel("会话运行中")
    }
}

struct ActivityTime: View {
    let date: Date

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            let seconds = max(0, Int(context.date.timeIntervalSince(date)))
            if seconds < 60 { Text("刚刚") }
            else if seconds < 3600 { Text("\(seconds / 60) 分钟前") }
            else if seconds < 86400 { Text("\(seconds / 3600) 小时前") }
            else { Text(date, format: .dateTime.month(.twoDigits).day(.twoDigits)) }
        }.font(.system(size: 12)).monospacedDigit().foregroundStyle(Ink.muted).fixedSize()
            .help(date.formatted(date: .abbreviated, time: .standard))
    }
}

struct EvidenceLabel: View {
    let link: SessionLink
    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: link.icon).font(.system(size: 11.5, weight: .medium))
            Text(link.label)
        }.font(.system(size: 12, weight: .medium)).foregroundStyle(link.files.isEmpty ? Ink.muted : Ink.violet)
            .fixedSize().help(link.files.isEmpty ? "没有可核实的文件编辑记录" : "完成编辑的不同文件数，含已提交的文件")
    }
}

/// The same scale across all rows makes the recent editing pattern comparable.
/// Each bar represents completed file edits, including repeated edits to a path.
struct EditChart: View {
    let totals: [Date: Int]
    var ceiling = 0
    @State private var hovering: Int?

    static var dates: [Date] {
        let calendar = Calendar.current
        let end = calendar.startOfDay(for: Date())
        return (-13...0).compactMap { calendar.date(byAdding: .day, value: $0, to: end) }
    }

    var body: some View {
        let dates = Self.dates
        let maximum = max(1, ceiling, dates.compactMap { totals[$0] }.max() ?? 0)
        HStack(alignment: .bottom, spacing: 3) {
            ForEach(dates.indices, id: \.self) { index in
                let count = totals[dates[index], default: 0]
                let height = count == 0 ? 3.0 : max(5, 28 * Double(count) / Double(maximum))
                let day = dates[index].formatted(.dateTime.month().day())
                VStack(spacing: 0) {
                    Spacer(minLength: 0)
                    Capsule().fill((count == 0 ? Ink.edge : hovering == index ? Ink.violet : Ink.glow).gradient)
                        .frame(width: 5, height: height)
                }.frame(width: 5, height: 28).contentShape(Rectangle())
                    .onHover { hovering = $0 ? index : nil }
                    .help("\(day) · \(count) 次文件编辑")
            }
        }.accessibilityElement(children: .ignore)
            .accessibilityLabel("近 14 天有 \(dates.reduce(0) { $0 + totals[$1, default: 0] }) 次文件编辑")
    }
}

struct ActivityNotice: View {
    let board: ActivityBoard
    let retry: () -> Void

    var body: some View {
        if let error = board.inventoryError ?? board.sessionError {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.circle").foregroundStyle(Ink.gold)
                Text(error).lineLimit(2).help(error)
                Button("重试", action: retry).buttonStyle(.plain).foregroundStyle(Ink.accent)
                Spacer(minLength: 0)
            }.foregroundStyle(Ink.muted).font(Ink.caption)
        } else if !board.activity.historyAvailable {
            Label("编辑记录不可用，仅显示会话关联", systemImage: "info.circle")
                .font(Ink.caption).foregroundStyle(Ink.gold)
        } else if board.activity.limited {
            Label("仅显示近期记录", systemImage: "clock")
                .font(Ink.caption).foregroundStyle(Ink.muted).help("最多 128 条会话，每条取最近 4,096 项活动")
        }
    }
}
