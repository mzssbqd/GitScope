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

struct ProjectUsageBar: View {
    @Bindable var usage: UsageBoard
    private var project: TokenGroup? { usage.report?.project }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button { usage.expanded.toggle() } label: {
                    HStack(spacing: 9) {
                        Image(systemName: usage.expanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .bold)).frame(width: 10).foregroundStyle(Ink.muted)
                        Text("项目 Token").fontWeight(.semibold)
                        if let data = project?.measurement {
                            Text("累计").font(Ink.caption).foregroundStyle(Ink.muted)
                            Text(UsageText.value(data.lifetime.total)).fontWeight(.semibold).monospacedDigit()
                            if usage.period != .all {
                                Text(UsageText.value(data.period.total, signed: true))
                                    .fontWeight(.semibold).monospacedDigit().foregroundStyle(Ink.green)
                            }
                        } else if let error = usage.error {
                            Label("暂不可用", systemImage: "exclamationmark.circle").foregroundStyle(Ink.gold).help(error)
                        } else if project != nil {
                            Text("暂无记录").foregroundStyle(Ink.subtle)
                        } else { ProgressView().controlSize(.mini) }
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .accessibilityValue((usage.expanded ? "已展开，" : "已收起，") + UsageText.detail(project?.measurement))
                    .help(usage.error ?? (usage.expanded ? "收起项目用量" : "展开项目用量") +
                          "\n" + UsageText.detail(project?.measurement))
                Spacer(minLength: 4)
                if let project {
                    if usage.report?.incompleteScan == true || project.measurement?.partial == true ||
                        project.measurement?.estimatedBaseline == true {
                        Image(systemName: "exclamationmark.circle").foregroundStyle(Ink.gold)
                            .help("部分用量无法核实\n" + UsageText.detail(project.measurement))
                            .accessibilityLabel("部分用量无法核实")
                    }
                    Text(UsageText.coverage(project)).foregroundStyle(Ink.muted).font(Ink.caption)
                        .help("有记录的会话数 / 本机索引中的关联会话数")
                }
                Picker("统计时段", selection: $usage.period) {
                    ForEach(TokenPeriod.allCases, id: \.self) { period in Text(period.rawValue).tag(period) }
                }.labelsHidden().pickerStyle(.menu).controlSize(.small).fixedSize()
                    .help("按记录时间计算增量")
            }.font(.system(size: 13)).lineLimit(1).frame(height: 40)
            if usage.expanded {
                if let data = project?.measurement {
                    HStack(spacing: 20) {
                        metric("缓存输入", data.period.cached)
                        metric("非缓存输入", data.period.uncached)
                        metric("输出", data.period.output, reasoning: data.period.reasoning)
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("输入缓存率").font(Ink.caption).foregroundStyle(Ink.muted)
                                Spacer(minLength: 4)
                                Text(UsageText.rate(data.period)).monospacedDigit().fontWeight(.semibold)
                            }
                            GeometryReader { size in
                                Capsule().fill(Ink.edge)
                                    .overlay(alignment: .leading) {
                                        Capsule().fill(Ink.branch)
                                            .frame(width: size.size.width * (data.period.cacheRate ?? 0))
                                    }
                            }.frame(height: 5).accessibilityHidden(true)
                        }.frame(maxWidth: .infinity)
                    }.padding(.top, 5).padding(.bottom, 12)
                }
                HStack(spacing: 8) {
                    if project?.measurement != nil {
                        Text("记录范围  " + UsageText.span(project?.measurement))
                    } else {
                        Text(usage.error == nil ? "没有可核对的本机记录" : "会话来源暂不可用")
                    }
                    Spacer(minLength: 0)
                    Text("Token 不等于额度或积分")
                }.font(.system(size: 12)).foregroundStyle(Ink.muted).padding(.bottom, 10)
            }
        }.padding(.horizontal, 18).background(Ink.paper)
    }

    private func metric(_ label: String, _ count: Int64, reasoning: Int64? = nil) -> some View {
        let exact = UsageText.exact(count, reasoning: reasoning)
        return VStack(alignment: .leading, spacing: 4) {
            Text(label).font(Ink.caption).foregroundStyle(Ink.muted)
            Text(UsageText.value(count)).font(.system(size: 17, weight: .semibold)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.74).textSelection(.enabled)
                .accessibilityLabel(exact)
        }.frame(maxWidth: .infinity, alignment: .leading).help(exact)
    }
}

struct WorktreeUsageButton: View {
    let tree: Worktree
    let usage: UsageBoard

    var body: some View {
        if let group = usage.report?.worktrees[tree] {
            let open = usage.openTrees.contains(tree)
            let delta = group.measurement?.period.total
            Button { usage.toggle(tree) } label: {
                HStack(spacing: 6) {
                    Text(UsageText.value(delta, signed: usage.period != .all))
                        .foregroundStyle((delta ?? 0) > 0 ? Ink.accent : Ink.muted)
                        .font(.system(size: 13, weight: .medium)).monospacedDigit()
                        .lineLimit(1).minimumScaleFactor(0.78)
                    Image(systemName: open ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold)).foregroundStyle(Ink.subtle)
                }.frame(minHeight: 30).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel("\(tree.displayName) 的 Token 用量")
                .accessibilityValue((open ? "已展开，" : "已收起，") + UsageText.detail(group.measurement))
                .help(UsageText.coverage(group) + "\n" + UsageText.detail(group.measurement))
        } else { Text("—").foregroundStyle(Ink.subtle) }
    }
}

/// Only expanded worktrees enumerate historical sessions. The status is based on a
/// verified current turn, independently of the time range selected for token counts.
struct WorktreeUsageDetail: View {
    let group: TokenGroup
    let activity: SessionActivity
    let period: TokenPeriod
    let width: CGFloat
    private var numberWidth: CGFloat { min(114, (width - 270) / (period == .all ? 4 : 5)) }

    var body: some View {
        let duplicates = Set(Dictionary(grouping: group.sessions, by: \.session.name)
            .filter { $1.count > 1 }.keys)
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Text(UsageText.coverage(group)).frame(maxWidth: .infinity, alignment: .leading)
                heading("累计")
                if period != .all { heading("时段增量") }
                heading("缓存输入")
                heading("非缓存输入")
                heading("输出")
                Text("缓存率").frame(width: 64, alignment: .trailing)
            }.font(.system(size: 12, weight: .medium)).foregroundStyle(Ink.muted).frame(height: 30)
            Hairline()
            ForEach(group.sessions) { row in
                HStack(spacing: 0) {
                    HStack(spacing: 7) {
                        stateIcon(row)
                        VStack(alignment: .leading, spacing: 2) {
                            let suffix = duplicates.contains(row.session.name) ? " · " + row.id.suffix(6) : ""
                            Text(row.session.name.singleLine + suffix)
                                .font(.system(size: 13, weight: .medium))
                                .truncationMode(.middle).help(row.session.name.singleLine + suffix)
                            Text(row.measurement?.last.map { $0.formatted(date: .numeric, time: .shortened) }
                                 ?? "无记录").font(.system(size: 11.5)).foregroundStyle(Ink.subtle)
                        }.lineLimit(1)
                    }.padding(.trailing, 6).frame(maxWidth: .infinity, alignment: .leading)
                    numbers(row.measurement)
                }.frame(height: 43).help(UsageText.detail(row.measurement))
                Hairline()
            }
            HStack(spacing: 0) {
                Text("工作树合计").frame(maxWidth: .infinity, alignment: .leading)
                numbers(group.measurement)
            }.fontWeight(.semibold).frame(height: 34).help(UsageText.detail(group.measurement))
        }.font(.system(size: 12.5)).monospacedDigit().padding(.horizontal, 18)
            .padding(.bottom, 3).background(Ink.canvas)
    }

    private func heading(_ name: String) -> some View {
        Text(name).frame(width: numberWidth, alignment: .trailing)
    }

    @ViewBuilder private func stateIcon(_ row: SessionTokens) -> some View {
        let archived = row.session.archived
        let active = !archived && activity.running.contains(row.id)
        let label = archived ? "已归档" : active ? "正在运行" : "历史会话"
        Image(systemName: archived ? "archivebox" : active ? "play.circle.fill" : "clock")
            .font(.system(size: 12)).frame(width: 14)
            .foregroundStyle(active ? Ink.green : Ink.subtle).help(label).accessibilityLabel(label)
    }

    @ViewBuilder private func numbers(_ data: TokenMeasurement?) -> some View {
        number("累计", data?.lifetime.total)
        if period != .all { number("时段增量", data?.period.total, delta: true) }
        number("缓存输入", data?.period.cached)
        number("非缓存输入", data?.period.uncached)
        number("输出", data?.period.output, reasoning: data?.period.reasoning)
        Text(data.map { UsageText.rate($0.period) } ?? "—").frame(width: 64, alignment: .trailing)
    }

    private func number(_ label: String, _ count: Int64?, delta: Bool = false, reasoning: Int64? = nil) -> some View {
        let exact = UsageText.exact(count, signed: delta, reasoning: reasoning)
        return Text(UsageText.value(count, signed: delta))
            .foregroundStyle(delta && (count ?? 0) > 0 ? Ink.accent : count == nil ? Ink.subtle : Ink.main)
            .lineLimit(1).minimumScaleFactor(0.72).padding(.leading, 10)
            .frame(width: numberWidth, alignment: .trailing)
            .accessibilityLabel(label).accessibilityValue(exact).help(label + " " + exact)
    }
}
