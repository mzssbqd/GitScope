import SwiftUI

enum UsageText {
    private static let locale = Locale(identifier: "en_US")

    static func value(_ count: Int64?, signed: Bool = false) -> String {
        guard let count else { return "—" }
        guard count != 0 else { return "0" }
        let magnitude = count.magnitude
        // Promote 999.95M at the same boundary where one decimal would show 1000M.
        let billions = magnitude >= 999_950_000
        let scaled = Decimal(count) / (billions ? 1_000_000_000 : 1_000_000)
        // Below a million, retain at least the first nonzero digit for small deltas.
        let places = magnitude >= 1_000_000 ? 1 : max(2, 7 - String(magnitude).count)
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

    static func periodTotal(_ data: TokenMeasurement) -> String {
        let amount = exact(data.period.total)
        return data.lifetime.total == data.period.total ? "时段与累计均为 " + amount : amount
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
    @Bindable var usage: UsageBoard

    var body: some View {
        Menu {
            Picker("统计时段", selection: $usage.period) {
                ForEach(TokenPeriod.allCases, id: \.self) { period in Text(period.rawValue).tag(period) }
            }.pickerStyle(.inline)
        } label: {
            HStack(spacing: 7) {
                Image(systemName: "calendar")
                Text(usage.period.rawValue)
                Image(systemName: "chevron.down").font(.system(size: 10, weight: .bold))
            }.font(.system(size: 14, weight: .semibold)).foregroundStyle(Ink.main)
                .padding(.horizontal, 11).frame(height: 32).workspaceSurface(fill: Ink.canvas, radius: 9)
        }.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("统计时段").accessibilityValue(usage.period.rawValue).help("选择统计时段")
    }
}

struct ProjectUsageBar: View {
    @Bindable var usage: UsageBoard
    let compact: Bool
    let retry: () -> Void
    @State private var showDetails = false
    private var report: TokenReport? { usage.report }
    private var data: TokenMeasurement? { report?.project.measurement }
    private var warning: Bool {
        report?.incompleteScan == true || data?.partial == true || data?.estimatedBaseline == true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 8 : 14) {
            HStack(spacing: 10) {
                Button { usage.expanded.toggle() } label: {
                    HStack(spacing: 9) {
                        Image(systemName: "chart.bar.fill").font(.system(size: 17)).foregroundStyle(Ink.accent)
                        Text("项目 Token").font(.system(size: 18, weight: .bold))
                        Image(systemName: usage.expanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 11, weight: .bold)).foregroundStyle(Ink.muted)
                    }.frame(height: 32).contentShape(Rectangle())
                }.buttonStyle(.plain).help(usage.expanded ? "收起用量图" : "展开用量图")
                    .accessibilityValue(usage.expanded ? "已展开" : "已收起")
                if let report {
                    Button { showDetails.toggle() } label: {
                        Image(systemName: warning ? "exclamationmark.circle.fill" : "info.circle")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(warning ? Ink.gold : Ink.muted)
                            .frame(width: 23, height: 30).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                        .accessibilityLabel(warning ? "部分用量无法核实，查看详情" : "查看统计范围和用量明细")
                        .help(UsageText.coverage(report.project) + " · 查看用量构成")
                        .popover(isPresented: $showDetails) {
                            UsageInfo(group: report.project, period: report.period, incomplete: report.incompleteScan)
                        }
                }
                if !usage.expanded, let data {
                    Text(UsageText.value(data.period.total)).font(.system(size: 19, weight: .bold)).monospacedDigit()
                        .help(UsageText.periodTotal(data))
                }
                Spacer(minLength: 0)
                PeriodMenu(usage: usage)
                if report?.project.sessions.isEmpty == false {
                    Button { usage.detail = .project } label: {
                        HStack(spacing: 7) {
                            Text("用量明细")
                            Image(systemName: "chevron.right").font(.system(size: 11, weight: .bold))
                        }.font(.system(size: 14, weight: .semibold)).foregroundStyle(Ink.accent)
                            .frame(height: 32).padding(.leading, 6).contentShape(Rectangle())
                    }.buttonStyle(.plain).help("按会话查看并筛选工作树")
                }
            }.lineLimit(1)
            if usage.expanded {
                if let report, let data {
                    HStack(spacing: compact ? 18 : 24) {
                        amount(data)
                        TokenHistogram(timeline: report.timeline, compact: compact)
                        if data.period.input > 0 {
                            Button { showDetails = true } label: {
                                CacheRing(counts: data.period, side: compact ? 76 : 94)
                            }.buttonStyle(.plain).help("输入缓存率 · 查看用量构成")
                        }
                    }.padding(.vertical, compact ? 0 : 3)
                } else {
                    HStack(spacing: 10) {
                        if let error = usage.error {
                            Label("用量暂不可用", systemImage: "exclamationmark.circle")
                                .foregroundStyle(Ink.gold).help(error)
                            Button("重试", action: retry).buttonStyle(.link)
                        } else if report == nil {
                            ProgressView().controlSize(.small)
                            Text("正在读取本机用量…")
                        } else {
                            Label("暂无本机用量记录", systemImage: "chart.bar.xaxis")
                        }
                    }.font(.system(size: 15)).foregroundStyle(Ink.muted)
                        .frame(minHeight: report == nil && usage.error == nil ? (compact ? 76 : 100) : 32)
                }
            }
        }.padding(.horizontal, 20).padding(.vertical, compact ? 11 : 16)
            .workspaceSurface()
    }

    private func amount(_ value: TokenMeasurement) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(UsageText.value(value.period.total))
                .font(.system(size: compact ? 30 : 36, weight: .bold, design: .rounded)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.68)
                .help(UsageText.periodTotal(value)).accessibilityLabel(UsageText.periodTotal(value))
            if value.lifetime.total > value.period.total {
                Text("累计 " + UsageText.value(value.lifetime.total))
                    .font(.system(size: 14, weight: .medium)).monospacedDigit()
                    .foregroundStyle(Ink.muted).lineLimit(1).help(UsageText.exact(value.lifetime.total))
            }
        }.frame(width: compact ? 150 : 168, alignment: .leading)
    }
}

struct CacheRing: View {
    let counts: TokenCounts
    let side: CGFloat

    var body: some View {
        let weight = side * 0.086
        ZStack {
            Circle().strokeBorder(Ink.edge, lineWidth: weight)
            Circle().inset(by: weight / 2).trim(from: 0, to: CGFloat(counts.cacheRate ?? 0))
                .stroke(Ink.branch, style: StrokeStyle(lineWidth: weight, lineCap: .butt))
                .rotationEffect(.degrees(-90))
            VStack(spacing: 2) {
                Text(UsageText.rate(counts)).font(.system(size: side * 0.19, weight: .bold, design: .rounded))
                    .monospacedDigit()
                Text("缓存率").foregroundStyle(Ink.muted).font(.system(size: side < 90 ? 12 : 13, weight: .medium))
            }
        }.frame(width: side, height: side)
            .accessibilityElement(children: .ignore).accessibilityLabel("输入缓存率 " + UsageText.rate(counts))
    }
}

/// Hovering a bar replaces the time axis with the interval and its exact total.
private struct TokenHistogram: View {
    let timeline: TokenTimeline
    let compact: Bool
    @State private var hover: Int?
    private var height: CGFloat { compact ? 54 : 70 }
    private var selected: Int? {
        guard let hover, timeline.values.indices.contains(hover) else { return nil }
        return hover
    }
    private var multipleDates: Bool { !Calendar.current.isDate(timeline.start, inSameDayAs: timeline.end) }
    private var datesOnly: Bool { timeline.end.timeIntervalSince(timeline.start) >= 172_800 }

    var body: some View {
        let peak = timeline.values.max() ?? 0
        VStack(spacing: 6) {
            GeometryReader { proxy in
                let step = proxy.size.width / CGFloat(timeline.values.count)
                let width = max(1, min(24, step * 0.68))
                ZStack(alignment: .bottomLeading) {
                    Canvas { context, bounds in
                        for ratio in [0.0, 0.5, 1.0] {
                            var path = Path()
                            let y = (bounds.height - 1) * ratio
                            path.move(to: CGPoint(x: 0, y: y))
                            path.addLine(to: CGPoint(x: bounds.width, y: y))
                            context.stroke(path, with: .color(Ink.edge),
                                           style: StrokeStyle(lineWidth: 1, dash: ratio < 1 ? [3, 4] : []))
                        }
                    }.accessibilityHidden(true)
                    ForEach(timeline.values.indices, id: \.self) { index in
                        let value = timeline.values[index]
                        let fraction = Double(value) / Double(max(peak, 1))
                        let tone = index == selected ? Ink.accent : Ink.chart
                        UnevenRoundedRectangle(topLeadingRadius: 3, topTrailingRadius: 3)
                            .fill(tone.gradient)
                            .frame(width: width, height: value == 0 ? 0 : max(1, height * fraction))
                            .frame(width: step, height: height, alignment: .bottom)
                            .opacity(selected == nil || index == selected ? 1 : 0.45)
                            .offset(x: step * CGFloat(index))
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(interval(index)).accessibilityValue(UsageText.exact(value))
                    }
                }.frame(width: proxy.size.width, height: height, alignment: .bottomLeading)
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let point):
                            let next = min(timeline.values.count - 1, max(0, Int(point.x / max(1, step))))
                            if hover != next { hover = next }
                        case .ended: hover = nil
                        }
                    }
                    .overlay(alignment: .center) {
                        if peak == 0 && selected == nil {
                            Text("这段时间没有新增用量").foregroundStyle(Ink.muted)
                                .font(.system(size: 14)).padding(.horizontal, 7).background(Ink.paper)
                                .allowsHitTesting(false)
                        }
                    }
            }.frame(height: height)
            HStack {
                if let index = selected {
                    Text(interval(index))
                    Spacer(minLength: 4)
                    Text(UsageText.exact(timeline.values[index])).fontWeight(.bold).foregroundStyle(Ink.accent)
                        .layoutPriority(1)
                } else {
                    let first = label(timeline.start)
                    let middle = label(timeline.boundary(timeline.values.count / 2))
                    let last = label(timeline.end)
                    Text(first)
                    Spacer(minLength: 4)
                    if timeline.values.count >= 4 && (!multipleDates || datesOnly) && middle != first && middle != last {
                        Text(middle)
                        Spacer(minLength: 4)
                    }
                    if last != first { Text(last) }
                }
            }.lineLimit(1).font(.system(size: 13, weight: .medium)).monospacedDigit().foregroundStyle(Ink.muted)
        }.accessibilityElement(children: .contain).accessibilityLabel("分时 Token 用量")
    }

    private func interval(_ index: Int) -> String {
        let start = timeline.boundary(index)
        let end = timeline.boundary(index + 1)
        let first = label(start, detailed: true)
        if start == end { return first }
        return first + " – " + label(end, detailed: true, timeOnly: Calendar.current.isDate(start, inSameDayAs: end))
    }

    private func label(_ date: Date, detailed: Bool = false, timeOnly: Bool = false) -> String {
        var format = Date.FormatStyle()
        if multipleDates && !timeOnly {
            if !Calendar.current.isDate(timeline.start, equalTo: timeline.end, toGranularity: .year) {
                format = format.year(.twoDigits)
            }
            format = format.month(.twoDigits).day(.twoDigits)
        }
        if !datesOnly || detailed { format = format.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits) }
        return date.formatted(format)
    }
}
