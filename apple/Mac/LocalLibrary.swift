import AppKit

// Show the standalone library and each paired library. Merging requires a selection
// and an active pairing. Disconnected libraries remain available for browsing.
@MainActor
final class LocalLibraryView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    struct Library {
        let label: String
        let scope: String
        let store: LocalStore
        let isActive: Bool
    }
    private let picker = NSPopUpButton()
    private let table = NSTableView()
    private let status = NSTextField(labelWithString: "")
    private let mergeButton = NSButton(title: jxText("Merge selection"), target: nil, action: nil)
    private let reveal = NSButton(title: jxText("Show in Finder"), target: nil, action: nil)
    private let libraries: [Library]
    private let activeStore: LocalStore
    private var records: [LocalRecord] = []
    private var manifests: [String: [ItemPart]] = [:]   // Load each manifest once and reuse it across rows.
    var onMerged: (Int) -> Void = { _ in }

    init(activeStore: LocalStore, bound: [(scope: String, store: LocalStore)],
         standalone: LocalStore?) {
        self.activeStore = activeStore
        var list: [Library] = [Library(label: jxText("Current queue"), scope: "", store: activeStore, isActive: true)]
        if let standalone, standalone.root != activeStore.root {
            list.append(Library(label: jxText("Standalone library"), scope: "local", store: standalone, isActive: false))
        }
        for entry in bound where entry.store.root != activeStore.root {
            let short = String(entry.scope.split(separator: "-").prefix(2).joined(separator: "-").prefix(20))
            list.append(Library(label: jxText("Paired library ") + short, scope: entry.scope, store: entry.store, isActive: false))
        }
        self.libraries = list
        super.init(frame: NSRect(x: 0, y: 0, width: 620, height: 360))

        picker.frame = NSRect(x: 12, y: 326, width: 340, height: 26)
        picker.addItems(withTitles: list.map(\.label))
        picker.target = self; picker.action = #selector(switchLibrary)
        addSubview(picker)
        reveal.frame = NSRect(x: 490, y: 326, width: 118, height: 26)
        reveal.bezelStyle = .rounded
        reveal.target = self; reveal.action = #selector(revealLibrary)
        addSubview(reveal)

        let scroll = NSScrollView(frame: NSRect(x: 0, y: 64, width: 620, height: 256))
        for (identifier, width, label) in [("when", 132, jxText("Time")), ("kind", 60, jxText("Type")),
                                           ("body", 288, jxText("Content")), ("sync", 120, jxText("Sync"))] as [(String, CGFloat, String)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(identifier))
            column.width = width; column.title = label
            table.addTableColumn(column)
        }
        table.dataSource = self
        table.delegate = self
        table.allowsMultipleSelection = true
        table.setAccessibilityIdentifier("library-records")
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        addSubview(scroll)

        status.frame = NSRect(x: 12, y: 40, width: 596, height: 18)
        status.font = .systemFont(ofSize: 11)
        status.textColor = .secondaryLabelColor
        addSubview(status)
        mergeButton.frame = NSRect(x: 12, y: 8, width: 160, height: 26)
        mergeButton.bezelStyle = .rounded
        mergeButton.target = self; mergeButton.action = #selector(mergeSelection)
        mergeButton.setAccessibilityIdentifier("library-merge")
        addSubview(mergeButton)

        loadSelected()
    }
    required init?(coder: NSCoder) { nil }

    private var selectedLibrary: Library { libraries[min(picker.indexOfSelectedItem, libraries.count - 1)] }

    @objc private func switchLibrary() { loadSelected() }

    private func loadSelected() {
        let library = selectedLibrary
        records = (try? library.store.records()) ?? []
        manifests = Dictionary(uniqueKeysWithValues: records.compactMap { record in
            guard record.kind == "item", let manifest = try? library.store.itemManifest(record) else { return nil }
            return (record.id, manifest)
        })
        table.reloadData()
        let pending = records.filter(library.store.pending).count
        status.stringValue = library.isActive
            ? jxText("Current queue · %1$@ records · %2$@ pending", records.count, pending)
            : jxText("%1$@ · %2$@ records · Read only. Select records to merge.", library.label, records.count)
        updateMergeButton()
    }

    private func updateMergeButton() {
        let target = selectedLibrary
        let eligible = !target.isActive && Connection.current.identity != nil && table.selectedRowIndexes.count > 0
        mergeButton.isEnabled = eligible
        mergeButton.title = table.selectedRowIndexes.count > 1
            ? jxText("Merge %1$@ records", table.selectedRowIndexes.count) : jxText("Merge selection")
    }

    @objc private func revealLibrary() {
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: selectedLibrary.store.root.path)
    }

    @objc private func mergeSelection() {
        let source = selectedLibrary
        let ids = table.selectedRowIndexes.compactMap { $0 < records.count ? records[$0].id : nil }
        guard !ids.isEmpty else { return }
        // Confirm the merge separately from selecting records.
        let confirm = NSAlert()
        confirm.messageText = jxText("Merge %1$@ records into the paired library?", ids.count)
        confirm.informativeText = jxText("Jianxiang copies the files to this library. The source records in %1$@ stay intact.", source.label)
        confirm.addButton(withTitle: jxText("Merge")); confirm.addButton(withTitle: jxText("Cancel"))
        guard confirm.runModal() == .alertFirstButtonReturn else { return }
        do {
            let merged = try activeStore.merge(ids, from: source.store)
            status.stringValue = jxText("Merged %1$@ records and copied their files.", merged.count)
            onMerged(merged.count)
            loadSelected()
        } catch { status.stringValue = error.localizedDescription }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { records.count }
    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        let record = records[row]
        let text: String
        switch column?.identifier.rawValue {
        case "when": text = RecordLabels.localTime(record.capturedAt)
        case "kind": text = RecordLabels.kindName(record, parts: manifests[record.id])
        case "sync": text = selectedLibrary.store.pending(record) ? jxText("Pending") : jxText("Synced")
        default: text = RecordLabels.title(record, store: selectedLibrary.store, manifest: manifests[record.id])
        }
        let cell = NSTextField(labelWithString: text)
        cell.lineBreakMode = .byTruncatingTail
        return cell
    }
    func tableViewSelectionDidChange(_ notification: Notification) { updateMergeButton() }
}
