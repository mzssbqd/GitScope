import AppKit
import SwiftUI

/// AppKit reuses the visible cells, including when status contains thousands of paths.
struct ChangeTable: NSViewRepresentable {
    let files: [FileChange]
    let date: Date
    let term: String
    let selection: Data?
    let compact: Bool
    let choose: (FileChange) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let table = NSTableView()
        table.headerView = nil
        table.style = .fullWidth
        table.backgroundColor = .clear
        scroll.drawsBackground = false
        table.rowHeight = 60
        table.intercellSpacing = NSSize(width: 0, height: 2)
        table.allowsEmptySelection = true
        table.allowsMultipleSelection = false
        table.usesAutomaticRowHeights = false
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("path"))
        column.resizingMask = .autoresizingMask
        column.minWidth = 100
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        table.setAccessibilityLabel("改动文件")
        table.focusRingType = .none
        scroll.documentView = table
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let table = scroll.documentView as? NSTableView else { return }
        let delegate = context.coordinator
        delegate.updating = true
        defer { delegate.updating = false }
        delegate.choose = choose
        let changed = delegate.date != date || delegate.term != term
        let pathChanged = delegate.selection != selection
        if changed {
            delegate.date = date
            delegate.term = term
            delegate.files = files
            table.reloadData()
        }
        if compact {
            if table.selectedRow != -1 { table.deselectAll(nil) }
        } else if changed || pathChanged || table.selectedRow < 0 {
            let row = selection.flatMap { key in delegate.files.firstIndex { $0.id == key } } ?? 0
            if delegate.files.indices.contains(row) {
                table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                if pathChanged { table.scrollRowToVisible(row) }
            }
        }
        delegate.selection = selection
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var files: [FileChange] = []
        var date: Date?
        var term = ""
        var selection: Data?
        var choose: ((FileChange) -> Void)?
        var updating = false
        func numberOfRows(in tableView: NSTableView) -> Int { files.count }

        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            let id = NSUserInterfaceItemIdentifier("ChangeRow")
            let view = tableView.makeView(withIdentifier: id, owner: nil) as? ChangeRow ?? ChangeRow()
            view.identifier = id
            return view
        }

        func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
            guard files.indices.contains(row) else { return nil }
            let id = NSUserInterfaceItemIdentifier("FileChangeCell")
            let cell = tableView.makeView(withIdentifier: id, owner: nil) as? ChangeCell ?? ChangeCell(frame: .zero)
            cell.identifier = id
            cell.show(files[row])
            return cell
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !updating, let table = notification.object as? NSTableView,
                  files.indices.contains(table.selectedRow) else { return }
            choose?(files[table.selectedRow])
        }
    }
}

private final class ChangeRow: NSTableRowView {
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
    override func drawSelection(in dirtyRect: NSRect) {
        NSColor.scope(0xe6edff, 0x2c4169).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 5, dy: 0), xRadius: 14, yRadius: 14).fill()
    }
}

private final class ChangeCell: NSTableCellView {
    private let title = NSTextField(labelWithString: "")
    private let subtitle = NSTextField(labelWithString: "")
    private let icon = NSImageView()
    private var tone = NSColor.secondaryLabelColor

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        title.lineBreakMode = .byTruncatingMiddle
        title.font = .systemFont(ofSize: 14.5, weight: .semibold)
        title.textColor = .scope(0x15171e, 0xf6f7fa)
        subtitle.lineBreakMode = .byTruncatingTail
        subtitle.font = .systemFont(ofSize: 12.5, weight: .medium)
        icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 16, weight: .medium)
        addSubview(icon)
        addSubview(title)
        addSubview(subtitle)
        textField = title
        imageView = icon
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        let width = max(0, bounds.width - 68)
        title.frame = CGRect(x: 55, y: 9, width: width, height: 20)
        subtitle.frame = CGRect(x: 55, y: 32, width: width, height: 18)
        icon.frame = CGRect(x: 20, y: 19, width: 22, height: 22)
    }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        tone.withAlphaComponent(0.105).setFill()
        NSBezierPath(roundedRect: CGRect(x: 14, y: 13, width: 34, height: 34), xRadius: 11, yRadius: 11).fill()
    }

    func show(_ file: FileChange) {
        let path = file.displayPath
        title.stringValue = path
        subtitle.stringValue = (file.submodule == nil ? "" : "子模块 · ") + file.description
        let symbol = file.icon
        tone = symbol.tint
        icon.image = NSImage(systemSymbolName: symbol.name, accessibilityDescription: nil)
        icon.contentTintColor = tone
        subtitle.textColor = NSColor(file.color)
        needsDisplay = true
        toolTip = path
        setAccessibilityLabel(path + "，" + subtitle.stringValue)
    }
}

extension FileChange {
    var icon: (name: String, tint: NSColor) {
        if conflict { return ("exclamationmark.triangle.fill", .scope(0xbf2d46, 0xff91a7)) }
        if submodule != nil { return ("shippingbox.fill", .scope(0x7941ba, 0xc9a2ff)) }
        switch (path as NSString).pathExtension.lowercased() {
        case "swift": return ("swift", .scope(0xcb4709, 0xffad6b))
        case "png", "jpg", "gif", "svg", "webp": return ("photo", .scope(0x007457, 0x5cdebb))
        case "md", "txt", "rst": return ("doc.richtext", .scope(0x305ac9, 0x94b4ff))
        default: return ("chevron.left.forwardslash.chevron.right", .scope(0x7644ba, 0xc9a2ff))
        }
    }
}
