import AppKit
import SwiftUI

/// Adaptive colors shared by SwiftUI and the recycled AppKit table and text views.
extension NSColor {
    static func scope(_ light: UInt32, _ dark: UInt32? = nil) -> NSColor {
        func rgb(_ value: UInt32) -> NSColor {
            NSColor(srgbRed: CGFloat((value >> 16) & 255) / 255,
                    green: CGFloat((value >> 8) & 255) / 255,
                    blue: CGFloat(value & 255) / 255, alpha: 1)
        }
        guard let dark else { return rgb(light) }
        let day = rgb(light), night = rgb(dark)
        return NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? night : day
        }
    }
}

enum Ink {
    static let paper = Color(nsColor: .scope(0xffffff, 0x1c1e27))
    static let canvas = Color(nsColor: .scope(0xf6f7fb, 0x15161e))
    static let sidebar = Color(nsColor: .scope(0xf1f3f9, 0x171922))
    static let inset = Color(nsColor: .scope(0xebeef6, 0x282b37))
    static let edge = Color(nsColor: .scope(0xdde1ed, 0x343847))
    static let main = Color(nsColor: .scope(0x1b2136, 0xf1f3ff))
    static let muted = Color(nsColor: .scope(0x535e75, 0xb6bfd6))
    static let subtle = Color(nsColor: .scope(0x677188, 0x9ea7c0))
    static let accent = Color(nsColor: .scope(0x354dc0, 0xa0baff))
    static let selected = Color(nsColor: .scope(0xe2e8ff, 0x2b3350))
    static let green = Color(nsColor: .scope(0x066345, 0x67dfb3))
    static let gold = Color(nsColor: .scope(0x844800, 0xffc16d))
    static let red = Color(nsColor: .scope(0xb42041, 0xff8a9e))
    static let violet = Color(nsColor: .scope(0x6136b4, 0xc6aaff))
    static let graphite = Color(nsColor: .scope(0x242940))
    static let branch = Color(nsColor: .scope(0x087c5f, 0x53d6a6))
    static let indigo = Color(nsColor: .scope(0x5261dc, 0x8fa8ff))
    static let success = Color(nsColor: .scope(0x0ca578, 0x54dfad))
    static let logoGreen = Color(nsColor: .scope(0x56d364))
    static let headline = Font.system(size: 21, weight: .bold, design: .rounded)
    static let caption = Font.system(size: 12.5, weight: .medium)
    static let mono = Font.system(size: 12.5, weight: .medium, design: .monospaced)
}

extension View {
    /// Flat composited surfaces keep scroll areas inexpensive even with reduced transparency.
    func island(radius: CGFloat = 12, fill: Color = Ink.paper) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return self.background(fill).clipShape(shape)
            .overlay { shape.strokeBorder(Ink.edge.opacity(0.65), lineWidth: 0.75).allowsHitTesting(false) }
    }
}

struct Hairline: View {
    var vertical = false
    var body: some View {
        Rectangle().fill(Ink.edge)
            .frame(width: vertical ? 0.75 : nil, height: vertical ? nil : 0.75)
            .accessibilityHidden(true)
    }
}

struct ScopeMark: View {
    var side: CGFloat = 30
    var body: some View {
        Canvas { c, size in
            c.scaleBy(x: size.width / 36, y: size.height / 36)
            var lens = Path(ellipseIn: CGRect(x: 2.5, y: 2.5, width: 26, height: 26))
            lens.move(to: .init(x: 25, y: 25))
            lens.addLine(to: .init(x: 33, y: 33))
            c.stroke(lens, with: .color(.white), style: StrokeStyle(lineWidth: 3.2, lineCap: .round))
            var stem = Path()
            stem.move(to: .init(x: 12, y: 21))
            stem.addLine(to: .init(x: 12, y: 10))
            stem.move(to: .init(x: 12, y: 20))
            stem.addCurve(to: .init(x: 21, y: 12), control1: .init(x: 12, y: 15), control2: .init(x: 21, y: 17))
            c.stroke(stem, with: .color(Ink.logoGreen), lineWidth: 2.2)
            for point in [CGPoint(x: 12, y: 10), CGPoint(x: 12, y: 21), CGPoint(x: 21, y: 12)] {
                c.fill(Path(ellipseIn: CGRect(x: point.x - 2.45, y: point.y - 2.45, width: 4.9, height: 4.9)),
                       with: .color(Ink.logoGreen))
            }
        }.frame(width: side, height: side).accessibilityHidden(true)
    }
}

struct RepositoryIcon: View {
    let tree: Worktree
    var side: CGFloat = 22

    var body: some View {
        let symbol = tree.isBare ? "archivebox" : tree.isLinked ? "arrow.triangle.branch" : "book.closed"
        Image(systemName: symbol).font(.system(size: side * 0.76, weight: .medium))
            .foregroundStyle(tree.isLinked ? Ink.accent : Ink.muted)
            .frame(width: side, height: side).accessibilityHidden(true)
    }
}

struct ScopeSearch: View {
    let placeholder: String
    @Binding var query: String
    var submit: () -> Void = {}
    @FocusState private var focused: Bool
    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass").foregroundStyle(Ink.muted)
            TextField("", text: $query, prompt: Text(placeholder).foregroundColor(Ink.subtle))
                .textFieldStyle(.plain).focused($focused).onSubmit(submit).accessibilityLabel(placeholder)
            if !query.isEmpty {
                Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(Ink.muted) }
                    .buttonStyle(.plain).help("清空搜索")
            }
        }.font(.system(size: 13)).padding(.horizontal, 11).frame(height: 33)
            .background(Ink.paper, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(focused ? Ink.accent : Ink.edge, lineWidth: focused ? 1.5 : 1))
    }
}

struct ScopeButtonStyle: ButtonStyle {
    enum Kind { case primary, secondary }
    var kind: Kind = .secondary
    var compact = false
    func makeBody(configuration: Configuration) -> some View {
        StyledLabel(style: self, label: configuration.label, pressed: configuration.isPressed)
    }
    private struct StyledLabel: View {
        let style: ScopeButtonStyle
        let label: ButtonStyleConfiguration.Label
        let pressed: Bool
        @Environment(\.isEnabled) private var enabled
        @State private var hovered = false
        var body: some View {
            let filled = style.kind == .primary
            label.font(.system(size: style.compact ? 12.5 : 14, weight: .semibold))
                .foregroundStyle(filled ? Color.white : Ink.main)
                .padding(.horizontal, style.compact ? 13 : 17).frame(height: style.compact ? 30 : 38)
                .background(filled ? Color(nsColor: .scope(0x4856c8)) : Ink.inset, in: RoundedRectangle(cornerRadius: 8))
                .opacity(pressed ? 0.66 : hovered ? 0.85 : 1)
                .opacity(enabled ? 1 : 0.45).contentShape(Rectangle()).onHover { hovered = $0 }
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

struct ScopeBadge: View {
    let text: String
    var symbol: String?
    var color: Color = Ink.accent
    var mono = false
    var body: some View {
        HStack(spacing: 4) {
            if let symbol { Image(systemName: symbol).font(.system(size: 11.5, weight: .semibold)) }
            Text(text).font(mono ? Ink.mono : Ink.caption).lineLimit(1).truncationMode(.middle)
        }.foregroundStyle(color).padding(.horizontal, 9).frame(height: 24)
            .background(color.opacity(0.105), in: RoundedRectangle(cornerRadius: 6)).help(text)
    }
}

struct ScopeChoice: View {
    let label: String
    var symbol: String?
    let selected: Bool
    var expand = true
    var action: () -> Void
    @State private var hovered = false
    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let symbol { Image(systemName: symbol).font(.system(size: 12)) }
                Text(label).lineLimit(1)
            }
            .font(.system(size: 13, weight: selected ? .semibold : .medium))
            .frame(maxWidth: expand ? .infinity : nil).frame(height: 28).padding(.horizontal, expand ? 0 : 10)
            .foregroundStyle(selected ? Ink.accent : Ink.muted)
            .background(selected ? Ink.paper : hovered ? Ink.edge : .clear, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
            .onHover { hovered = $0 }
    }
}

extension Focus {
    var symbol: String {
        if phase == .unavailable { return "exclamationmark.circle" }
        if phase == .choice { return "square.stack.3d.up" }
        switch mode {
        case .fixed: return "pin.fill"
        case .current: return "checkmark.circle.fill"
        case .recent, .last: return "clock"
        case .idle: return "scope"
        }
    }
    var shortTitle: String {
        switch phase {
        case .choice: "\(candidates.count) 个候选仓库"
        case .unavailable: "待确认"
        case .inactive: "未连接项目"
        case .identifying: "识别中"
        case .ready: targets.count > 1 ? "\(mode.rawValue) · \(targets.count) 个仓库" : mode.rawValue
        }
    }
}

struct HoverRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Row(label: configuration.label, pressed: configuration.isPressed)
    }

    private struct Row: View {
        let label: ButtonStyleConfiguration.Label
        let pressed: Bool
        @State private var hovered = false

        var body: some View {
            label.background(pressed ? Ink.selected : hovered ? Ink.inset : .clear,
                             in: RoundedRectangle(cornerRadius: 8))
                .onHover { hovered = $0 }
        }
    }
}
