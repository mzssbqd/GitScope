import AppKit
import SwiftUI

/// AppKit reuses the visible cells, including when status contains thousands of paths.
struct ChangeTable: NSViewRepresentable {
    let snapshot: GitSnapshot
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
        table.style = .inset
        table.rowHeight = 49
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
        let changed = delegate.date != snapshot.readAt
        let pathChanged = delegate.selection != selection
        if changed {
            delegate.date = snapshot.readAt
            delegate.files = snapshot.files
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
        var selection: Data?
        var choose: ((FileChange) -> Void)?
        var updating = false
        func numberOfRows(in tableView: NSTableView) -> Int { files.count }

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

private final class ChangeCell: NSTableCellView {
    private let title = NSTextField(labelWithString: "")
    private let subtitle = NSTextField(labelWithString: "")
    private let icon = NSImageView()
    private var tone = NSColor.secondaryLabelColor

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        title.lineBreakMode = .byTruncatingMiddle
        title.font = .systemFont(ofSize: 13, weight: .medium)
        subtitle.lineBreakMode = .byTruncatingTail
        subtitle.font = .systemFont(ofSize: 11)
        addSubview(icon)
        addSubview(title)
        addSubview(subtitle)
        textField = title
        imageView = icon
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        let width = max(0, bounds.width - 40)
        title.frame = CGRect(x: 32, y: 7, width: width, height: 17)
        subtitle.frame = CGRect(x: 32, y: 26, width: width, height: 16)
        icon.frame = CGRect(x: 7, y: 15, width: 17, height: 18)
    }

    override var isFlipped: Bool { true }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { applyColors() }
    }

    func show(_ file: FileChange) {
        let path = file.displayPath
        title.stringValue = path
        subtitle.stringValue = (file.submodule == nil ? "" : "子模块 · ") + file.description
        let name = file.conflict ? "exclamationmark.triangle.fill" : file.submodule != nil ? "shippingbox" : "doc.text"
        icon.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
        tone = NSColor(file.color)
        applyColors()
        toolTip = path
        setAccessibilityLabel(path + "，" + subtitle.stringValue)
    }

    private func applyColors() {
        let selected = backgroundStyle == .emphasized
        title.textColor = selected ? .alternateSelectedControlTextColor : .labelColor
        subtitle.textColor = selected ? .alternateSelectedControlTextColor : tone
        icon.contentTintColor = subtitle.textColor
    }
}
