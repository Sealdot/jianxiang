import AppKit
import SwiftUI

enum ArchiveBridge {
    static let chooseKnowledgeVault = Notification.Name("JXChooseKnowledgeVault")
    static let runKnowledgeArchives = Notification.Name("JXRunKnowledgeArchives")
    static let archiveLocalRecords = Notification.Name("JXArchiveLocalRecords")
    static func archive(_ ids: [String]) {
        NotificationCenter.default.post(name: archiveLocalRecords, object: nil, userInfo: ["ids": ids])
    }
}

struct SearchHit {
    let id: String
    let kind: String
    let source: String
    let capturedAt: String
    let summary: String
    let evidence: [String]
    var remote = false
    var partID: String? = nil
    var record: LocalRecord?
    var match: NativeRemoteHit?
    var kindLabel = ""
    var timeLabel = ""
    var category: TimelineKind?
    var starred = false
    var caption = ""
}

enum RecordLabels {
    private static let clockLock = NSLock()
    private static let clock: DateFormatter = {
        let format = DateFormatter()
        format.dateFormat = "yyyy-MM-dd HH:mm"
        format.locale = Locale(identifier: "en_US_POSIX")
        return format
    }()

    static func localTime(_ stamp: String, timeZone: TimeZone = .current) -> String {
        guard let date = LocalSearch.capturedDate(stamp) else {
            let raw = stamp.trimmingCharacters(in: .whitespaces)
            return raw.isEmpty ? "—" : raw
        }
        clockLock.lock()
        defer { clockLock.unlock() }
        clock.timeZone = timeZone
        return clock.string(from: date)
    }

    static func partKindName(_ kind: String) -> String {
        ["text": jxText("Text"), "link": jxText("Link"), "image": jxText("Image"), "pdf": "PDF",
         "file": jxText("File"), "thought": jxText("Thought"), "thoughts": jxText("Thought"), "book": jxText("Book"),
         "card": jxText("Book"), "cards": jxText("Book"), "capture": jxText("Bookmark"), "captures": jxText("Bookmark"),
         "item": jxText("Record"), "items": jxText("Record")][kind] ?? jxText("Record")
    }

    static func kindName(_ record: LocalRecord, parts: [ItemPart]?) -> String {
        switch record.kind {
        case "thought": return jxText("Thought")
        case "link": return jxText("Bookmark")
        case "item":
            guard let parts, !parts.isEmpty else { return jxText("Record") }
            let kinds = Set(parts.map(\.kind))
            if kinds.count == 1, let kind = kinds.first { return partKindName(kind) }
            return jxText("Mixed")
        default: return partKindName(record.kind)
        }
    }
    static func kindName(_ record: LocalRecord, store: LocalStore) -> String {
        kindName(record, parts: record.kind == "item" ? try? store.itemManifest(record) : nil)
    }

    static func remoteKindName(_ kind: String) -> String {
        jxText("Remote · ") + (["item": jxText("Record"), "items": jxText("Record")][kind] ?? partKindName(kind))
    }

    static func title(_ record: LocalRecord, store: LocalStore,
                      manifest: [ItemPart]? = nil) -> String {
        if record.kind == "item", let parts = manifest ?? (try? store.itemManifest(record)) {
            let sorted = parts.sorted { $0.position < $1.position }
            for part in sorted where part.kind == "text" {
                if let text = part.text, let line = firstLine(text) { return line }
            }
            if let url = sorted.compactMap(\.url).first { return url }
            if let name = sorted.compactMap(\.filename).first { return name }
            return kindName(record, parts: sorted)
        }
        if let text = record.text, let line = firstLine(text) { return line }
        if let url = record.url { return url }
        if let name = record.filename { return name }
        return kindName(record, parts: nil)
    }
    static func firstLine(_ text: String) -> String? {
        text.split(omittingEmptySubsequences: false) { $0.isNewline }
            .map(String.init)
            .first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            .map { String($0.prefix(60)) }
    }

    static func meta(_ record: LocalRecord, store: LocalStore) -> String {
        var meta = record.source + " · " + localTime(record.capturedAt)
        let collections = NativeLibrary.collections(record, store: store)
        if !collections.isEmpty { meta += jxText(" · Collections: ") + collections.joined(separator: ", ") }
        let annotations = NativeLibrary.annotations(record, store: store)
        if !annotations.isEmpty { meta += jxText(" · Annotations: ") + annotations.joined(separator: ", ") }
        return meta
    }
}

enum LocalSearch {
    static func capturedDate(_ stamp: String) -> Date? {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = iso.date(from: stamp) { return date }
        iso.formatOptions = [.withInternetDateTime]
        return iso.date(from: stamp)
    }

    static func snippet(_ value: String, around needle: String) -> String {
        guard let range = value.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) else {
            return String(value.prefix(70)).replacingOccurrences(of: "\n", with: " ")
        }
        let lower = value.index(range.lowerBound, offsetBy: -25, limitedBy: value.startIndex) ?? value.startIndex
        let upper = value.index(range.upperBound, offsetBy: 45, limitedBy: value.endIndex) ?? value.endIndex
        return String(value[lower..<upper]).replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
    }

    private static func evidence(_ store: LocalStore, _ record: LocalRecord, _ needle: String,
                                 manifest: [ItemPart]?, links: [IndexedLink]) -> (labels: [String], partID: String?) {
        var found: [String] = []
        var matchedPart: String?
        func add(_ field: String, _ value: String?) {
            guard let value,
                  value.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil else { return }
            found.append(field + " · " + snippet(value, around: needle))
        }
        for link in links {
            let entry = link.entry
            let before = found.count
            if let page = entry?.article {
                add(jxText("Article title"), page.title)
                add(jxText("WeChat account"), page.account)
                add(jxText("Saved article"), page.body)
            } else if link.source == .douyin {
                add(jxText("Source"), link.label(entry))
                if let video = entry?.video {
                    add(jxText("Douyin creator"), video.author)
                    add(jxText("Caption"), video.description)
                    add(jxText("Video ID"), video.id)
                }
            }
            if before < found.count && matchedPart == nil { matchedPart = link.partID }
        }
        add(jxText("Original text"), record.text)
        add(jxText("Link"), record.url)
        add(jxText("Filename"), record.filename)
        add(jxText("Source"), record.source)
        if let ocr = store.recognized(record) {
            add("OCR", ocr.text)
            add(jxText("Detected book title"), ocr.candidate)
        }
        add(jxText("Confirmed book title"), store.confirmedTitle(record))
        if let clue = try? store.clueOperations(record).last?.changes["clue"] { add(jxText("Hint"), clue) }
        for name in NativeLibrary.collections(record, store: store) { add(jxText("Collection"), name) }
        for note in NativeLibrary.annotations(record, store: store) { add(jxText("Annotation"), note) }
        if record.kind == "item", let manifest = manifest ?? (try? store.itemManifest(record)) {
            for part in manifest {
                let countBefore = found.count
                add(jxText("Part text"), part.text)
                add(jxText("Part link"), part.url)
                add(jxText("Part filename"), part.filename)
                if let text = try? String(contentsOf: store.file(record, "ocr-" + part.id + ".txt"),
                                          encoding: .utf8) { add("OCR", text) }
                if let title = try? String(contentsOf: store.file(record, "candidate-" + part.id + ".txt"),
                                           encoding: .utf8) { add(jxText("Detected book title"), title) }
                if let data = try? Data(contentsOf: store.file(record, ".ocr-" + part.id)),
                   let ocr = try? JSONDecoder().decode(Recognition.self, from: data) {
                    add("OCR", ocr.text)
                    add(jxText("Detected book title"), ocr.candidate)
                }
                if matchedPart == nil, countBefore < found.count { matchedPart = part.id }
            }
        }
        return (found, matchedPart)
    }

    static func kindFamilies(_ store: LocalStore, _ record: LocalRecord) -> Set<String> {
        switch record.kind {
        case "thought", "text": return ["text"]
        case "link": return ["link"]
        case "image": return ["image"]
        case "item": return Set((try? store.itemManifest(record))?.map(\.kind) ?? [])
        default: return [record.kind]
        }
    }

    static func search(_ store: LocalStore, query: String, type: String = "",
                       collection: String = "", since: Date? = nil) throws -> [SearchHit] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return try store.records().compactMap { record in
            try Task.checkCancellation()
            let manifest = record.kind == "item" ? try? store.itemManifest(record) : nil
            if !type.isEmpty {
                let families: Set<String> = record.kind == "item"
                    ? Set((manifest ?? []).map(\.kind)) : kindFamilies(store, record)
                if !families.contains(type) { return nil }
            }
            if !collection.isEmpty, !NativeLibrary.collections(record, store: store).contains(collection) { return nil }
            if let since, let at = capturedDate(record.capturedAt), at < since { return nil }
            let fact = TimelineFact(record, store: store, parts: manifest ?? [])
            let state = (try? TimelineState.read(store, record.id)) ?? TimelineState()
            let category = state.category(fact)
            let links = IndexedLink.links(store, record, parts: manifest)
            let first = links.first
            let cached = first?.entry
            let original = fact.displayTitle(state.synced?.summary)
            let title = first?.title(original, cached, record, manifest ?? []) ?? original
            var match = needle.isEmpty ? (labels: ["Recent"], partID: nil as String?) : evidence(store, record, needle, manifest: manifest, links: links)
            if match.labels.isEmpty && title.localizedCaseInsensitiveContains(needle) {
                match.labels = [jxText("Title · ") + title]
            }
            if match.labels.isEmpty && category.label.localizedCaseInsensitiveContains(needle) {
                match.labels = [jxText("Category · ") + category.label]
            }
            guard !match.labels.isEmpty else { return nil }
            let fallbackKind = RecordLabels.kindName(record, parts: manifest)
            let kind = (manifest?.count ?? 1) == 1 ? (first?.label(cached) ?? fallbackKind) : fallbackKind
            let raw = RecordLabels.title(record, store: store, manifest: manifest)
            return SearchHit(id: record.id, kind: record.kind, source: record.source,
                             capturedAt: record.capturedAt,
                             summary: title,
                             evidence: match.labels,
                             remote: false, partID: match.partID, record: record,
                             kindLabel: kind,
                             timeLabel: RecordLabels.localTime(record.capturedAt),
                             category: category, starred: state.starred,
                             caption: first?.caption(cached) ?? (raw.contains(title) ? (state.manual == nil ? fact.reason : jxText("Chosen by you")) : raw))
        }
    }

    static func collections(_ store: LocalStore) -> [String] {
        var all = Set<String>()
        for record in (try? store.records()) ?? [] {
            all.formUnion(NativeLibrary.collections(record, store: store))
        }
        return all.sorted()
    }
}

extension SearchHit {
    // A short leading context keeps the actual match visible at the minimum window width.
    // Full evidence remains available to the reader and to accessibility tools.
    func preview(matching term: String) -> AttributedString {
        let text = evidence == ["Recent"] ? caption : evidence.joined(separator: " · ")
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        guard !term.isEmpty, let match = text.range(of: term, options: options) else {
            return AttributedString(text)
        }
        let start = text.index(match.lowerBound, offsetBy: -9, limitedBy: text.startIndex) ?? text.startIndex
        var output = AttributedString((start == text.startIndex ? "" : "…") + text[start...])
        if let range = output.range(of: term, options: options) {
            output[range].backgroundColor = ReaderTheme.tint.opacity(0.22)
            output[range].foregroundColor = .primary
            output[range].inlinePresentationIntent = .stronglyEmphasized
        }
        return output
    }
}

private struct TimelineRow: View {
    let hit: SearchHit
    let term: String
    var body: some View {
        HStack(spacing: 18) {
            VStack(alignment: .leading, spacing: 5) {
                Text(hit.timeLabel).font(.caption.monospacedDigit())
                Text(hit.remote ? jxText("Remote · ") + hit.kindLabel : hit.kindLabel).font(.caption2)
            }.foregroundStyle(.secondary).frame(width: 122, alignment: .leading)
            VStack(alignment: .leading, spacing: 5) {
                Text(hit.summary).font(.system(size: 15, weight: .medium)).lineLimit(1)
                Text(hit.preview(matching: term))
                    .font(.callout).foregroundStyle(.secondary).lineLimit(term.isEmpty ? 1 : 2)
                    .help(hit.evidence == ["Recent"] ? hit.caption : hit.evidence.joined(separator: " · "))
            }.frame(maxWidth: .infinity, alignment: .leading)
            if hit.starred { Image(systemName: "star.fill").foregroundStyle(.orange).accessibilityLabel(jxText("Starred")) }
            if let kind = hit.category { TimelineBadge(kind: kind).fixedSize() }
        }.padding(.horizontal, 10).frame(maxHeight: .infinity).allowsHitTesting(false)
    }
}

// Opening the timeline from the menu bar must hand off keyboard focus even
// when the previous application still owns activation.
@MainActor
final class TimelineWindow: NSPanel {
    override var canBecomeKey: Bool { true }

    init(timeline: QuickFindView) {
        super.init(contentRect: timeline.bounds, styleMask: [.titled, .closable, .resizable, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = false
        isFloatingPanel = false
        level = .normal
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        contentView = timeline
        center()
    }
    required init?(coder: NSCoder) { nil }
}

// AppKit can replace bezelColor with a blue default key or inactive grey.
// Keep the NSButton actions, keyboard handling, hit testing and accessible title.
final class ReaderAction: NSButton {
    override func draw(_ dirtyRect: NSRect) {
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let fill = isEnabled ? ReaderTheme.accent : NSColor.quaternaryLabelColor
        let ink: NSColor = isEnabled ? (dark ? .black : .white) : .secondaryLabelColor
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 1), xRadius: 7, yRadius: 7)
        fill.setFill()
        shape.fill()
        if isHighlighted { NSColor.black.withAlphaComponent(0.14).setFill(); shape.fill() }
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13, weight: .medium),
                                                     .foregroundColor: ink]
        let text = title as NSString
        let size = text.size(withAttributes: attrs)
        let x = (bounds.width - size.width - (image == nil ? 0 : 19)) / 2
        text.draw(at: NSPoint(x: x.rounded(), y: ((bounds.height-size.height)/2).rounded()), withAttributes: attrs)
        if let image, let symbol = image.withSymbolConfiguration(
            NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold).applying(.init(paletteColors: [ink]))) {
            symbol.isTemplate = false
            symbol.draw(in: NSRect(x: x + size.width + 6, y: (bounds.height-13)/2, width: 13, height: 13))
        }
    }
}

// Preserve the system field editor and keyboard behavior, including Tab focus.
private final class LibrarySearchField: NSSearchField {
    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if let editor = currentEditor() as? NSTextView {
            editor.insertionPointColor = ReaderTheme.accent
            editor.selectedTextAttributes = [.backgroundColor: ReaderTheme.selection]
        }
        needsDisplay = true
        return accepted
    }
    override func textDidEndEditing(_ notification: Notification) {
        super.textDidEndEditing(notification)
        needsDisplay = true
    }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if let editor = currentEditor(), window?.firstResponder === editor {
            ReaderTheme.accent.setStroke()
            let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 12, yRadius: 12)
            path.lineWidth = 1.6
            path.stroke()
        }
    }
}

final class LibrarySelection: NSTableRowView {
    override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none else { return }
        ReaderTheme.selection.setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 8, yRadius: 8).fill()
    }
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
}

@MainActor
final class QuickFindView: NSView, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    var onCapture: (() -> Void)?
    private let startCapture = NSButton(title: jxText("Quick Capture"), target: nil, action: nil)
    @objc private func writeNote() { onCapture?() }

    private let query = LibrarySearchField()
    private let typeFilter = NSPopUpButton()
    private let collectionFilter = NSPopUpButton()
    private let timeFilter = NSPopUpButton()
    private let table = NSTableView()
    private let status = NSTextField(labelWithString: "")
    private let archive = NSButton(title: jxText("Archive…"), target: nil, action: nil)
    private let openButton = ReaderAction(title: jxText("Open"), target: nil, action: nil)
    private let store: LocalStore
    private var results: [SearchHit] = []
    private var searchTask: Task<Void, Never>?
    private var detailWindow: NSWindow?
    private let reading = ReadingSession()

    private let starred = NSButton(title: jxText("Stars"), target: nil, action: nil)
    private let pending = NSButton(title: jxText("To sort"), target: nil, action: nil)
    private var latestCapture: LocalRecord?
    private var resultsReady = false
    private let receipt = NSTextField(labelWithString: "")
    private let visit = NSButton(title: jxText("Open last save"), target: nil, action: nil)
    private let reset = NSButton(title: jxText("Show all"), target: nil, action: nil)
    private let showReading = NSButton(title: jxText("WeRead"), target: nil, action: nil)
    @objc private func openReading() { WRReader.shared.open() }
    private let advanced = NSButton(title: jxText("Filter"), target: nil, action: nil)
    private let scroll = NSScrollView()
    private var fetchTask: Task<Void, Never>?
    private var collectionsTask: Task<Void, Never>?
    private var cachedCollections: [String] = []

    init(store: LocalStore) {
        self.store = store
        super.init(frame: NSRect(x: 0, y: 0, width: 734, height: 558))

        query.focusRingType = .none
        query.placeholderString = jxText("Search notes, books and links")
        query.delegate = self
        query.setAccessibilityIdentifier("find-query")
        addSubview(query)
        startCapture.target = self
        startCapture.action = #selector(writeNote)
        startCapture.bezelStyle = .rounded
        startCapture.image = NSImage(systemSymbolName: "square.and.pencil", accessibilityDescription: nil)
        startCapture.imagePosition = .imageLeading
        startCapture.keyEquivalent = "n"
        startCapture.keyEquivalentModifierMask = .command
        startCapture.setAccessibilityIdentifier("timeline-capture")
        addSubview(startCapture)
        for (index, button) in [starred, pending, advanced].enumerated() {
            button.bezelStyle = .rounded
            button.setButtonType(.pushOnPushOff)
            button.setAccessibilityIdentifier(["find-starred","find-pending","find-advanced"][index])
            button.image = NSImage(systemSymbolName: ["star", "circle.dotted", "line.3.horizontal.decrease"][index], accessibilityDescription: nil)
            button.imagePosition = .imageLeading
            button.target = self
            button.action = #selector(refilter)
            addSubview(button)
        }
        typeFilter.addItems(withTitles: [jxText("All types"), jxText("Text"), jxText("Link"), jxText("Image"), "PDF", jxText("File")])
        if !MacRuntimeProfile.isPreview && Connection.current.identity == nil { typeFilter.addItem(withTitle:jxText("WeRead")) }
        showReading.target = self
        showReading.action = #selector(openReading)
        showReading.bezelStyle = .rounded
        showReading.image = NSImage(systemSymbolName: "books.vertical", accessibilityDescription: nil)
        showReading.imagePosition = .imageLeading
        showReading.toolTip = jxText("Connect WeRead or open your books on this Mac")
        showReading.setAccessibilityIdentifier("open-weread")
        addSubview(showReading)
        timeFilter.addItems(withTitles: [jxText("Any time"), jxText("Today"), jxText("Last 7 days"), jxText("Last 30 days")])
        for (index, filter) in [typeFilter, collectionFilter, timeFilter].enumerated() {
            filter.target = self
            filter.action = #selector(refilter)
            filter.setAccessibilityIdentifier(["find-type","find-collection","find-time"][index])
            addSubview(filter)
        }

        receipt.font = .systemFont(ofSize: 13, weight: .medium)
        receipt.textColor = .labelColor
        receipt.lineBreakMode = .byTruncatingTail
        receipt.setAccessibilityIdentifier("timeline-receipt")
        visit.target = self
        visit.action = #selector(openLatest)
        visit.setAccessibilityIdentifier("timeline-latest")
        reset.target = self
        reset.action = #selector(resetFilters)
        reset.setAccessibilityIdentifier("timeline-clear")
        for control in [receipt as NSView, visit, reset] {
            control.isHidden = true
            addSubview(control)
        }

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("body"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.headerView = nil
        table.style = .inset
        table.rowHeight = 68
        table.dataSource = self
        table.delegate = self
        table.allowsMultipleSelection = true
        table.setAccessibilityIdentifier("find-results")
        table.target = self
        table.doubleAction = #selector(openSelection)
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        addSubview(scroll)

        status.font = .systemFont(ofSize: 12)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail
        status.setAccessibilityIdentifier("find-status")
        addSubview(status)
        openButton.bezelStyle = .rounded
        openButton.isBordered = false
        openButton.target = self; openButton.action = #selector(openSelection)
        openButton.toolTip = jxText("Double-click a result or press Return to open")
        openButton.keyEquivalent = "\r"
        openButton.setAccessibilityIdentifier("find-open")
        addSubview(openButton)
        archive.bezelStyle = .rounded
        archive.target = self; archive.action = #selector(archiveSelection)
        archive.isHidden = true
        archive.setAccessibilityIdentifier("find-archive")
        addSubview(archive)
        collectionFilter.addItem(withTitle: jxText("All collections"))
        NotificationCenter.default.addObserver(self, selector: #selector(refresh),
            name: Notification.Name("JXTimelineRefresh"), object: nil)
        refresh()
    }
    required init?(coder: NSCoder) { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window {
            window.initialFirstResponder = query
            window.contentMinSize = NSSize(width: 560, height: 310)
            NotificationCenter.default.addObserver(self, selector: #selector(closeDetail),
                                                   name: NSWindow.willCloseNotification, object: window)
        }
    }

    @objc private func closeDetail() {
        searchTask?.cancel()
        collectionsTask?.cancel()
        fetchTask?.cancel()
        detailWindow?.close()
        detailWindow = nil
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.textBackgroundColor.setFill()
        dirtyRect.fill()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        let width = bounds.width, top = bounds.height - 42
        query.frame = NSRect(x: 20,y: top,width: width - 310,height: 26)
        for (index, button) in [starred,pending,advanced].enumerated() {
            button.frame = NSRect(x: width - [280,196,98][index],y: top - 1,width: index == 1 ? 96 : 82,height: 28)
        }
        let show = advanced.state == .on
        let stride = min(215, floor((width - 32) / 3))
        for (index, filter) in [typeFilter,collectionFilter,timeFilter].enumerated() {
            filter.isHidden = !show
            filter.frame = NSRect(x: 18 + CGFloat(index) * stride,y: top - 34,width: stride - 6,height: 26)
        }
        showReading.isHidden = MacRuntimeProfile.isPreview
        let bottom = top - (show ? 42 : 8)
        receipt.frame = NSRect(x: 22, y: bottom - 26, width: width - 284, height: 20)
        visit.frame = NSRect(x: width - 261, y: bottom - 31, width: 130, height: 28)
        reset.frame = NSRect(x: width - 130, y: bottom - 31, width: 116, height: 28)
        scroll.frame = NSRect(x: 10,y: 50,width: width - 20,height: max(0,bottom - 56 - (receipt.isHidden ? 0 : 38)))
        startCapture.frame = NSRect(x: 14, y: 12, width: 130, height: 28)
        showReading.frame = NSRect(x: 150, y: 12, width: 106, height: 28)
        openButton.frame = NSRect(x: width - 98, y: 12, width: 82, height: 28)
        archive.frame = NSRect(x: width - 212, y: 12, width: 112, height: 28)
        let statusLeft: CGFloat = showReading.isHidden ? 152 : 264
        let statusRight = (archive.isHidden ? openButton : archive).frame.minX - 8
        status.frame = NSRect(x: statusLeft, y: 17, width: max(0, statusRight - statusLeft), height: 18)
    }

    // Keep the filtered view intact. Only a record saved into this very store can appear here.
    func didCapture(_ record: LocalRecord, in source: LocalStore) {
        guard source.root.standardizedFileURL == store.root.standardizedFileURL else { return }
        latestCapture = record
        refresh()
    }

    @objc private func openLatest() {
        guard let record = latestCapture else { return }
        fetchTask?.cancel()
        showDetail(record, highlight: nil)
    }

    @objc private func resetFilters() {
        table.deselectAll(nil)
        query.stringValue = ""
        if starred.state == .off && pending.state == .off && typeParam.isEmpty && collectionParam.isEmpty && sinceDate == nil {
            runSearch()
            return
        }
        starred.state = .off
        pending.state = .off
        advanced.state = .off
        [typeFilter, timeFilter, collectionFilter].forEach { $0.selectItem(at: 0) }
        collectionsTask?.cancel()
        refilter()
    }

    private func updateReceipt() {
        let searching = !query.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let filtered = starred.state == .on || pending.state == .on || !typeParam.isEmpty
            || !collectionParam.isEmpty || sinceDate != nil
        if let recent = latestCapture, results.contains(where: { $0.id == recent.id && !$0.remote }) {
            latestCapture = nil
        }
        let constrained = searching || filtered
        let hiddenNew = constrained && latestCapture != nil
        let show = hiddenNew || (constrained && results.isEmpty)
        reset.title = searching ? (filtered ? jxText("Clear both") : jxText("Clear search")) : jxText("Clear filters")
        if !hiddenNew { receipt.stringValue = jxText("No matches") }
        else if searching && filtered { receipt.stringValue = jxText("Saved · Search and filters active") }
        else if searching { receipt.stringValue = jxText("Saved · Outside this search") }
        else { receipt.stringValue = jxText("Saved · Hidden by filters") }
        receipt.isHidden = !show
        visit.isHidden = !hiddenNew
        reset.isHidden = !show
        needsLayout = true
    }

    @objc private func refresh() {
        showReading.setAccessibilityLabel(WRReader.shared.hasLibrary ? jxText("Open WeRead library") : jxText("Connect WeRead"))
        if advanced.state == .on { reloadCollections() }
        runSearch()
    }

    private func reloadCollections() {
        collectionsTask?.cancel()
        collectionsTask = Task { [weak self, store] in
            let names = await Task.detached(priority: .utility) { LocalSearch.collections(store) }.value
            guard !Task.isCancelled, let self, self.cachedCollections != names else { return }
            self.cachedCollections = names
            let selected = self.collectionParam
            self.collectionFilter.removeAllItems()
            self.collectionFilter.addItem(withTitle: jxText("All collections"))
            self.collectionFilter.addItems(withTitles: names)
            if !selected.isEmpty {
                if names.contains(selected) { self.collectionFilter.selectItem(withTitle: selected) }
                else { self.runSearch() }
            }
        }
    }

    private var typeParam: String {
        ["", "text", "link", "image", "pdf", "file", "weread"][max(0, typeFilter.indexOfSelectedItem)]
    }
    private var collectionParam: String {
        let index = collectionFilter.indexOfSelectedItem
        return index > 0 ? collectionFilter.itemTitle(at: index) : ""
    }
    private var sinceDate: Date? {
        let days: TimeInterval
        switch timeFilter.indexOfSelectedItem {
        case 1: return Calendar.current.startOfDay(for: Date())
        case 2: days = 7
        case 3: days = 30
        default: return nil
        }
        return Date().addingTimeInterval(-days * 86400)
    }
    private var sinceParam: String {
        guard let sinceDate else { return "" }
        let format = DateFormatter()
        format.dateFormat = "yyyy-MM-dd"
        return format.string(from: sinceDate)
    }

    @objc private func refilter() {
        for button in [starred, pending, advanced] {
            button.bezelColor = button.state == .on ? ReaderTheme.accent : nil
            button.contentTintColor = button.state == .on ? ReaderTheme.accent : nil
        }
        starred.image = NSImage(systemSymbolName: starred.state == .on ? "star.fill" : "star", accessibilityDescription: nil)
        pending.image = NSImage(systemSymbolName: pending.state == .on ? "checkmark.circle.fill" : "circle.dotted", accessibilityDescription: nil)
        needsLayout = true
        if advanced.state == .on { reloadCollections() }
        advanced.title = (typeParam.isEmpty && collectionParam.isEmpty && sinceDate == nil) ? jxText("Filter") : jxText("Filter •")
        runSearch()
    }
    func controlTextDidChange(_ obj: Notification) {
        table.deselectAll(nil)
        resultsReady = false
        openButton.isEnabled = false
        searchTask?.cancel()
        searchTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 180_000_000)
            guard !Task.isCancelled else { return }
            self?.runSearch()
        }
    }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
        if textView.hasMarkedText() { return false }
        if command == #selector(NSResponder.insertNewline(_:)) {
            if resultsReady && !results.isEmpty {
                if table.selectedRow < 0 { table.selectRowIndexes(IndexSet(integer:0),byExtendingSelection:false) }
                openSelection()
            } else { runSearch() }
            return true
        }
        if command == #selector(NSResponder.moveDown(_:)) {
            if !results.isEmpty {
                table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
                window?.makeFirstResponder(table)
            }
            return true
        }
        return false
    }

    private func runSearch() {
        searchTask?.cancel()
        let snapshot = query.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let type = typeParam, since = sinceParam, collection = collectionParam, day = sinceDate
        let onlyStars = starred.state == .on, onlyPending = pending.state == .on
        resultsReady = false
        openButton.isEnabled = false
        let includeBooks = !onlyStars && !onlyPending && collection.isEmpty &&
            (type == "weread" || (type.isEmpty && !snapshot.isEmpty)) && Connection.current.identity == nil
        let books = includeBooks ? WRReader.shared.library : nil
        let local = Task.detached(priority: .userInitiated) { [store] in
            var hits = type == "weread" ? [] : try LocalSearch.search(store, query: snapshot, type: type, collection: collection, since: day)
                .filter { (!onlyStars || $0.starred) && (!onlyPending || $0.category == .pending) }
            try Task.checkCancellation()
            if let books { hits += books.searchHits(snapshot, since:day) }
            return hits
        }
        searchTask = Task { [weak self] in
            do {
                let rows = try await withTaskCancellationHandler { try await local.value } onCancel: { local.cancel() }
                guard let self, !Task.isCancelled else { return }
                self.reloadRows(rows)
                self.status.stringValue = rows.isEmpty
                    ? (snapshot.isEmpty && !onlyStars && !onlyPending && type.isEmpty && collection.isEmpty && day == nil ?
                       jxText("Capture your first thought from the menu bar") : jxText("No matching records"))
                    : (rows.count == 1 ? jxText("1 result") : jxText("%1$@ results", rows.count))
            } catch {
                if !Task.isCancelled {
                    self?.reloadRows([])
                    self?.status.stringValue = error.localizedDescription
                }
                return
            }
            guard let self, !snapshot.isEmpty, !onlyStars, !onlyPending, type != "weread",
                  NativeLibrary.matchesScope(self.store, .current) else { return }
            do {
                let rows = try await NativeLibrary.lookup(snapshot, connection: .current,
                                                        type: type, since: since, collectionID: collection)
                guard !Task.isCancelled else { return }
                let covered = Set(self.results.filter { $0.kind == "item" }.map(\.id))
                let uncovered = rows.filter { $0.kind != "items" || !covered.contains($0.id) }
                let extras = uncovered.map { row in
                    SearchHit(id: row.id, kind: row.kind, source: jxText("Remote"),
                              capturedAt: row.capturedAt,
                              summary: row.title.isEmpty || row.title == row.id ? RecordLabels.partKindName(row.kind) : row.title,
                              evidence: [jxText("Server match · ") + row.evidence + jxText(" · Not on this Mac")],
                              remote: true, partID: row.partID, record: nil, match: row,
                              kindLabel: RecordLabels.remoteKindName(row.kind),
                              timeLabel: RecordLabels.localTime(row.capturedAt),
                              category: row.timelineKind.flatMap(TimelineKind.init(rawValue:)))
                }
                self.reloadRows(self.results + extras)
                self.status.stringValue = uncovered.isEmpty
                    ? jxText("%1$@ local · Server checked", self.results.count)
                    : jxText("%1$@ local · %2$@ remote", self.results.count - uncovered.count, uncovered.count)
            } catch {
                if !Task.isCancelled {
                    self.status.stringValue = jxText("%1$@ local · Remote search failed: ", self.results.count) + error.localizedDescription
                }
            }
        }
    }

    // MARK: table
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        LibrarySelection()
    }
    func numberOfRows(in tableView: NSTableView) -> Int { results.count }
    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        NSHostingView(rootView: TimelineRow(hit: results[row], term: query.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)))
    }

    private func reloadRows(_ incoming: [SearchHit]) {
        // An asynchronous refresh can insert or move rows. Keep selection by identity.
        func identity(_ hit: SearchHit) -> String {
            (hit.remote ? "remote/" : "local/") + hit.kind + "/" + hit.id
        }
        let selection = Set(table.selectedRowIndexes.compactMap { row in
            results.indices.contains(row) ? identity(results[row]) : nil
        })
        results = incoming.map { ($0, LocalSearch.capturedDate($0.capturedAt) ?? .distantPast) }
            .sorted { $0.1 > $1.1 }.map { $0.0 }
        updateReceipt()
        table.deselectAll(nil)
        table.reloadData()
        if !selection.isEmpty {
            let retained = IndexSet(results.indices.filter { selection.contains(identity(results[$0])) })
            table.selectRowIndexes(retained, byExtendingSelection: false)
        }
        resultsReady = true
        openButton.isEnabled = table.selectedRow >= 0
    }
    func tableViewSelectionDidChange(_ notification: Notification) {
        openButton.isEnabled = resultsReady && table.selectedRow >= 0
        let local = selectedLocal().count
        archive.isHidden = local == 0
        needsLayout = true
        archive.title = local > 1 ? jxText("Archive %1$@…", local) : jxText("Archive…")
    }

    private func selectedLocal() -> [SearchHit] {
        table.selectedRowIndexes.compactMap { row -> SearchHit? in
            guard row < results.count, !results[row].remote, results[row].kind != "weread" else { return nil }
            return results[row]
        }
    }

    @objc func openSelection() {
        guard openButton.isEnabled else { return }
        fetchTask?.cancel()
        let row = table.clickedRow >= 0 && table.selectedRowIndexes.contains(table.clickedRow)
            ? table.clickedRow : max(0, table.selectedRow)
        guard row < results.count else { return }
        if table.selectedRow < 0 { table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) }
        let hit = results[row]
        if hit.kind == "weread" { WRReader.shared.open(id:hit.id,term:query.stringValue) }
        else if hit.remote { fetchRemote(hit) }
        else if let record = hit.record { showDetail(record, highlight: hit.partID, term: query.stringValue) }
    }

    private func fetchRemote(_ hit: SearchHit) {
        let connection = Connection.current
        guard NativeLibrary.matchesScope(store, connection), !connection.key.isEmpty else {
            status.stringValue = jxText("Connect a device to retrieve remote records.")
            return
        }
        if let match = hit.match, match.kind != "items" {
            let hosted = NSHostingView(rootView: NativeLegacyView(hit: match, connection: connection, store: store))
            hosted.frame = NSRect(x: 0, y: 0, width: 570, height: 460)
            showView(hosted, title: jxText("Earlier records"))
            return
        }
        status.stringValue = jxText("Retrieving files from your paired library…")
        let snapshot = query.stringValue
        fetchTask?.cancel()
        fetchTask = Task { [weak self, store] in
            do {
                let record = try await NativeLibrary.fetch(hit.id, connection: connection, store: store, match: hit.match)
                guard let self, !Task.isCancelled, self.window?.isVisible == true,
                      NativeLibrary.matchesScope(store, connection) else { return }
                self.showDetail(record, highlight: hit.partID, term: snapshot)
                if self.query.stringValue == snapshot { self.runSearch() }
            } catch {
                if !Task.isCancelled { self?.status.stringValue = error.localizedDescription }
            }
        }
    }

    private func showDetail(_ record: LocalRecord, highlight partID: String?, term: String = "") {
        let view = RecordDetailView(record: record, store: store, highlightPartID: partID, searchTerm: term, reading: reading)
        view.onRelated = { [weak self] link in
            guard let self, link.valid else { return }
            self.fetchTask?.cancel()
            if link.kind == "items", let local = try? self.store.records().first(where: { $0.id == link.id }) {
                self.showDetail(local,highlight: nil)
            } else {
                let remote = NativeRemoteHit(id: link.id,title: link.title,evidence: link.reason,
                                             partID: nil,capturedAt: "",kind: link.kind)
                self.fetchRemote(SearchHit(id: link.id,kind: link.kind,source: jxText("Remote"),capturedAt: "",
                                           summary: link.title,evidence: [link.reason],remote: true,match: remote))
            }
        }
        showView(view, title: jxText("Record details"))
    }

    private func showView(_ view: NSView, title: String) {
        let created = detailWindow == nil
        if created {
            let window = NSWindow(contentRect: view.bounds,
                                  styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            detailWindow = window
        }
        let size = detailWindow?.contentLayoutRect.size ?? view.bounds.size
        detailWindow?.title = title
        detailWindow?.contentMinSize = NSSize(width: 500,height: 380)
        detailWindow?.contentView = view
        if created { detailWindow?.center() }
        else if let window = detailWindow {
            window.setContentSize(NSSize(width: max(window.contentMinSize.width, size.width),
                                         height: max(window.contentMinSize.height, size.height)))
        }
        detailWindow?.makeKeyAndOrderFront(nil)
    }

    @objc private func archiveSelection() {
        let ids = selectedLocal().map(\.id)
        guard !ids.isEmpty else { return }
        ArchiveBridge.archive(ids)
        status.stringValue = jxText("Requested an archive for %1$@ records.", ids.count)
    }
}

extension WRLibrary {
    func searchHits(_ term: String, since: Date?) -> [SearchHit] {
        let date = ISO8601DateFormatter()
        return ordered(term).compactMap { b -> SearchHit? in
            let event = Date(timeIntervalSince1970:TimeInterval(b.timestamp))
            if let since, event < since { return nil }
            let stamp = b.timestamp > 0 ? date.string(from:event) : ""
            var evidence = [b.author,b.state,b.yearLabel].filter { !$0.isEmpty }
            if !term.isEmpty, let match = b.matchingNotes(term).first {
                let snippet = [match.content,match.quote,match.chapter].first { $0.localizedCaseInsensitiveContains(term) } ?? match.content
                evidence = [match.thought ? jxText("Thoughts") : jxText("Highlights"), LocalSearch.snippet(snippet, around: term)]
            }
            return SearchHit(id:b.id,kind:"weread",source:jxText("WeRead"),capturedAt:stamp,
                             summary:b.display,evidence:evidence,kindLabel:jxText("WeRead"),
                             timeLabel:stamp.isEmpty ? (b.years.max().map(String.init) ?? jxText("Reading history")) : RecordLabels.localTime(stamp),
                             category:.reading)
        }
    }
}
