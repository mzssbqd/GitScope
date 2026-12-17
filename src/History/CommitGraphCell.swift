import SwiftUI

struct CommitGraphCell: View {
    let row: CommitGraphRow
    @Environment(\.colorScheme) private var scheme

    // The extra slot shows a clipped node or an ellipsis. Hidden branches
    // never share a vertical track, which would imply a false ancestry.
    static let visibleLanes = 5
    private var limit: Int { Self.visibleLanes }
    private var width: CGFloat { 20 + 11 * CGFloat(min(row.batchWidth - 1, limit)) }
    private var merge: Bool { row.commit.parents.count > 1 }
    private var overflow: Bool { max(row.laneCount, row.incomingCount) > limit }

    var body: some View {
        Canvas { context, size in
            let center = size.height / 2
            let node = CGPoint(x: x(row.column), y: center)
            let radius: CGFloat = merge ? 5 : 4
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
                    stroke(&tracks, from: top, to: CGPoint(x: top.x, y: center), color: color(lane))
                }
                if let target = row.destination(of: lane), min(lane, target) < limit {
                    connect(&tracks, origin: lane, target: target, size: size)
                }
            }
            if row.hasIncoming && row.column >= limit {
                stroke(&tracks, from: CGPoint(x: size.width - 1.5, y: center * 0.35), to: node,
                       color: color(row.column), dashed: true)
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
            let fill = GraphicsContext.Shading.color(color(row.column))
            if merge {
                context.stroke(Path(ellipseIn: circle), with: fill, lineWidth: 1.9)
                context.fill(Path(ellipseIn: circle.insetBy(dx: 3, dy: 3)), with: fill)
            } else {
                context.fill(Path(ellipseIn: circle), with: fill)
            }
        }
        .frame(width: width)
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

    private func x(_ lane: Int) -> CGFloat { 10 + 11 * CGFloat(min(lane, limit)) }

    private func color(_ lane: Int) -> Color {
        switch lane % 4 {
        case 0: return .blue
        case 1: return scheme == .dark ? Color(red: 0.2, green: 0.85, blue: 0.74)
                                      : Color(red: 0, green: 0.56, blue: 0.48)
        case 2: return .indigo
        default: return scheme == .dark ? .cyan : Color(red: 0, green: 0.49, blue: 0.68)
        }
    }

    private func connect(_ context: inout GraphicsContext, origin: Int, target: Int, size: CGSize,
                         node: Bool = false) {
        let hiddenStart = !node && origin >= limit
        let hiddenEnd = target >= limit
        let edge = size.width - 1.5
        let start = CGPoint(x: hiddenStart ? edge : x(origin), y: size.height * 0.5)
        let end = CGPoint(x: hiddenEnd ? edge : x(target), y: size.height * (hiddenEnd ? 0.85 : 1))
        stroke(&context, from: start, to: end, color: color(target),
               startColor: !node && origin != target ? color(origin) : nil,
               dashed: hiddenStart || hiddenEnd || row.continuesBeyondPage)
    }

    private func stroke(_ context: inout GraphicsContext, from start: CGPoint, to end: CGPoint,
                        color: Color, startColor: Color? = nil, dashed: Bool = false) {
        var line = Path()
        line.move(to: start)
        let middle = (start.y + end.y) / 2
        line.addCurve(to: end, control1: CGPoint(x: start.x, y: middle),
                      control2: CGPoint(x: end.x, y: middle))
        let shading: GraphicsContext.Shading = startColor.map {
            .linearGradient(Gradient(colors: [$0, color]), startPoint: start, endPoint: end)
        } ?? .color(color)
        context.stroke(line, with: shading,
                       style: StrokeStyle(lineWidth: 1.8, lineCap: .round, dash: dashed ? [2.2, 3.5] : []))
    }
}
