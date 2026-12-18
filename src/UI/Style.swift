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
    static let paper = Color(nsColor: .scope(0xfffefd, 0x1e1e1e))
    static let canvas = Color(nsColor: .scope(0xf8f7f5, 0x181818))
    static let sidebar = Color(nsColor: .scope(0xf6f5f2, 0x191919))
    static let inset = Color(nsColor: .scope(0xefeeeb, 0x2b2b2a))
    static let edge = Color(nsColor: .scope(0xdeddda, 0x3b3b39))
    static let main = Color(nsColor: .scope(0x222220, 0xf5f4f1))
    static let muted = Color(nsColor: .scope(0x605f5c, 0xbfbeb8))
    static let subtle = Color(nsColor: .scope(0x6d6c68, 0xacaca6))
    static let accent = Color(nsColor: .scope(0xa3370c, 0xffaa85))
    static let marker = Color(nsColor: .scope(0xe35b26, 0xff8957))
    static let selected = Color(nsColor: .scope(0xf8e9df, 0x3e2d25))
    static let teal = Color(nsColor: .scope(0x14604c, 0x82dbb5))
    static let gold = Color(nsColor: .scope(0x824909, 0xffc574))
    static let red = Color(nsColor: .scope(0xaf303e, 0xff99a0))
    static let violet = Color(nsColor: .scope(0x69439b, 0xd6baff))
    static let graphite = Color(nsColor: .scope(0x262624))
    static let flame = Color(nsColor: .scope(0xff8756))
    static let headline = Font.system(size: 21, weight: .bold)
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
            .frame(width: vertical ? 1 : nil, height: vertical ? nil : 1)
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
            c.stroke(stem, with: .color(Ink.flame), lineWidth: 2.2)
            for point in [CGPoint(x: 12, y: 10), CGPoint(x: 12, y: 21), CGPoint(x: 21, y: 12)] {
                c.fill(Path(ellipseIn: CGRect(x: point.x - 2.45, y: point.y - 2.45, width: 4.9, height: 4.9)),
                       with: .color(Ink.flame))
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
        }.font(.system(size: 13.5)).padding(.horizontal, 12).frame(height: 32)
            .background(Ink.paper, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(focused ? Ink.marker : Ink.edge, lineWidth: focused ? 1.5 : 1))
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
                .foregroundStyle(filled ? Ink.paper : Ink.main)
                .padding(.horizontal, style.compact ? 13 : 17).frame(height: style.compact ? 30 : 38)
                .background(filled ? Ink.main : Ink.inset, in: RoundedRectangle(cornerRadius: 8))
                .opacity(pressed ? 0.66 : hovered ? 0.85 : 1)
                .opacity(enabled ? 1 : 0.45).contentShape(Rectangle()).onHover { hovered = $0 }
        }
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
            .foregroundStyle(selected ? Ink.main : Ink.muted)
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
