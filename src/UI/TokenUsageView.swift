import SwiftUI

enum UsageText {
    private static let locale = Locale(identifier: "en_US")

    static func value(_ count: Int64?, signed: Bool = false) -> String {
        guard let count else { return "—" }
        let magnitude = count.magnitude
        // An exact count is shorter than displaying 0.0009M and keeps tiny increments distinct.
        if magnitude < 10_000 { return exact(count, signed: signed) }
        let billions = magnitude >= 999_950_000
        let scaled = Decimal(count) / (billions ? 1_000_000_000 : 1_000_000)
        let places = magnitude >= 1_000_000 ? 1 : 2
        let number = scaled.formatted(.number.locale(locale).grouping(.never)
            .precision(.fractionLength(0...places)).rounded(rule: .toNearestOrAwayFromZero))
        return (signed && count > 0 ? "+" : "") + number + (billions ? "B" : "M")
    }

    static func exact(_ count: Int64?, signed: Bool = false, reasoning: Int64? = nil) -> String {
        guard let count else { return "无记录" }
        var text = (signed && count > 0 ? "+" : "") + count.formatted(.number.locale(locale))
        if let reasoning { text += " · 其中推理输出 " + reasoning.formatted(.number.locale(locale)) }
        return text
    }

    static func rate(_ count: TokenCounts) -> String {
        count.cacheRate.map { $0.formatted(.percent.precision(.fractionLength(0...1))) } ?? "—"
    }

    static func span(_ value: TokenMeasurement?) -> String {
        guard let start = value?.first, let end = value?.last else { return "没有用量记录" }
        var format = Date.FormatStyle().month(.twoDigits).day(.twoDigits).hour(.twoDigits(amPM: .omitted)).minute(.twoDigits)
        if !Calendar.current.isDate(start, equalTo: Date(), toGranularity: .year) { format = format.year() }
        let first = start.formatted(format)
        let last = end.formatted(format)
        return first == last ? last : first + " – " + last
    }

    static func detail(_ value: TokenMeasurement?) -> String {
        guard let value else { return "没有可核对的本机记录" }
        let range = value.period
        var lines = ["记录范围  " + span(value), "累计 \(Self.exact(value.lifetime.total)) · 时段增量 \(Self.exact(range.total, signed: true))",
                     "缓存输入 \(Self.exact(range.cached)) · 非缓存输入 \(Self.exact(range.uncached))",
                     "输出 \(Self.exact(range.output)) · 其中推理 \(Self.exact(range.reasoning))",
                     "缓存占输入 \(rate(range))"]
        if value.resets > 0 { lines.append("计数重置 \(value.resets) 次，已分段累计") }
        if value.estimatedBaseline { lines.append("派生会话仅计首条记录后的增长") }
        if value.partial { lines.append("部分记录缺失或无效") }
        return lines.joined(separator: "\n")
    }

    static func coverage(_ group: TokenGroup) -> String {
        "覆盖 \(group.covered)/\(group.sessions.count) 个会话"
    }
}

struct PeriodMenu: View {
    let usage: UsageBoard
    private var name: String {
        guard let day = usage.selection?.day, let report = usage.report else { return usage.period.rawValue }
        return UsageText.day(day, report.dates.calendar, year: true)
    }

    var body: some View {
        Menu {
            ForEach(TokenPeriod.allCases, id: \.self) { period in
                Button {
                    usage.clearSelection()
                    usage.period = period
                } label: {
                    if usage.selection?.day == nil && usage.period == period {
                        Label(period.rawValue, systemImage: "checkmark")
                    } else { Text(period.rawValue) }
                }
            }
        } label: {
            HStack(spacing: 7) {
                Image(systemName: "calendar")
                Text(name)
                Image(systemName: "chevron.down").font(.system(size: 10, weight: .bold))
            }.font(.system(size: 14, weight: .semibold)).foregroundStyle(Ink.main)
                .padding(.horizontal, 11).frame(height: 32)
        }.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("统计时段").accessibilityValue(name).help("选择统计时段")
    }
}

struct UsageLayout {
    let inset: CGFloat
    let header: CGFloat
    let trend: CGFloat
    let heatmap: CGFloat
    let gap: CGFloat
    let details: CGFloat

    static func columnGap(_ width: CGFloat) -> CGFloat { min(64, max(24, width * 0.055)) }

    static func rankingRows(available: CGFloat, size: ReadingSize) -> (count: Int, height: CGFloat) {
        let space = max(1, available - 39)
        let minimum = size.treeText + 20
        let count = min(UsageRanking.previewLimit, max(1, Int(space / minimum)))
        return (count, min(64, floor(space / CGFloat(count))))
    }

    init(_ size: CGSize) {
        inset = size.width < 820 ? 18 : 26
        header = size.height < 515 ? 47 : 59
        gap = size.height < 515 ? 8 : 14
        trend = min(144, max(66, floor(size.height * 0.16)))
        heatmap = min(295, max(163, floor(size.height * 0.34)))
        details = max(145, size.height - header - trend - heatmap - gap * 2 - 1)
    }
}

struct TokenUsageView: View {
    let board: ActivityBoard
    let preferences: Preferences
    let retry: () -> Void
    private var usage: UsageBoard { board.usage }
    private var size: ReadingSize { preferences.readingSize }
    @State private var info = false

    var body: some View {
        GeometryReader { proxy in
            let layout = UsageLayout(proxy.size)
            let overflow = layout.details + layout.trend + layout.heatmap + layout.header + 2 * layout.gap > proxy.size.height
            Group {
                if overflow {
                    ScrollView { content(layout) }
                } else {
                    content(layout)
                }
            }
            .padding(.horizontal, layout.inset)
            .frame(maxWidth: 1320, maxHeight: .infinity, alignment: .top)
            .frame(maxWidth: .infinity)
        }.background(Ink.paper)
    }

    private func content(_ layout: UsageLayout) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            header.frame(height: layout.header)
            if let report = usage.report, let group = usage.group, group.measurement != nil {
                TokenPlots(usage: usage, report: report, group: group, size: size,
                           trendHeight: layout.trend, mapHeight: layout.heatmap).id(report.period)
                Spacer().frame(height: layout.gap)
                Hairline()
                SessionUsageView(board: board, report: report, group: group, size: size)
                    .frame(height: layout.details).padding(.vertical, layout.gap / 2)
            } else {
                empty.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text(usage.tree == nil ? "项目 Token" : "工作树 Token")
                .font(.system(size: size.treeTitle + 4, weight: .bold)).fixedSize()
            if let report = usage.report, let group = usage.group {
                let warning = report.incompleteScan || group.measurement?.partial == true ||
                    group.measurement?.estimatedBaseline == true
                Button { info = true } label: {
                    Image(systemName: warning ? "exclamationmark.circle.fill" : "info.circle")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(warning ? Ink.gold : Ink.muted)
                        .frame(width: 26, height: 32).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel("统计范围与精确用量")
                    .help(UsageText.coverage(group) + " · 查看精确用量")
                    .popover(isPresented: $info) {
                        UsageInfo(title: usage.tree.map(board.title) ?? "项目用量",
                                  data: group.measurement(in: usage.selection), group: group,
                                  incomplete: report.incompleteScan, range: usage.selection.map(report.describe) ?? report.period.rawValue)
                    }
            }
            Spacer(minLength: 8)
            scope
            PeriodMenu(usage: usage)
            if usage.selection != nil {
                IconButton("清除时段筛选 Esc", "xmark.circle.fill") { usage.clearSelection() }
                    .foregroundStyle(Ink.accent)
            }
            ReadingMenu(preferences: preferences)
        }
    }

    private var scope: some View {
        let name = usage.tree.map(board.title) ?? "全部工作树"
        return Menu {
            Button { usage.showProject() } label: {
                if usage.tree == nil { Label("全部工作树", systemImage: "checkmark") }
                else { Text("全部工作树") }
            }
            Divider()
            ForEach(board.trees) { tree in
                Button { usage.open(tree) } label: {
                    if usage.tree == tree { Label(board.title(tree), systemImage: "checkmark") }
                    else { Text(board.title(tree)) }
                }.help(tree.root)
            }
        } label: {
            HStack(spacing: 7) {
                Image(systemName: "arrow.triangle.branch")
                Text(name).lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.down").font(.system(size: 10, weight: .bold))
            }.font(.system(size: 14, weight: .semibold)).foregroundStyle(usage.tree == nil ? Ink.main : Ink.accent)
                .frame(height: 32)
        }.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).frame(maxWidth: 260, alignment: .trailing)
            .accessibilityLabel("统计工作树").accessibilityValue(name).help(name)
    }

    @ViewBuilder private var empty: some View {
        VStack(spacing: 13) {
            if let error = board.inventoryError ?? usage.error {
                Image(systemName: "exclamationmark.circle").font(.system(size: 32)).foregroundStyle(Ink.gold)
                Text("暂时无法读取用量").font(.system(size: 19, weight: .bold))
                Text(error).multilineTextAlignment(.center).frame(maxWidth: 380)
                Button("重试", action: retry).buttonStyle(ScopeButtonStyle())
            } else if !board.loading && board.trees.isEmpty || usage.report != nil {
                Image(systemName: "chart.bar.xaxis").font(.system(size: 34))
                Text(usage.group?.sessions.isEmpty != false ? "暂无关联会话" : "暂无本机 Token 记录")
                    .font(.system(size: 19, weight: .bold)).foregroundStyle(Ink.main)
                if usage.tree != nil {
                    Button("查看全部工作树") { usage.showProject() }.buttonStyle(.link)
                } else {
                    Button("重新读取", action: retry).buttonStyle(.link)
                }
            } else {
                ProgressView().controlSize(.small)
                Text("正在读取本机用量…")
            }
        }.font(.system(size: 15)).foregroundStyle(Ink.muted)
    }
}

struct UsageInfo: View {
    let title: String
    let data: TokenMeasurement?
    var group: TokenGroup?
    let incomplete: Bool
    let range: String

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            Text(title).font(.system(size: 18, weight: .bold)).lineLimit(2).truncationMode(.middle)
            Text(range).font(.system(size: 15, weight: .medium))
            if let group { Text(UsageText.coverage(group)).foregroundStyle(Ink.muted) }
            if let data {
                Text(UsageText.detail(data)).lineSpacing(5).textSelection(.enabled)
                Button("复制精确用量") { SystemAction.copy(range + "\n" + UsageText.detail(data)) }.buttonStyle(.link)
            } else {
                Text("没有可核对的本机记录")
            }
            if incomplete {
                Label("部分日志未能读取", systemImage: "exclamationmark.triangle").foregroundStyle(Ink.gold)
            }
            Text("按编辑路径和命令执行目录估算各工作树的用量。派生会话扣除继承用量。Token 用量不代表账户额度或积分。")
                .foregroundStyle(Ink.muted)
        }.font(.system(size: 14)).fixedSize(horizontal: false, vertical: true)
            .padding(19).frame(width: 376, alignment: .leading).foregroundStyle(Ink.main).background(Ink.paper)
    }
}
