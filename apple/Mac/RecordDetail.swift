import AppKit
import Quartz
import SwiftUI

// Display the full text, files, source, time, collections and annotations.
// Parts are stored without extensions. A temporary copy with the original filename
// lets macOS choose the appropriate app or Quick Look preview.
@MainActor
final class RecordDetailView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    struct Row {
        let partID: String?
        let kind: String
        let label: String
        let url: URL?
        let hit: Bool
    }
    var onRelated: ((TimelineLink) -> Void)?
    private let record: LocalRecord
    private let store: LocalStore
    private let manifest: [ItemPart]        // Reuse this manifest in stagedCopy.
    var rows: [Row] = []                    // Expose the rows to tests.
    private let info = NSTextField(labelWithString: "")
    private let table = NSTableView()
    private let openButton = NSButton(title: "Open", target: nil, action: nil)
    private let previewButton = NSButton(title: "Quick Look", target: nil, action: nil)
    private let status = NSTextField(labelWithString: "")
    private let preview = PreviewSource()

    init(record: LocalRecord, store: LocalStore, highlightPartID: String? = nil) {
        self.record = record
        self.store = store
        let parts = record.kind == "item" ? (try? store.itemManifest(record)) ?? [] : []
        self.manifest = parts.sorted { $0.position < $1.position }
        super.init(frame: NSRect(x: 0, y: 0, width: 560, height: 632))
        let inspector = NSHostingView(rootView: ScrollView {
            TimelineInspector(record: record, store: store) { [weak self] link in
                self?.onRelated?(link)
            }.padding(16)
        })
        inspector.frame = NSRect(x: 0, y: 380, width: 560, height: 252)
        inspector.autoresizingMask = [.width, .height]
        addSubview(inspector)

        info.frame = NSRect(x: 14, y: 348, width: 532, height: 20)
        info.font = .systemFont(ofSize: 12, weight: .medium)
        info.lineBreakMode = .byTruncatingTail
        info.stringValue = RecordLabels.meta(record, store: store)
        addSubview(info)

        // Preserve the complete text, concatenating manifest parts in order.
        let texts = record.kind == "item" ? manifest.compactMap { $0.kind == "text" ? $0.text : nil }
            : [record.text].compactMap { $0 }
        let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 532, height: 148))
        editor.isEditable = false
        editor.textContainerInset = NSSize(width: 6, height: 8)
        editor.isVerticallyResizable = true
        editor.autoresizingMask = [.width]
        editor.textContainer?.widthTracksTextView = true
        editor.isSelectable = true
        editor.font = .systemFont(ofSize: 14)
        editor.string = texts.joined(separator: "\n\n")
        editor.setAccessibilityIdentifier("detail-text")
        let textScroll = NSScrollView(frame: NSRect(x: 14, y: 190, width: 532, height: 150))
        textScroll.documentView = editor
        textScroll.hasVerticalScroller = true
        textScroll.drawsBackground = false
        addSubview(textScroll)

        if record.kind == "item" {
            for part in manifest where part.kind != "text" {
                rows.append(Row(partID: part.id, kind: part.kind,
                                label: Self.label(part),
                                url: part.url.flatMap { URL(string: $0) },
                                hit: part.id == highlightPartID))
            }
        } else {
            if let link = record.url {
                rows.append(Row(partID: nil, kind: "link", label: "Link · " + link,
                                url: URL(string: link), hit: false))
            }
            if FileManager.default.fileExists(atPath: store.file(record, "original").path) {
                rows.append(Row(partID: nil, kind: record.kind,
                                label: RecordLabels.partKindName(record.kind) + " · " + (record.filename ?? "Original"),
                                url: nil, hit: false))
            }
        }

        let scroll = NSScrollView(frame: NSRect(x: 0, y: 66, width: 560, height: 118))
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("part"))
        column.width = 540
        table.addTableColumn(column)
        table.headerView = nil
        table.dataSource = self
        table.delegate = self
        table.setAccessibilityIdentifier("detail-parts")
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        addSubview(scroll)

        status.frame = NSRect(x: 12, y: 42, width: 536, height: 18)
        status.font = .systemFont(ofSize: 11)
        status.textColor = .secondaryLabelColor
        status.setAccessibilityIdentifier("detail-status")
        addSubview(status)
        openButton.frame = NSRect(x: 12, y: 8, width: 92, height: 26)
        openButton.bezelStyle = .rounded
        openButton.target = self; openButton.action = #selector(openSelected)
        openButton.setAccessibilityIdentifier("detail-open")
        addSubview(openButton)
        previewButton.frame = NSRect(x: 112, y: 8, width: 92, height: 26)
        previewButton.bezelStyle = .rounded
        previewButton.target = self; previewButton.action = #selector(previewSelected)
        previewButton.keyEquivalent = " "
        previewButton.setAccessibilityIdentifier("detail-preview")
        addSubview(previewButton)

        for view in [info,textScroll,scroll,status] as [NSView] { view.autoresizingMask = [.width] }
        if rows.isEmpty {
            scroll.isHidden = true
            openButton.isHidden = true
            previewButton.isHidden = true
            textScroll.frame = NSRect(x: 14, y: 18, width: 532, height: 322)
        } else if texts.isEmpty {
            textScroll.isHidden = true
            scroll.frame = NSRect(x: 0, y: 66, width: 560, height: 274)
        }
        if let hit = rows.firstIndex(where: { $0.hit }) ?? rows.indices.first {
            table.selectRowIndexes(IndexSet(integer: hit), byExtendingSelection: false)
            table.scrollRowToVisible(hit)
        }
        updateButtons()
    }
    required init?(coder: NSCoder) { nil }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.contentMinSize = NSSize(width: 560, height: 580)
    }

    // Prefer the filename, then the URL, then a generic label. Keep internal IDs hidden.
    private static func label(_ part: ItemPart) -> String {
        RecordLabels.partKindName(part.kind) + " · " + (part.filename ?? part.url ?? "Original")
    }

    // Stage a temporary copy with the original filename and extension.
    func stagedCopy(_ row: Row) throws -> URL {
        guard let partID = row.partID else {
            // Earlier single-file records
            let source = store.file(record, "original")
            guard FileManager.default.fileExists(atPath: source.path) else { throw LocalFailure("This file is not on this Mac.") }
            return try stage(source, named: record.filename ?? "Original")
        }
        let source = store.file(record, "parts/" + partID)
        guard FileManager.default.fileExists(atPath: source.path) else { throw LocalFailure("This file is not on this Mac.") }
        let name = manifest.first { $0.id == partID }?.filename ?? "Original"
        return try stage(source, named: name)
    }
    private func stage(_ source: URL, named rawName: String) throws -> URL {
        var name = URL(fileURLWithPath: rawName).lastPathComponent
        if name.isEmpty || name == "." || name == ".." { name = "Original" }
        let dir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("jx-preview", isDirectory: true)
            .appendingPathComponent(record.id, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let target = dir.appendingPathComponent(UUID().uuidString.prefix(6).lowercased() + "-" + name)
        try? FileManager.default.removeItem(at: target)
        try FileManager.default.copyItem(at: source, to: target)
        return target
    }

    private var selectedRow: Row? {
        let row = table.selectedRow
        return (0..<rows.count).contains(row) ? rows[row] : nil
    }
    private func updateButtons() {
        guard let row = selectedRow else {
            openButton.isEnabled = false; previewButton.isEnabled = false; return
        }
        if row.kind == "link" {
            openButton.isEnabled = true; openButton.title = "Open link"; previewButton.isEnabled = false
        } else {
            openButton.isEnabled = true; openButton.title = "Open"; previewButton.isEnabled = true
        }
    }
    func tableViewSelectionDidChange(_ notification: Notification) { updateButtons() }

    @objc private func openSelected() {
        guard let row = selectedRow else { return }
        if row.kind == "link" {
            if let url = row.url { NSWorkspace.shared.open(url) }
            else { status.stringValue = "Invalid link." }
            return
        }
        do { NSWorkspace.shared.open(try stagedCopy(row)) }
        catch { status.stringValue = error.localizedDescription }
    }

    // Quick Look uses the same temporary copy with its original filename.
    @objc private func previewSelected() {
        guard let row = selectedRow else { return }
        do {
            let url = try stagedCopy(row)
            preview.items = [url]
            guard let panel = QLPreviewPanel.shared() else { return }
            panel.dataSource = preview
            panel.currentPreviewItemIndex = 0
            panel.makeKeyAndOrderFront(nil)
        } catch { status.stringValue = error.localizedDescription }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        let cell = NSTextField(labelWithString: (rows[row].hit ? "◆ " : "") + rows[row].label)
        cell.lineBreakMode = .byTruncatingMiddle
        if rows[row].hit { cell.textColor = .systemTeal }
        return cell
    }
}

final class PreviewSource: NSObject, QLPreviewPanelDataSource {
    var items: [URL] = []
    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { items.count }
    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! {
        items[index] as NSURL
    }
}
