import SwiftUI

enum PatchMode: Equatable {
    case unified, split, raw
}

struct PatchCanvas: NSViewRepresentable {
    let patch: PatchPages
    let request: DiffRequest
    let page: Int
    let mode: PatchMode
    let size: ReadingSize
    let jump: Int
    @Environment(\.colorScheme) private var scheme

    func makeNSView(context: Context) -> PatchViewport { PatchViewport() }

    func updateNSView(_ view: PatchViewport, context: Context) {
        view.display(self, scheme: scheme)
    }
}

enum PatchInk {
    static let plus = NSColor.scope(0xe3f7ec, 0x133d32)
    static let minus = NSColor.scope(0xffe9eb, 0x472631)
    static let inserted = NSColor.scope(0x9de7bc, 0x11624c)
    static let deleted = NSColor.scope(0xffb7be, 0x803548)
    static let keyword = NSColor.scope(0x76249f, 0xe5b3ff)
    static let literal = NSColor.scope(0x96501c, 0xffbf81)
    static let comment = NSColor.scope(0x54647a, 0xb5c4d9)

    static func background(_ line: PatchComparison.Line?) -> NSColor? {
        switch line?.kind {
        case .added: plus
        case .removed: minus
        case .hunk, nil: NSColor(Ink.canvas)
        default: nil
        }
    }
}

/// A single native text selection per column, with line numbers outside the
/// document. The full-width tints scroll independently of the word marks.
final class PatchEditor: NSTextView {
    enum Column { case old, new, unified, raw }
    private(set) var column = Column.raw
    private var document = PatchText()
    var rows: [PatchComparison.Line?] { document.rows }
    private(set) var lineHeight: CGFloat = 24
    private(set) var size = ReadingSize.normal
    private var starts: [Int] { document.starts }
    private var baseStyle = NSParagraphStyle()
    private var lastWidth: CGFloat?
    private var measured = [CGFloat]()
    private(set) var offsets: [CGFloat] = [0]
    var offset: CGFloat { textContainerInset.height }
    var gutterColumns: Int { column == .unified ? 2 : column == .raw ? 0 : 1 }

    override func draw(_ dirtyRect: NSRect) {
        for index in visibleRows(dirtyRect) {
            guard let tint = PatchInk.background(rows[index]) else { continue }
            tint.setFill()
            NSRect(x: dirtyRect.minX, y: offset + offsets[index],
                   width: dirtyRect.width, height: offsets[index + 1] - offsets[index]).fill()
        }
        super.draw(dirtyRect)
    }

    func visibleRows(_ rect: CGRect) -> Range<Int> {
        guard offsets.count == rows.count + 1 else { return 0..<0 }
        let first = row(at: rect.minY)
        return first..<min(rows.count, row(at: rect.maxY) + 1)
    }

    func row(at y: CGFloat) -> Int {
        var low = 0, high = offsets.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if offsets[middle] <= y - offset { low = middle }
            else { high = middle - 1 }
        }
        return low
    }

    override func writeSelection(to pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        guard column != .raw, type == .string else { return super.writeSelection(to: pboard, type: type) }
        let string = selectedRanges.map { document.code(in: $0.rangeValue) }.joined(separator: "\n")
        return pboard.setString(string, forType: .string)
    }

    func configure() {
        clipsToBounds = true
        drawsBackground = false
        isEditable = false
        isSelectable = true
        isRichText = false
        usesFindBar = true
        isAutomaticLinkDetectionEnabled = false
        allowsUndo = false
        isHorizontallyResizable = false
        isVerticallyResizable = false
        maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textContainerInset = NSSize(width: 9, height: 8)
        textContainer?.widthTracksTextView = false
        textContainer?.lineFragmentPadding = 0
        textContainer?.containerSize = maxSize
        layoutManager?.usesFontLeading = false
    }

    private static let syntax = try? NSRegularExpression(pattern:
        #"(//[^\n]*|#[ \t][^\n]*)|("(?:[^"\\\n]|\\.)*"|'(?:[^'\\\n]|\\.)*'|\b\d+(\.\d+)?\b)|\b(?:func|function|case|class|const|let|var|if|else|return|guard|struct|static|enum|import|as|in|for|while|switch|break|continue|public|private|final|async|await|try|throws?|catch|nil|null|true|false|def|from|new|type|void|interface|export|internal|package|int|val|fun|fn|use|pub|mut|impl)\b"#)

    func show(_ source: PatchCanvas, column: Column) {
        self.column = column
        lastWidth = nil
        offsets = [0]
        let comparison = source.patch.comparison
        size = source.size
        lineHeight = ceil(size.code * 1.7)
        let text: String
        switch column {
        case .raw:
            document = PatchText()
            text = source.patch.pages[source.page]
            setAccessibilityLabel("原始补丁")
        case .old, .new, .unified:
            if column == .unified {
                document = PatchText(comparison.lines)
                setAccessibilityLabel("行内差异")
            } else {
                document = PatchText(comparison.pairs.map { row in
                    (column == .old ? row.before : row.after).map { comparison.lines[$0] }
                })
                setAccessibilityLabel(column == .old ? "改动前" : "改动后")
            }
            text = document.display
        }
        let format = NSMutableParagraphStyle()
        format.minimumLineHeight = lineHeight
        format.maximumLineHeight = lineHeight
        format.lineBreakMode = column == .raw ? .byClipping : .byWordWrapping
        format.headIndent = size.code * 1.25
        format.tabStops = []
        format.defaultTabInterval = size.code * 2.4
        baseStyle = format
        let font = NSFont.monospacedSystemFont(ofSize: size.code, weight: .regular)
        let rise = floor((lineHeight - font.ascender + font.descender) / 2)
        let value = NSMutableAttributedString(string: text, attributes: [
            .font: font, .foregroundColor: NSColor(Ink.main), .paragraphStyle: format, .baselineOffset: rise
        ])
        if column != .raw { style(value, code: source.request.sourceCode) }
        textStorage?.setAttributedString(value)
        needsDisplay = true
    }

    /// Ask TextKit to wrap the original text. Soft wraps never insert extra
    /// newline characters into the selection or split a highlighted grapheme.
    func measure(width: CGFloat) -> [CGFloat] {
        guard let container = textContainer, let manager = layoutManager, let storage = textStorage else { return [] }
        guard lastWidth != width else { return measured }
        lastWidth = width
        offsets = [0]
        if !measured.isEmpty {
            storage.addAttribute(.paragraphStyle, value: baseStyle, range: NSRange(location: 0, length: storage.length))
        }
        container.containerSize = CGSize(width: column == .raw ? 1_000_000 : max(28, width - textContainerInset.width * 2),
                                         height: 10_000_000)
        manager.ensureLayout(for: container)
        guard column != .raw else { measured = []; return [] }
        let origins = lineOrigins()
        measured = origins.indices.dropLast().map { max(lineHeight, origins[$0 + 1] - origins[$0]) }
        return measured
    }

    func lineOrigins() -> [CGFloat] {
        guard let manager = layoutManager else { return [] }
        let origins = starts.map { start in
            let glyph = manager.glyphIndexForCharacter(at: start)
            return manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY
        }
        return origins + [manager.extraLineFragmentRect.minY]
    }

    /// Add space to the shorter paragraph of each pair. Both numbered gutters,
    /// the overview and the two editors then share the same vertical positions.
    func arrange(heights: [CGFloat], available: CGSize) {
        guard let storage = textStorage, let container = textContainer, let manager = layoutManager else { return }
        var positions: [CGFloat] = [0]
        for height in heights { positions.append(positions.last! + height) }
        if column != .raw && offsets != positions {
            storage.beginEditing()
            if offsets.count > 1 {
                storage.addAttribute(.paragraphStyle, value: baseStyle, range: NSRange(location: 0, length: storage.length))
            }
            for i in heights.indices where heights[i] > measured[i] {
                let style = baseStyle.mutableCopy() as! NSMutableParagraphStyle
                style.paragraphSpacing = heights[i] - measured[i]
                let range = NSRange(location: starts[i], length: (rows[i]?.text.utf16.count ?? 0) + 1)
                storage.addAttribute(.paragraphStyle, value: style, range: range)
            }
            storage.endEditing()
            manager.ensureLayout(for: container)
        }
        offsets = positions
        let used = manager.usedRect(for: container)
        let width = column == .raw ? max(available.width, ceil(used.width + 2 * textContainerInset.width)) : available.width
        let height = column == .raw ? used.height : offsets.last ?? 0
        let frameSize = NSSize(width: width, height: max(available.height, ceil(height + 2 * offset)))
        if frame.size != frameSize { setFrameSize(frameSize) }
        needsDisplay = true
    }

    private func style(_ value: NSMutableAttributedString, code: Bool) {
        value.beginEditing()
        defer { value.endEditing() }
        if code, let syntax = Self.syntax, value.length <= 175_000 {
            syntax.enumerateMatches(in: value.string, range: NSRange(location: 0, length: value.length)) { match, _, _ in
                guard let match else { return }
                let color = match.range(at: 1).location != NSNotFound ? PatchInk.comment :
                    match.range(at: 2).location != NSNotFound ? PatchInk.literal : PatchInk.keyword
                value.addAttribute(.foregroundColor, value: color, range: match.range)
            }
        }
        var cursor = 0
        for row in rows {
            let count = row?.text.utf16.count ?? 0
            defer { cursor += count + 1 }
            guard let row else { continue }
            if row.kind == .hunk {
                value.addAttribute(.foregroundColor, value: NSColor(Ink.subtle), range: NSRange(location: cursor, length: count))
            } else {
                for mark in row.marks {
                    let range = NSRange(location: cursor + mark.location, length: mark.length)
                    value.addAttribute(.backgroundColor, value: row.kind == .added ? PatchInk.inserted : PatchInk.deleted,
                                       range: range)
                    value.addAttribute(.foregroundColor, value: NSColor(Ink.main), range: range)
                }
            }
        }
    }
}

/// Draw just the visible line numbers. The gutter stays put during horizontal
/// scrolling and follows the editor's clip bounds during vertical scrolling.
private final class PatchColumn: NSView {
    let scroll = NSScrollView()
    let editor = PatchEditor(frame: .zero)
    var moved: (() -> Void)?
    var focusedRows: Range<Int>? { didSet { needsDisplay = true } }
    var gutter: CGFloat = 0
    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        clipsToBounds = true
        editor.configure()
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = true
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.documentView = editor
        addSubview(scroll)
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled),
                                               name: NSView.boundsDidChangeNotification, object: scroll.contentView)
    }

    required init?(coder: NSCoder) { nil }

    @objc private func scrolled() {
        needsDisplay = true
        moved?()
    }

    override func layout() {
        super.layout()
        scroll.frame = NSRect(x: gutter, y: 0, width: max(0, bounds.width - gutter), height: bounds.height)
    }

    func show(_ source: PatchCanvas, column: PatchEditor.Column) {
        editor.show(source, column: column)
        let largest = source.patch.comparison.lines.reduce(0) { max($0, $1.old ?? 0, $1.new ?? 0) }
        let digits = CGFloat(max(2, String(largest).count))
        let count = CGFloat(editor.gutterColumns)
        gutter = count == 0 ? 0 : ceil((digits * (source.size.code - 1) * 0.62 + 12) * count + 23)
        needsLayout = true
        needsDisplay = true
    }

    func scroll(to point: CGPoint) {
        let clip = scroll.contentView
        let bounded = clip.constrainBoundsRect(NSRect(origin: point, size: clip.bounds.size))
        if bounded.origin != clip.bounds.origin {
            clip.scroll(to: bounded.origin)
            scroll.reflectScrolledClipView(clip)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard gutter > 0 else { return }
        let rect = scroll.contentView.bounds
        let font = NSFont.monospacedDigitSystemFont(ofSize: editor.size.code - 1, weight: .medium)
        let numberWidth = (gutter - 23) / CGFloat(editor.gutterColumns)
        for index in editor.visibleRows(rect) {
            let line = editor.rows[index]
            let y = editor.offset + editor.offsets[index] - rect.minY
            let height = editor.offsets[index + 1] - editor.offsets[index]
            let row = NSRect(x: 0, y: y, width: gutter, height: height)
            guard dirtyRect.intersects(row) else { continue }
            if let tint = PatchInk.background(line) {
                tint.setFill()
                row.fill()
            }
            if focusedRows?.contains(index) == true {
                NSColor(Ink.chart).setFill()
                NSRect(x: 0, y: y, width: 3, height: height).fill()
            }
            guard let line else { continue }
            let color = line.kind == .added ? Ink.green : line.kind == .removed ? Ink.red : Ink.subtle
            func draw(_ number: String, edge: CGFloat) {
                let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor(color)]
                let text = number as NSString
                let size = text.size(withAttributes: attrs)
                text.draw(at: NSPoint(x: floor(edge - size.width), y: floor(y + (editor.lineHeight - size.height) / 2)),
                          withAttributes: attrs)
            }
            if let old = line.old, editor.column != .new { draw(String(old), edge: numberWidth) }
            if let new = line.new, editor.column != .old { draw(String(new), edge: gutter - 23) }
            if line.kind == .hunk { draw("···", edge: gutter - 10) }
            else if line.kind == .added || line.kind == .removed {
                draw(line.kind == .added ? "+" : "−", edge: gutter - 4)
            }
            if line.missingNewline { draw("↵", edge: 12) }
        }
    }
}

final class PatchViewport: NSView {
    private let left = PatchColumn()
    private let right = PatchColumn()
    private let overview = ChangeOverview()
    private var source: PatchCanvas?
    private var scheme: ColorScheme?
    private var syncing = false
    private var lastJump: Int? {
        didSet {
            let rows = lastJump.flatMap { overview.model?.targets[$0] }
            left.focusedRows = rows
            right.focusedRows = rows
        }
    }
    private var split: Bool { source?.mode == .split }
    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        clipsToBounds = true
        addSubview(right)
        left.moved = { [weak self] in self?.sync(fromLeft: true) }
        right.moved = { [weak self] in self?.sync(fromLeft: false) }
        overview.seek = { [weak self] point, index in self?.scroll(to: point, target: index) }
        addSubview(overview)
    }

    required init?(coder: NSCoder) { nil }

    func display(_ next: PatchCanvas, scheme: ColorScheme) {
        let previous = source
        let changed = previous?.request.samePreview(as: next.request) != true || previous?.page != next.page
        let refreshed = previous?.request.readAt != next.request.readAt && previous?.patch.pages != next.patch.pages
        let reload = changed || refreshed || self.scheme != scheme || previous?.mode != next.mode || previous?.size != next.size
        let position = right.scroll.contentView.bounds.origin
        let oldTop = right.editor.row(at: position.y + right.editor.offset)
        source = next
        self.scheme = scheme
        if reload {
            syncing = true
            if split {
                if left.superview == nil { addSubview(left) }
                left.show(next, column: .old)
            } else if left.superview != nil {
                left.removeFromSuperview()
                left.editor.string = ""
            }
            right.show(next, column: split ? .new : next.mode == .raw ? .raw : .unified)
            lastJump = nil
            overview.model = next.mode == .raw ? nil : PatchOverview(next.patch.comparison, split: split)
            overview.context = 2 * right.editor.lineHeight
            needsLayout = true
            layoutSubtreeIfNeeded()
            let top: Int
            let comparison = next.patch.comparison
            if changed || previous?.mode == .raw || next.mode == .raw { top = 0 }
            else if previous?.mode == next.mode { top = oldTop }
            else if split {
                top = comparison.pairs.firstIndex { $0.before == oldTop || $0.after == oldTop } ?? 0
            } else if comparison.pairs.indices.contains(oldTop) {
                let pair = comparison.pairs[oldTop]
                top = pair.before ?? pair.after ?? 0
            } else { top = 0 }
            syncing = false
            right.scroll(to: CGPoint(x: changed ? 0 : position.x, y: right.editor.offsets[min(top, right.editor.offsets.count - 1)]))
            sync(fromLeft: false)
            needsDisplay = true
        } else if let previous, previous.jump != next.jump {
            moveChange(forward: previous.jump < next.jump)
        }
    }

    func moveChange(forward: Bool) {
        guard let targets = overview.model?.targets, !targets.isEmpty,
              right.editor.offsets.count == right.editor.rows.count + 1 else { return }
        let current = right.scroll.contentView.bounds.minY + overview.context
        let offsets = right.editor.offsets
        let index: Int
        if let lastJump {
            index = (lastJump + (forward ? 1 : -1) + targets.count) % targets.count
        } else if forward {
            index = targets.firstIndex { offsets[$0.lowerBound] > current } ?? 0
        } else {
            index = targets.lastIndex { offsets[$0.lowerBound] < current } ?? targets.count - 1
        }
        scroll(to: offsets[targets[index].lowerBound] - overview.context, target: index)
    }

    private func scroll(to y: CGFloat, target: Int?) {
        right.scroll(to: CGPoint(x: 0, y: max(0, y)))
        sync(fromLeft: false)
        lastJump = target
    }

    private func sync(fromLeft: Bool) {
        guard !syncing else { return }
        syncing = true
        defer { syncing = false }
        let clip = (fromLeft ? left : right).scroll.contentView
        if split { (fromLeft ? right : left).scroll(to: clip.bounds.origin) }
        if lastJump != nil && clip.bounds.origin.y != overview.visible.minY { lastJump = nil }
        overview.visible = clip.bounds
    }

    override func layout() {
        super.layout()
        guard source != nil, bounds.width > 0, bounds.height > 0 else { return }
        let wasSyncing = syncing
        syncing = true
        let hasEdits = overview.model?.marks.isEmpty == false
        let inset = 2 * right.editor.offset
        let minimum = CGFloat(right.editor.rows.count) * right.editor.lineHeight + inset
        var mapWidth: CGFloat = hasEdits && minimum > bounds.height ? 17 : 0
        var heights = measureColumns(mapWidth: mapWidth)
        // A handful of long, wrapped lines can also fill the viewport.
        if hasEdits && mapWidth == 0 && heights.reduce(0, +) + inset > bounds.height {
            mapWidth = 17
            heights = measureColumns(mapWidth: mapWidth)
        }
        if split {
            left.editor.arrange(heights: heights, available: left.scroll.contentSize)
            left.needsDisplay = true
        }
        right.editor.arrange(heights: heights, available: right.scroll.contentSize)
        right.needsDisplay = true
        overview.offsets = right.editor.offsets
        overview.isHidden = mapWidth == 0
        overview.frame = NSRect(x: bounds.width - mapWidth, y: 0, width: mapWidth, height: bounds.height)
        overview.needsDisplay = true
        syncing = wasSyncing
        sync(fromLeft: false)
    }

    private func measureColumns(mapWidth: CGFloat) -> [CGFloat] {
        let width = max(0, bounds.width - mapWidth)
        let half = split ? floor(width / 2) : 0
        if split { left.frame = NSRect(x: 0, y: 0, width: max(0, half - 1), height: bounds.height) }
        right.frame = NSRect(x: half, y: 0, width: width - half, height: bounds.height)
        right.layoutSubtreeIfNeeded()
        if split { left.layoutSubtreeIfNeeded() }
        let heights = right.editor.measure(width: right.scroll.contentSize.width)
        guard split else { return heights }
        let old = left.editor.measure(width: left.scroll.contentSize.width)
        return zip(old, heights).map { max($0, $1) }
    }

    override func draw(_ dirtyRect: NSRect) {
        if split {
            NSColor(Ink.edge).setFill()
            NSRect(x: left.frame.maxX, y: 0, width: 1, height: bounds.height).fill()
        }
    }
}

/// A proportional overview of the real edit runs in the visible patch.
/// The two halves distinguish deletions and insertions inside a replacement.
private final class ChangeOverview: NSView {
    var model: PatchOverview?
    var offsets: [CGFloat] = [0]
    var context: CGFloat = 0
    var visible = CGRect.zero { didSet { needsDisplay = true } }
    var seek: ((CGFloat, Int?) -> Void)?
    override var isFlipped: Bool { true }
    private var unit: CGFloat { bounds.height / max(1, offsets.last ?? 0) }

    override init(frame: NSRect) {
        super.init(frame: frame)
        clipsToBounds = true
        toolTip = "改动分布 · 点按定位，拖动滚动"
        setAccessibilityLabel("改动分布")
    }

    required init?(coder: NSCoder) { nil }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(Ink.canvas).setFill()
        dirtyRect.intersection(bounds).fill()
        NSColor(Ink.chart).withAlphaComponent(0.15).setFill()
        NSRect(x: 0, y: visible.minY * unit, width: bounds.width, height: max(3, visible.height * unit)).fill()
        guard let model else { return }
        for mark in model.marks where mark.rows.upperBound < offsets.count {
            let y = offsets[mark.rows.lowerBound] * unit
            let height = max(3, offsets[mark.rows.upperBound] * unit - y)
            NSColor(mark.added ? Ink.branch : Ink.red).setFill()
            NSRect(x: mark.added ? 9 : 3, y: y, width: 5, height: height).fill()
        }
    }

    override func mouseDown(with event: NSEvent) { navigate(event, dragging: false) }
    override func mouseDragged(with event: NSEvent) { navigate(event, dragging: true) }

    private func navigate(_ event: NSEvent, dragging: Bool) {
        guard let model, let end = model.targets.last, end.upperBound < offsets.count, unit > 0 else { return }
        let y = convert(event.locationInWindow, from: nil).y
        let location = model.destination(y: y / unit, offsets: offsets, tolerance: 8 / unit,
                                         viewport: visible.height, context: context, dragging: dragging)
        seek?(location.offset, location.target)
    }
}
