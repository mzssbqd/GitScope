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
    static let paper = Color(nsColor: .scope(0xffffff, 0x232731))
    static let canvas = Color(nsColor: .scope(0xf5f7fb, 0x171a20))
    static let sidebar = Color(nsColor: .scope(0xedf1f7, 0x1b1f27))
    static let inset = Color(nsColor: .scope(0xe9ecf1, 0x2b2e34))
    static let edge = Color(nsColor: .scope(0xd7dfec, 0x3d4655))
    static let main = Color(nsColor: .scope(0x131e32, 0xf6f8ff))
    static let muted = Color(nsColor: .scope(0x46566d, 0xc2ccdc))
    static let subtle = Color(nsColor: .scope(0x55657c, 0xaebad0))
    static let accent = Color(nsColor: .scope(0x174ead, 0x9dc4ff))
    static let selected = Color(nsColor: .scope(0xdbe8ff, 0x263b5a))
    static let action = Color(nsColor: .scope(0x2456d3, 0x305ecf))
    static let highlight = Color(nsColor: .scope(0xebf2ff, 0x223551))
    static let highlightEdge = Color(nsColor: .scope(0xb3ccff, 0x476eaa))
    static let chart = Color(nsColor: .scope(0x3566df, 0x86affe))
    static let positive = Color(nsColor: .scope(0xe2f5ed, 0x173e35))
    static let warning = Color(nsColor: .scope(0xffefd5, 0x493522))
    static let danger = Color(nsColor: .scope(0xffe7eb, 0x4b2835))
    static let green = Color(nsColor: .scope(0x066345, 0x67dfb3))
    static let gold = Color(nsColor: .scope(0x844800, 0xffc16d))
    static let red = Color(nsColor: .scope(0xb42041, 0xff8a9e))
    static let violet = Color(nsColor: .scope(0x6136b4, 0xc6aaff))
    static let graphite = Color(nsColor: .scope(0x242940))
    static let branch = Color(nsColor: .scope(0x087c5f, 0x53d6a6))
    static let indigo = Color(nsColor: .scope(0x3265c2, 0x91baff))
    static let success = Color(nsColor: .scope(0x0ca578, 0x54dfad))
    static let logoGreen = Color(nsColor: .scope(0x56d364))
    static let headline = Font.system(size: 21, weight: .bold, design: .rounded)
    static let caption = Font.system(size: 12.5, weight: .medium)
    static let mono = Font.system(size: 12.5, weight: .medium, design: .monospaced)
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
    var prominent = false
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
        }.font(.system(size: prominent ? 14 : 13)).padding(.horizontal, prominent ? 0 : 9)
            .frame(height: prominent ? 35 : 28)
            .background {
                if !prominent { RoundedRectangle(cornerRadius: 9).fill(Ink.inset.opacity(0.8)) }
            }
            .overlay(alignment: .bottom) {
                if prominent {
                    if focused { Rectangle().fill(Ink.accent).frame(height: 1.5) }
                } else {
                    RoundedRectangle(cornerRadius: 9).strokeBorder(focused ? Ink.accent : Ink.edge,
                                                                  lineWidth: focused ? 1.5 : 1)
                }
            }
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

extension ReadingSize {
    var treeTitle: CGFloat { title + 2 }
    var treeText: CGFloat { meta + 0.5 }
}

struct ReadingChoices: View {
    let preferences: Preferences
    var body: some View {
        Picker("阅读字号", selection: Bindable(preferences).readingSize) {
            Text("标准").tag(ReadingSize.normal)
            Text("大").tag(ReadingSize.large)
            Text("特大").tag(ReadingSize.largest)
        }
    }
}

struct ReadingMenu: View {
    let preferences: Preferences

    var body: some View {
        Menu {
            ReadingChoices(preferences: preferences).pickerStyle(.inline)
        } label: {
            Image(systemName: "textformat.size").font(.system(size: 16, weight: .medium))
                .foregroundStyle(Ink.muted).frame(width: 31, height: 32).contentShape(Rectangle())
        }.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
            .help("阅读字号").accessibilityLabel("阅读字号")
    }
}

/// The sidebar and the three inspectors share one search-field baseline.
struct WorkspaceSpacing {
    let compact: Bool
    var inset: CGFloat { compact ? 12 : 19 }
    var gap: CGFloat { compact ? 10 : 16 }
    var toolbarHeight: CGFloat { 35 + 2 * inset }
}

extension EnvironmentValues {
    @Entry var workspaceSpacing = WorkspaceSpacing(compact: false)
}

/// The visible selection, keyboard focus and hit areas use the same equal-width segments.
struct ScopeSegments<Option: RawRepresentable & Hashable & CaseIterable>: View where Option.RawValue == String {
    let label: String
    @Binding var selection: Option

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Array(Option.allCases), id: \.self) { option in
                let active = selection == option
                Button { selection = option } label: {
                    Text(option.rawValue).font(.system(size: 13.5, weight: active ? .semibold : .medium))
                        .foregroundStyle(active ? Ink.accent : Ink.muted)
                        .frame(maxWidth: .infinity, minHeight: 28)
                        .overlay(alignment: .bottom) {
                            if active { Rectangle().fill(Ink.chart).frame(width: 26, height: 2) }
                        }
                        .contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityAddTraits(active ? .isSelected : [])
            }
        }.accessibilityElement(children: .contain).accessibilityLabel(label)
    }
}
