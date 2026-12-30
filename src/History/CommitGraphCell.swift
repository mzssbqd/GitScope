import SwiftUI

/// Every row uses the same column positions, even when long branch names compete
/// with dates and author names. Reserve the text column before laying out labels.
struct HistoryColumns {
    static let visibleLanes = 8
    let spacing: CGFloat
    let graphWidth: CGFloat
    let separateRefs: Bool
    let shortDate: Bool
    let available: CGFloat
    let usesColumns: Bool
    let authorWidth: CGFloat
    let hashWidth: CGFloat
    let timeWidth: CGFloat

    init(width: CGFloat, lanes: Int, size: ReadingSize) {
        let scale = size.title / 16
        let gaps = CGFloat(max(0, min(lanes - 1, Self.visibleLanes)))
        // Row margins, two gaps, chevron and the graph's inset on each side.
        let room = max(0, width - 70 - 30)
        spacing = max(16 * scale, min(21 * scale, floor((room - 322 * scale) / max(1, gaps))))
        graphWidth = 30 + spacing * gaps
        available = max(0, room - spacing * gaps)
        separateRefs = available < 505 * scale
        shortDate = available < 405 * scale
        usesColumns = available >= 664 * scale
        authorWidth = min(152 * scale, max(78 * scale, floor(available * 0.126)))
        hashWidth = ceil(70 * scale)
        timeWidth = ceil(119 * scale)
    }
}

struct CommitGraphCell: View {
    let row: CommitGraphRow
    var isHead = false
    var expanded = false
    let scale: CGFloat
    let columns: HistoryColumns

    // The extra slot shows a clipped node or an ellipsis. Hidden branches
    // never share a vertical track, which would imply a false ancestry.
    private var limit: Int { HistoryColumns.visibleLanes }
    private var merge: Bool { row.commit.parents.count > 1 }
    private var overflow: Bool { max(row.laneCount, row.incomingCount) > limit }

    var body: some View {
        Canvas { context, size in
            let center = size.height / 2
            let node = CGPoint(x: x(row.column), y: center)
            let radius: CGFloat = (merge ? 6.5 : 5) * scale
            let circle = CGRect(x: node.x - radius, y: node.y - radius, width: radius * 2, height: radius * 2)

            var tracks = context
            var mask = Path(CGRect(origin: .zero, size: size))
            mask.addEllipse(in: circle.insetBy(dx: -0.5, dy: -0.5))
            tracks.clip(to: mask, style: FillStyle(eoFill: true))

            // At most one lane can move from outside the viewport into view
            // in a single row, because a row consumes at most one pending hash.
            for lane in 0..<min(row.incomingCount, limit + 1) {
                if lane < limit {
                    let top = CGPoint(x: x(lane), y: 0)
                    stroke(&tracks, from: top, to: CGPoint(x: top.x, y: center), color: color(row.incomingColor(lane)))
                }
                if let target = row.destination(of: lane), min(lane, target) < limit {
                    connect(&tracks, origin: lane, target: target, size: size)
                }
            }
            if row.hasIncoming && row.column >= limit {
                stroke(&tracks, from: CGPoint(x: size.width - 1.5, y: center * 0.35), to: node,
                       color: color(row.colorIndex), dashed: true)
            }
            var clipped = false
            for target in row.parentColumns {
                if target >= limit {
                    guard !clipped else { continue }
                    clipped = true
                }
                connect(&tracks, origin: row.column, target: target, size: size, node: true)
            }

            if overflow && row.column < limit {
                for offset in -1...1 {
                    let dot = CGRect(x: x(limit) + CGFloat(offset) * 3 - 0.9, y: center - 0.9,
                                     width: 1.8, height: 1.8)
                    context.fill(Path(ellipseIn: dot), with: .color(.secondary))
                }
            }
            let fill = GraphicsContext.Shading.color(color(row.colorIndex))
            if isHead || expanded {
                let halo = Path(ellipseIn: circle.insetBy(dx: -4, dy: -4))
                context.fill(halo, with: .color(color(row.colorIndex).opacity(0.16)))
            }
            context.fill(Path(ellipseIn: circle), with: .color(Ink.paper))
            if merge {
                context.stroke(Path(ellipseIn: circle), with: fill, lineWidth: 2)
                context.fill(Path(ellipseIn: circle.insetBy(dx: 4.1, dy: 4.1)), with: fill)
            } else if row.commit.parents.isEmpty {
                context.fill(Path(roundedRect: circle, cornerRadius: 3), with: fill)
            } else {
                context.stroke(Path(ellipseIn: circle), with: fill, lineWidth: 2)
                if isHead || expanded {
                    context.fill(Path(ellipseIn: circle.insetBy(dx: 1.8, dy: 1.8)), with: fill)
                }
            }
        }
        .frame(width: columns.graphWidth)
        .accessibilityLabel(Text(details))
        .help(details)
    }

    private var details: String {
        var label = row.commit.parents.isEmpty ? "根提交" : (merge ? "合并提交" : "提交")
        if !row.commit.parents.isEmpty {
            label += " · 父提交 " + row.commit.parents.prefix(6).map { String($0.prefix(8)) }.joined(separator: "、")
            if row.commit.parents.count > 6 { label += " 等 \(row.commit.parents.count) 项" }
        }
        if overflow { label += " · 部分并行分支已折叠" }
        if row.continuesBeyondPage { label += " · 虚线指向尚未加载的提交" }
        return label
    }

    private func x(_ lane: Int) -> CGFloat { 15 + columns.spacing * CGFloat(min(lane, limit)) }

    private static let colors: [Color] = [
        Ink.branch, Ink.violet, Ink.accent, Ink.gold,
        Color(nsColor: .scope(0xc23572, 0xff8ac7)), Color(nsColor: .scope(0x096f73, 0x56d4dd)),
        Color(nsColor: .scope(0x51780e, 0xb0d866)), Ink.red
    ]
    private func color(_ index: Int) -> Color { Self.colors[index % Self.colors.count] }

    private func connect(_ context: inout GraphicsContext, origin: Int, target: Int, size: CGSize,
                         node: Bool = false) {
        let hiddenStart = !node && origin >= limit
        let hiddenEnd = target >= limit
        let edge = size.width - 1.5
        let start = CGPoint(x: hiddenStart ? edge : x(origin), y: size.height * 0.5)
        let end = CGPoint(x: hiddenEnd ? edge : x(target), y: size.height * (hiddenEnd ? 0.85 : 1))
        stroke(&context, from: start, to: end, color: color(row.outgoingColor(target)),
               dashed: hiddenStart || hiddenEnd || row.continuesBeyondPage)
    }

    private func stroke(_ context: inout GraphicsContext, from start: CGPoint, to end: CGPoint,
                        color: Color, dashed: Bool = false) {
        var line = Path()
        line.move(to: start)
        let middle = (start.y + end.y) / 2
        line.addCurve(to: end, control1: CGPoint(x: start.x, y: middle),
                      control2: CGPoint(x: end.x, y: middle))
        context.stroke(line, with: .color(color),
                       style: StrokeStyle(lineWidth: 1.9, lineCap: .round, dash: dashed ? [2.2, 3.5] : []))
    }
}
