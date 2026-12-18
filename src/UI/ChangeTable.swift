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
        table.rowHeight = 54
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
        let rect = bounds.insetBy(dx: 8, dy: 0)
        NSColor(Ink.selected).setFill()
        NSBezierPath(roundedRect: rect, xRadius: 8, yRadius: 8).fill()
        NSColor(Ink.marker).setFill()
        let bar = NSRect(x: rect.minX, y: rect.midY - 11, width: 3, height: 22)
        NSBezierPath(roundedRect: bar, xRadius: 1.5, yRadius: 1.5).fill()
    }
}

private final class ChangeCell: NSTableCellView {
    private let title = NSTextField(labelWithString: "")
    private let subtitle = NSTextField(labelWithString: "")
    private let icon = NSImageView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        title.lineBreakMode = .byTruncatingMiddle
        title.font = .systemFont(ofSize: 14, weight: .medium)
        title.textColor = NSColor(Ink.main)
        subtitle.lineBreakMode = .byTruncatingTail
        subtitle.font = .systemFont(ofSize: 12, weight: .regular)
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
        let width = max(0, bounds.width - 62)
        title.frame = CGRect(x: 45, y: 6, width: width, height: 20)
        subtitle.frame = CGRect(x: 45, y: 28, width: width, height: 18)
        icon.frame = CGRect(x: 17, y: 15, width: 22, height: 22)
    }

    override var isFlipped: Bool { true }

    func show(_ file: FileChange) {
        let path = file.displayPath
        title.stringValue = path
        subtitle.stringValue = (file.submodule == nil ? "" : "子模块 · ") + file.description
        let symbol = file.icon
        icon.image = NSImage(systemSymbolName: symbol.name, accessibilityDescription: nil)
        icon.contentTintColor = symbol.tint
        subtitle.textColor = NSColor(file.color)
        needsDisplay = true
        toolTip = path
        setAccessibilityLabel(path + "，" + subtitle.stringValue)
    }
}

extension FileChange {
    var icon: (name: String, tint: NSColor) {
        if conflict { return ("exclamationmark.triangle.fill", NSColor(Ink.red)) }
        if submodule != nil { return ("shippingbox.fill", NSColor(Ink.violet)) }
        switch (path as NSString).pathExtension.lowercased() {
        case "swift": return ("swift", .scope(0xcb4709, 0xffad6b))
        case "png", "jpg", "gif", "svg", "webp": return ("photo", NSColor(Ink.teal))
        case "md", "txt", "rst": return ("doc.richtext", NSColor(Ink.muted))
        default: return ("chevron.left.forwardslash.chevron.right", NSColor(Ink.muted))
        }
    }
}
