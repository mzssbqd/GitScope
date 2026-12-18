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
    static let paper = Color(nsColor: .scope(0xffffff, 0x20232c))
    static let canvas = Color(nsColor: .scope(0xebedf3, 0x11141c))
    static let inset = Color(nsColor: .scope(0xf0f2f7, 0x2e333e))
    static let edge = Color(nsColor: .scope(0xe0e3eb, 0x383e4c))
    static let main = Color(nsColor: .scope(0x15171e, 0xf6f7fa))
    static let muted = Color(nsColor: .scope(0x545b6a, 0xbbc1d0))
    static let subtle = Color(nsColor: .scope(0x606879, 0xaeb6c7))
    static let blue = Color(nsColor: .scope(0x305ac9, 0x94b4ff))
    static let focus = Color(nsColor: .scope(0x4168d7, 0x385ec3))
    static let selected = Color(nsColor: .scope(0xeaf0ff, 0x263959))
    static let teal = Color(nsColor: .scope(0x00664c, 0x5cdebb))
    static let gold = Color(nsColor: .scope(0x994a02, 0xffbb70))
    static let red = Color(nsColor: .scope(0xbf2d46, 0xff91a7))
    static let violet = Color(nsColor: .scope(0x7941ba, 0xc9a2ff))
    static let mint = Color(nsColor: .scope(0xbffff9))
    static let headline = Font.system(size: 21, weight: .bold)
    static let caption = Font.system(size: 12.5, weight: .medium)
    static let mono = Font.system(size: 12.5, weight: .medium, design: .monospaced)
}

extension View {
    /// Flat composited surfaces keep scroll areas inexpensive even with reduced transparency.
    func island(radius: CGFloat = 21, fill: Color = Ink.paper) -> some View {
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
            c.stroke(stem, with: .color(Ink.mint), lineWidth: 2.2)
            for point in [CGPoint(x: 12, y: 10), CGPoint(x: 12, y: 21), CGPoint(x: 21, y: 12)] {
                c.fill(Path(ellipseIn: CGRect(x: point.x - 2.45, y: point.y - 2.45, width: 4.9, height: 4.9)),
                       with: .color(Ink.mint))
            }
        }.frame(width: side, height: side).accessibilityHidden(true)
    }
}

struct RepositoryIcon: View {
    let tree: Worktree
    var side: CGFloat = 44
    private static let colors: [(UInt32, UInt32)] = [
        (0x69c8ff, 0x1686e1), (0xcb94fe, 0x844cda), (0x4bd9ca, 0x009b96),
        (0xfead68, 0xec614b), (0x89acf9, 0x5159db), (0x71dca9, 0x0e9a62),
        (0x83c4fa, 0x2872da), (0xff9cae, 0xd94979)
    ]
    var body: some View {
        let seed = tree.root.utf8.reduce(0) { ($0 &* 31 &+ Int($1)) & 0xffff }
        let pair = Self.colors[seed % Self.colors.count]
        Text(String(tree.name.prefix(1)).uppercased())
            .font(.system(size: side * 0.5, weight: .semibold, design: .rounded)).foregroundStyle(.white)
            .frame(width: side, height: side)
            .background(LinearGradient(colors: [Color(nsColor: .scope(pair.0)), Color(nsColor: .scope(pair.1))],
                                       startPoint: .topLeading, endPoint: .bottomTrailing), in: Circle())
            .overlay(alignment: .bottomTrailing) {
                if tree.isLinked || tree.isBare {
                    Image(systemName: tree.isLinked ? "arrow.triangle.branch" : "archivebox.fill")
                        .font(.system(size: side * 0.235, weight: .bold)).foregroundStyle(Ink.blue)
                        .frame(width: side * 0.43, height: side * 0.43).background(Ink.paper, in: Circle())
                }
            }
            .accessibilityHidden(true)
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
        }.font(.system(size: 13.5)).padding(.horizontal, 12).frame(height: 34)
            .background(Ink.inset, in: Capsule())
            .overlay(Capsule().strokeBorder(focused ? Ink.blue : .clear, lineWidth: 1.3))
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
                .foregroundStyle(filled ? Color.white : Ink.blue)
                .padding(.horizontal, style.compact ? 13 : 17).frame(height: style.compact ? 30 : 38)
                .background(filled ? Ink.focus : Ink.selected, in: Capsule())
                .brightness(pressed ? -0.08 : hovered ? -0.035 : 0)
                .opacity(enabled ? 1 : 0.45).contentShape(Capsule()).onHover { hovered = $0 }
        }
    }
}

struct ScopeBadge: View {
    let text: String
    var symbol: String?
    var color: Color = Ink.blue
    var mono = false
    var body: some View {
        HStack(spacing: 4) {
            if let symbol { Image(systemName: symbol).font(.system(size: 11.5, weight: .semibold)) }
            Text(text).font(mono ? Ink.mono : Ink.caption).lineLimit(1).truncationMode(.middle)
        }.foregroundStyle(color).padding(.horizontal, 9).frame(height: 24)
            .background(color.opacity(0.105), in: Capsule()).help(text)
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
            .foregroundStyle(selected ? Ink.blue : Ink.muted)
            .background(selected ? Ink.paper : hovered ? Ink.edge : .clear, in: Capsule())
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
        case .ready: mode.rawValue
        }
    }
}
