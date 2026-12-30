import AppKit
import SwiftUI

/// AppKit reuses the visible cells, including when status contains thousands of paths.
struct ChangeTable: NSViewRepresentable {
    let files: [FileChange]
    let date: Date
    let term: String
    let selection: Data?
    let size: ReadingSize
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
        table.rowHeight = size.line - 12
        table.intercellSpacing = NSSize(width: 0, height: 1)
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
        let changed = delegate.date != date || delegate.term != term || delegate.size != size
        let pathChanged = delegate.selection != selection
        if changed {
            if delegate.size != size {
                delegate.size = size
                table.rowHeight = size.line - 12
            }
            delegate.date = date
            delegate.term = term
            delegate.files = files
            table.reloadData()
        }
        if changed || pathChanged || table.selectedRow < 0 {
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
        var size = ReadingSize.normal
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
            cell.show(files[row], size: size)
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
        NSColor(Ink.highlight).setFill()
        bounds.fill()
        NSColor(Ink.chart).setFill()
        NSRect(x: 0, y: 0, width: 3, height: bounds.height).fill()
    }
}

private final class ChangeCell: NSTableCellView {
    private let title = NSTextField(labelWithString: "")
    private let subtitle = NSTextField(labelWithString: "")
    private let icon = NSImageView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        title.lineBreakMode = .byTruncatingMiddle
        title.textColor = NSColor(Ink.main)
        subtitle.lineBreakMode = .byTruncatingMiddle
        addSubview(icon)
        addSubview(title)
        addSubview(subtitle)
        textField = title
        imageView = icon
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        let width = max(0, bounds.width - 49)
        let nameHeight = ceil(title.intrinsicContentSize.height)
        let statusHeight = ceil(subtitle.intrinsicContentSize.height)
        let top = floor((bounds.height - nameHeight - statusHeight - 2) / 2)
        title.frame = CGRect(x: 36, y: top, width: width, height: nameHeight)
        subtitle.frame = CGRect(x: 36, y: top + nameHeight + 2, width: width, height: statusHeight)
        icon.frame = CGRect(x: 12, y: top + floor(nameHeight / 2) - 10, width: 19, height: 20)
    }

    override var isFlipped: Bool { true }

    func show(_ file: FileChange, size: ReadingSize) {
        let path = file.displayPath
        title.font = .systemFont(ofSize: size.title - 1, weight: .medium)
        subtitle.font = .systemFont(ofSize: size.meta - 0.5, weight: .regular)
        icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: size.meta + 1, weight: .medium)
        let name = file.path.singleLine as NSString
        title.stringValue = name.lastPathComponent
        let description = (file.submodule == nil ? "" : "子模块 · ") + file.description
        let status = file.status
        let partial = file.hasBothVersions
        let state = file.stageTitle
        let directory = name.deletingLastPathComponent
        subtitle.stringValue = directory.isEmpty ? state : state + " · " + directory
        icon.image = NSImage(systemSymbolName: partial ? "circle.lefthalf.filled" : status.symbol,
                             accessibilityDescription: description)
        icon.contentTintColor = NSColor(partial ? Ink.accent : status.color)
        subtitle.textColor = NSColor(file.conflict ? Ink.red : partial ? Ink.accent : file.staged ? Ink.green : Ink.muted)
        needsLayout = true
        needsDisplay = true
        toolTip = path + "\n" + description
        setAccessibilityLabel(path + "，" + description)
    }
}
