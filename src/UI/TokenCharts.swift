import SwiftUI

extension UsageText {
    static func clock(_ date: Date, _ calendar: Calendar) -> String {
        let c = calendar.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
    }

    static func day(_ date: Date, _ calendar: Calendar, year: Bool = false) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return (year ? "\(c.year ?? 0)/" : "") + "\(c.month ?? 0)/\(c.day ?? 0)"
    }
}

extension TokenReport {
    func describe(_ slice: TokenSlice) -> String {
        let calendar = dates.calendar
        switch slice {
        case .day(let date):
            return UsageText.day(date, calendar, year: true) + " " + CalendarGrid.weekdays[dates.weekday(date)]
        case .hour(let date, let index):
            let first = date.addingTimeInterval(Double(index) * 3600)
            let last = first.addingTimeInterval(3600)
            let span = UsageText.clock(first, calendar) + "–" + UsageText.clock(last, calendar)
            return UsageText.day(date, calendar) + " " + span
        case .interval(let index):
            let first = timeline.boundary(index)
            let last = timeline.boundary(index + 1)
            if period == .month || period == .week {
                return UsageText.day(first, calendar) + " " + CalendarGrid.weekdays[dates.weekday(first)]
            }
            let different = !calendar.isDate(first, inSameDayAs: last)
            let year = !calendar.isDate(first, equalTo: last, toGranularity: .year)
            let prefix = period == .all || period == .day ? UsageText.day(first, calendar, year: year) + " " : ""
            let suffix = different ? UsageText.day(last, calendar, year: year) + " " : ""
            return prefix + UsageText.clock(first, calendar) + "–" + suffix + UsageText.clock(last, calendar)
        }
    }
}

/// The same square bounds are used to draw dates and to find them under the pointer.
/// Months keep their own partial first and last weeks, with a gutter between months.
struct CalendarGrid {
    static let weekdays = ["周一", "周二", "周三", "周四", "周五", "周六", "周日"]
    static let ramp = [Color(nsColor: .scope(0xe9edf4, 0x343d4b)),
                       Color(nsColor: .scope(0xbfd9ff, 0x324f81)),
                       Color(nsColor: .scope(0x87b3fc, 0x406bb1)),
                       Color(nsColor: .scope(0x5188f4, 0x578eea)),
                       Color(nsColor: .scope(0x2b5cd9, 0x85b5ff)),
                       Color(nsColor: .scope(0x183b99, 0xbfdaff))]
    struct Mark: Identifiable {
        let id: Date
        let rect: CGRect
    }
    struct Month {
        let name: String
        let x: CGFloat
    }

    let months: [Month]
    let marks: [Mark]
    let step: CGFloat
    let top: CGFloat

    init(dates: TokenCalendar, offset: Int, size: CGSize) {
        let left: CGFloat = 38
        let labelHeight: CGFloat = 26
        let available = max(1, size.width - left)
        let target = min(24, max(12, (size.height - labelHeight) / 7))
        let count = 3
        let firsts = dates.months(endingAt: offset, count: count)
        let calendar = dates.calendar
        let blocks = firsts.map { dates.days(inMonth: $0) }
        let weeks = blocks.map { days in
            (days.count + (days.first.map(dates.weekday) ?? 0) + 6) / 7
        }
        let width = CGFloat(weeks.reduce(0, +))
        let pitch = min(target, available / (width + CGFloat(count - 1) * 0.9))
        let gap = max(0, (available - width * pitch) / CGFloat(max(1, count - 1)))
        let padding = max(1, (pitch * 0.09).rounded(.toNearestOrAwayFromZero))
        step = pitch
        top = labelHeight + max(0, (size.height - labelHeight - 7 * pitch) / 2)
        var cells: [Mark] = []
        var labels: [Month] = []
        var x = left
        for (n, days) in blocks.enumerated() {
            guard let first = days.first else { continue }
            let month = calendar.component(.month, from: first)
            let sameYear = calendar.isDate(first, equalTo: dates.now, toGranularity: .year)
            let name = n == 0 && !sameYear || month == 1 ?
                "\(calendar.component(.year, from: first))/\(month)" : "\(month) 月"
            labels.append(Month(name: name, x: x + padding))
            let start = dates.weekday(first)
            for (day, date) in days.enumerated() where date <= dates.now {
                let column = (start + day) / 7
                let row = (start + day) % 7
                let box = CGRect(x: x + CGFloat(column) * pitch, y: top + CGFloat(row) * pitch,
                                 width: pitch, height: pitch)
                cells.append(Mark(id: date, rect: box.insetBy(dx: padding, dy: padding)))
            }
            x += CGFloat(weeks[n]) * pitch + gap
        }
        self.months = labels
        marks = cells
    }

    func hit(_ point: CGPoint) -> Date? {
        marks.first { $0.rect.insetBy(dx: -1, dy: -1).contains(point) }?.id
    }

    static func level(_ value: Int64, peak: Int64) -> Int {
        guard value > 0, peak > 0 else { return 0 }
        return min(5, max(1, Int(ceil(5 * sqrt(Double(value) / Double(peak))))))
    }
}

struct TokenPlots: View {
    let usage: UsageBoard
    let report: TokenReport
    let group: TokenGroup
    let size: ReadingSize
    let trendHeight: CGFloat
    let mapHeight: CGFloat
    @State private var offset = 0
    private var day: Date? { usage.selection?.day }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 24) {
                amount
                TokenTrend(usage: usage, report: report, group: group)
            }.frame(height: trendHeight)
            GeometryReader { proxy in
                let header: CGFloat = mapHeight < 180 ? 36 : 48
                let dates = report.dates
                let gap = UsageLayout.columnGap(proxy.size.width)
                let width = floor((proxy.size.width - gap) / 2)
                let grid = CalendarGrid(dates: dates, offset: offset, size: CGSize(width: width, height: mapHeight - header))
                HStack(alignment: .top, spacing: gap) {
                    VStack(alignment: .leading, spacing: 0) {
                        heading(grid).frame(height: header)
                        CalendarPlot(grid: grid, report: report, group: group, usage: usage)
                    }.frame(width: width)
                    if let first = grid.marks.first?.id, let last = grid.marks.last?.id {
                        VStack(alignment: .leading, spacing: 0) {
                            Text("活跃时段").font(.system(size: size.treeTitle, weight: .bold))
                                .frame(height: header).help("日历内各小时的累计用量")
                            HourProfile(values: group.distribution.timeOfDay(in: dates.calendar, days: first...last))
                        }
                    }
                }
            }.frame(height: mapHeight)
        }.onChange(of: usage.tree) { _, _ in
            if day == nil { offset = 0 }
        }
    }

    private var amount: some View {
        let slice = day.map(TokenSlice.day)
        let value = group.counts(in: slice)?.total
        return Text(UsageText.value(value))
            .font(.system(size: min(54, trendHeight * 0.52), weight: .bold, design: .rounded))
            .monospacedDigit().lineLimit(1).minimumScaleFactor(0.58)
            .frame(width: min(201, max(150, trendHeight * 1.9)), alignment: .leading)
            .padding(.bottom, 16)
            .help(UsageText.exact(value) + " Token").accessibilityLabel(UsageText.exact(value) + " Token")
    }

    private func heading(_ grid: CalendarGrid) -> some View {
        let earliest = group.measurement?.first ?? report.asOf
        let previous = (grid.marks.first?.id ?? report.asOf) > earliest
        return HStack(spacing: 10) {
            Text("用量日历").font(.system(size: size.treeTitle, weight: .bold)).fixedSize()
            Spacer(minLength: 2)
            if previous || offset != 0 {
                HStack(spacing: 0) {
                    IconButton("更早的月份", "chevron.left") {
                        offset -= grid.months.count
                        usage.clearSelection()
                    }.disabled(!previous)
                    IconButton("更近的月份", "chevron.right") {
                        offset = min(0, offset + grid.months.count)
                        usage.clearSelection()
                    }.disabled(offset == 0)
                }.foregroundStyle(Ink.muted)
            }
        }.lineLimit(1)
    }
}

private struct CalendarPlot: View {
    let grid: CalendarGrid
    let report: TokenReport
    let group: TokenGroup
    let usage: UsageBoard
    @State private var hovering: TokenSlice?
    @FocusState private var focused: Bool
    @State private var index = 0

    var body: some View {
        let selected = usage.selection?.day
        let pointed = hovering?.day
        let values = grid.marks.map { group.distribution[.day($0.id)].total }
        let peak = values.max() ?? 0
        Canvas { context, _ in
            let font = Font.system(size: grid.step < 16 ? 12 : 13, weight: .medium)
            for row in [0, 2, 4, 6] {
                let text = Text(CalendarGrid.weekdays[row]).font(font).foregroundStyle(Ink.muted)
                context.draw(text, at: CGPoint(x: 0, y: grid.top + grid.step * (CGFloat(row) + 0.5)), anchor: .leading)
            }
            for month in grid.months {
                context.draw(Text(month.name).font(font).foregroundStyle(Ink.muted),
                             at: CGPoint(x: month.x, y: grid.top - 13), anchor: .leading)
            }
            for (index, mark) in grid.marks.enumerated() {
                let color = CalendarGrid.ramp[CalendarGrid.level(values[index], peak: peak)]
                let shape = Path(roundedRect: mark.rect, cornerRadius: min(3.5, grid.step * 0.17))
                context.fill(shape, with: .color(color))
                if mark.id == selected || mark.id == pointed {
                    context.stroke(shape, with: .color(Ink.main), lineWidth: mark.id == selected ? 2 : 1.2)
                }
            }
        }.contentShape(Rectangle())
        .overlay {
            if let date = hovering?.day, let cell = grid.marks.first(where: { $0.id == date }) {
                PlotHint(label: report.describe(.day(date)), total: group.distribution[.day(date)].total,
                         point: CGPoint(x: cell.rect.midX, y: cell.rect.minY))
            }
        }
        .onContinuousHover { phase in
            switch phase {
            case .active(let point):
                let next = grid.hit(point).map(TokenSlice.day)
                if hovering != next { hovering = next }
            case .ended: hovering = nil
            }
        }
        .onTapGesture { point in
            if let date = grid.hit(point) { usage.toggle(.day(date)) }
        }
        .focusable().focused($focused)
        .onChange(of: focused) { _, active in
            if active {
                index = grid.marks.firstIndex(where: { $0.id == selected }) ?? grid.marks.count - 1
                if grid.marks.indices.contains(index) { hovering = .day(grid.marks[index].id) }
            } else { hovering = nil }
        }
        .onMoveCommand { direction in
            guard !grid.marks.isEmpty else { return }
            switch direction {
            case .left: index -= 7
            case .right: index += 7
            case .up: index -= 1
            case .down: index += 1
            default: break
            }
            index = max(0, min(grid.marks.count - 1, index))
            hovering = .day(grid.marks[index].id)
        }
        .onKeyPress(.return) {
            guard grid.marks.indices.contains(index) else { return .ignored }
            usage.toggle(.day(grid.marks[index].id))
            return .handled
        }
        .accessibilityElement(children: .contain).accessibilityLabel("每日 Token 用量热力图")
        .accessibilityChildren {
            ForEach(grid.marks.indices.filter { values[$0] > 0 }, id: \.self) { i in
                let date = grid.marks[i].id
                Button(report.describe(.day(date))) { usage.toggle(.day(date)) }
                    .accessibilityValue(UsageText.exact(values[i]))
                    .accessibilityAddTraits(selected == date ? .isSelected : [])
            }
        }
    }
}

private struct TokenTrend: View {
    let usage: UsageBoard
    let report: TokenReport
    let group: TokenGroup
    @State private var hovering: TokenSlice?
    @FocusState private var focused: Bool
    @State private var index = 0
    private var day: Date? { usage.selection?.day }

    var body: some View {
        let hours = day.map(report.dates.hours) ?? []
        let intervals = report.visibleIntervals(for: group)
        let count = hours.isEmpty ? intervals.count : hours.count
        let selectedDay = day
        let key: (Int) -> TokenSlice = { i in
            selectedDay.map { .hour($0, i) } ?? .interval(intervals.lowerBound + i)
        }
        let values = (0..<count).map { group.distribution[key($0)].total }
        let peak = max(1, values.max() ?? 0)
        let selection = usage.selection
        let hover = hovering
        GeometryReader { proxy in
            let step = proxy.size.width / CGFloat(count)
            let height = max(1, proxy.size.height - 24)
            Canvas { context, bounds in
                for ratio in [0.0, 0.5, 1.0] {
                    var path = Path()
                    let y = 0.5 + (height - 1) * ratio
                    path.move(to: CGPoint(x: 0, y: y))
                    path.addLine(to: CGPoint(x: bounds.width, y: y))
                    context.stroke(path, with: .color(Ink.edge),
                                   style: StrokeStyle(lineWidth: 1, dash: ratio < 1 ? [3, 4] : []))
                }
                for i in values.indices {
                    let rect = CGRect(x: CGFloat(i) * step, y: 0, width: step, height: height)
                    let value = values[i]
                    let selected = key(i) == selection
                    let pointed = key(i) == hover
                    let length = value == 0 ? 0 : max(2, height * CGFloat(value) / CGFloat(peak))
                    let width = min(42, step * 0.63)
                    let bar = CGRect(x: rect.midX - width / 2, y: height - length, width: width, height: length)
                    if selected || pointed {
                        context.fill(Path(roundedRect: rect, cornerRadius: 4), with: .color(Ink.highlight))
                    }
                    if length > 0 {
                        let path = UnevenRoundedRectangle(topLeadingRadius: 4, topTrailingRadius: 4).path(in: bar)
                        context.fill(path, with: .color(selected || pointed ? Ink.accent : Ink.chart))
                    }
                    if selected {
                        context.fill(Path(CGRect(x: rect.minX, y: height - 2, width: step, height: 2)),
                                     with: .color(Ink.accent))
                    }
                }
                for i in ticks(count, width: bounds.width, hourly: hours.count == 24) {
                    let name = axis(hours.isEmpty ? report.timeline.boundary(intervals.lowerBound + i) : hours[i])
                    let text = context.resolve(Text(name).font(.system(size: 13, weight: .medium))
                        .monospacedDigit().foregroundStyle(Ink.muted))
                    let half = text.measure(in: bounds).width / 2
                    let x = min(bounds.width - half, max(half, step * (CGFloat(i) + 0.5)))
                    context.draw(text, at: CGPoint(x: x, y: height + 15))
                }
            }
            .contentShape(Rectangle())
            .overlay {
                if let hover, let i = values.indices.first(where: { key($0) == hover }) {
                    let y = height * (1 - CGFloat(values[i]) / CGFloat(peak))
                    PlotHint(label: report.describe(hover), total: values[i],
                             point: CGPoint(x: step * (CGFloat(i) + 0.5), y: max(16, y)))
                }
            }
            .onContinuousHover { phase in
                switch phase {
                case .active(let point):
                    let next = key(min(count - 1, max(0, Int(point.x / max(1, step)))))
                    if hovering != next { hovering = next }
                case .ended: hovering = nil
                }
            }
            .onTapGesture { point in
                let i = Int(point.x / max(1, step))
                if values.indices.contains(i) { usage.toggle(key(i)) }
            }
            .focusable().focused($focused)
            .onChange(of: focused) { _, active in
                if active {
                    index = values.indices.first(where: { key($0) == selection }) ?? values.firstIndex(of: peak) ?? 0
                    hovering = key(index)
                } else if hovering == key(index) { hovering = nil }
            }
            .onMoveCommand { direction in
                if direction == .left { index -= 1 }
                if direction == .right { index += 1 }
                index = max(0, min(count - 1, index))
                hovering = key(index)
            }
            .onKeyPress(.return) {
                guard values.indices.contains(index) else { return .ignored }
                usage.toggle(key(index))
                return .handled
            }
            .accessibilityElement(children: .contain).accessibilityLabel("分时 Token 用量")
            .accessibilityChildren {
                ForEach(values.indices.filter { values[$0] > 0 }, id: \.self) { i in
                    Button(report.describe(key(i))) { usage.toggle(key(i)) }
                        .accessibilityValue(UsageText.exact(values[i]))
                        .accessibilityAddTraits(selection == key(i) ? .isSelected : [])
                }
            }
        }
    }

    private func ticks(_ count: Int, width: CGFloat, hourly: Bool) -> [Int] {
        if hourly { return [0, 6, 12, 18, 23] }
        if count == 1 { return [0] }
        let steps = max(1, min(4, count - 1, Int(width / 150)))
        return (0...steps).map { Int((Double(count - 1) * Double($0) / Double(steps)).rounded()) }
    }

    private func axis(_ date: Date) -> String {
        let calendar = report.dates.calendar
        let days = report.period == .month || report.period == .week ||
            (report.period == .all && report.timeline.end.timeIntervalSince(report.timeline.start) > 86400)
        if day == nil && days {
            let year = !calendar.isDate(report.timeline.start, equalTo: report.timeline.end, toGranularity: .year)
            return UsageText.day(date, calendar, year: year)
        }
        return UsageText.clock(date, calendar)
    }
}

/// The callout belongs to a single mark. Moving across the plot never shifts its titles or axes.
private struct PlotHint: View {
    let label: String
    let total: Int64
    let point: CGPoint
    @State private var visible = false
    @Environment(\.controlActiveState) private var active

    var body: some View {
        GeometryReader { proxy in
            VStack(spacing: 3) {
                Text(label).font(.system(size: 14, weight: .medium))
                Text(UsageText.exact(total) + " Token").font(.system(size: 15, weight: .bold))
            }.monospacedDigit().lineLimit(1).minimumScaleFactor(0.75)
                .frame(width: 197).padding(.vertical, 8)
                .foregroundStyle(Ink.paper).background(Ink.main, in: RoundedRectangle(cornerRadius: 8))
                .position(x: min(proxy.size.width - 99, max(99, point.x)), y: point.y - 39)
                .opacity(visible && active != .inactive ? 1 : 0)
        }.allowsHitTesting(false).accessibilityHidden(true)
            .task {
                do { try await Task.sleep(for: .milliseconds(220)) } catch { return }
                visible = true
            }
    }
}

/// Each point sums an hour of local time across the visible calendar months.
private struct HourProfile: View {
    let values: [Int64]
    @State private var hour: Int?

    var body: some View {
        let peak = max(1, values.max() ?? 0)
        GeometryReader { proxy in
            let width = proxy.size.width
            let step = width / 24
            let height = max(1, proxy.size.height - 33)
            let points = values.indices.map {
                CGPoint(x: (CGFloat($0) + 0.5) * step, y: 6 + height * (1 - CGFloat(values[$0]) / CGFloat(peak)))
            }
            Canvas { context, _ in
                guard let first = points.first, let last = points.last else { return }
                let bottom = height + 6
                var line = Path()
                line.move(to: CGPoint(x: 0, y: first.y))
                line.addLine(to: first)
                // Horizontal tangents keep the curve inside the measured range.
                for i in 1..<points.count {
                    let a = points[i - 1], b = points[i]
                    let dx = step * 0.38
                    line.addCurve(to: b, control1: CGPoint(x: a.x + dx, y: a.y),
                                  control2: CGPoint(x: b.x - dx, y: b.y))
                }
                line.addLine(to: CGPoint(x: width, y: last.y))
                var fill = line
                fill.addLine(to: CGPoint(x: width, y: bottom))
                fill.addLine(to: CGPoint(x: 0, y: bottom))
                fill.closeSubpath()
                context.fill(fill, with: .linearGradient(Gradient(colors: [Ink.chart.opacity(0.26), Ink.chart.opacity(0.02)]),
                                                         startPoint: .zero, endPoint: CGPoint(x: 0, y: bottom)))
                context.stroke(line, with: .color(Ink.chart), lineWidth: 2.5)
                for i in [0, 6, 12, 18, 24] {
                    let text = Text("\(i) 时").font(.system(size: 13, weight: .medium)).foregroundStyle(Ink.muted)
                    context.draw(text, at: CGPoint(x: CGFloat(i) * step, y: bottom + 17),
                                 anchor: i == 0 ? .leading : i == 24 ? .trailing : .center)
                }
                if let hour {
                    let p = points[hour]
                    context.fill(Path(ellipseIn: CGRect(x: p.x - 4, y: p.y - 4, width: 8, height: 8)),
                                 with: .color(Ink.accent))
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let point): hour = min(23, max(0, Int(point.x / max(1, step))))
                case .ended: hour = nil
                }
            }
            .overlay {
                if let hour {
                    PlotHint(label: String(format: "%02d:00–%02d:00", hour, hour + 1),
                             total: values[hour], point: points[hour])
                }
            }
            .accessibilityElement(children: .contain).accessibilityLabel("日历内各小时的用量")
            .accessibilityChildren {
                ForEach(values.indices.filter { values[$0] > 0 }, id: \.self) { i in
                    Text("\(i) 时").accessibilityValue(UsageText.exact(values[i]))
                }
            }
        }
    }
}
