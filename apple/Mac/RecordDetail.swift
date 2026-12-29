import AppKit
import Quartz
import SwiftUI

// Quote only text from a known source. Markup from the quoted page must not
// create live images, wiki embeds or headings in the destination vault.
enum SourceCitation {
    static func markdown(_ passage:String, title:String, url:URL? = nil, metadata:[String]) -> String? {
        let value = passage.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !value.isEmpty, !title.isEmpty else { return nil }
        func escape(_ s:String) -> String {
            s.map { "\\\u{60}*_[]!<>|#^~$=".contains($0) ? "\\" + String($0) : String($0) }.joined()
        }
        func singleLine(_ s:String) -> String {
            escape(s.split(whereSeparator:\.isNewline).joined(separator:" "))
        }
        let quote = value.split(omittingEmptySubsequences:false,whereSeparator:\.isNewline)
            .map { "> " + escape(String($0)) }.joined(separator:"\n")
        var source = singleLine(title)
        if let url {
            guard let scheme = url.scheme?.lowercased(), ["https","http"].contains(scheme), url.host != nil,
                  url.user == nil, url.password == nil else { return nil }
            source = "[\(source)](<\(url.absoluteString)>)"
        }
        return quote + "\n\n— " + ([source] + metadata.filter { !$0.isEmpty }.map(singleLine)).joined(separator:" · ")
    }

    @MainActor static func write(_ markdown:String, to board:NSPasteboard) -> Bool {
        board.clearContents()
        return board.setString(markdown,forType:.string)
    }
}

// One timeline owns a session. Never write reading positions into source or sync files.
@MainActor final class ReadingSession {
    struct Position {
        let character: Int
        let offset: CGFloat
    }
    var positions: [URL: Position] = [:]
    var fontSize: CGFloat = 16
}

private final class ReadingTextView: NSTextView {
    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if event.keyCode == 53, flags.isEmpty, enclosingScrollView?.isFindBarVisible != true {
            window?.performClose(nil)
            return
        }
        if event.keyCode == 49, flags.isEmpty || flags == .shift {
            if flags == .shift { scrollPageUp(nil) } else { scrollPageDown(nil) }
            return
        }
        super.keyDown(with: event)
    }
}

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
    private let manifest: [ItemPart]
    var rows: [Row] = []
    private let reading: ReadingSession
    private var pageKey: URL?
    private var searchTerm: String
    private var restorePending = false
    private var restoring = false
    private let toTop = NSButton(title: "", target: nil, action: nil)
    private let info = NSTextField(labelWithString: "")
    private let sourceIcon = NSImageView()
    private let textScroll = NSScrollView()
    private let files = NSScrollView()
    private let headerLine = NSBox()
    private let footerLine = NSBox()
    private var controls: NSView!
    private let copyQuote = NSButton(title:jxText("Copy quote"),target:nil,action:nil)
    private var sourceRanges = [NSRange]()
    private var quoteFeedback: Task<Void,Never>?
    private let copyLink = NSButton(title: jxText("Copy link"), target: nil, action: nil)
    private let smaller = NSButton(title: "", target: nil, action: nil)
    private let larger = NSButton(title: "", target: nil, action: nil)
    private var fontSize: CGFloat = 16
    private var currentPage: IndexedLink.Entry?
    private var feedback: Task<Void, Never>?
    private let table = NSTableView()
    private let openButton = ReaderAction(title: jxText("Open file"), target: nil, action: nil)
    private let previewButton = NSButton(title: jxText("Quick Look"), target: nil, action: nil)
    private let status = NSTextField(labelWithString: "")
    private let preview = PreviewSource()
    private let editor = ReadingTextView(frame: NSRect(x: 0, y: 0, width: 532, height: 148))
    private let indexedLinks: [IndexedLink]
    private let originalText: String
    private let retryButton = NSButton(title: jxText("Retry"), target: nil, action: nil)

    init(record: LocalRecord, store: LocalStore, highlightPartID: String? = nil,
         searchTerm: String = "", reading: ReadingSession? = nil) {
        let session = reading ?? ReadingSession()
        self.reading = session
        self.fontSize = session.fontSize
        self.searchTerm = searchTerm.trimmingCharacters(in: .whitespacesAndNewlines)
        self.record = record
        self.store = store
        let parts = record.kind == "item" ? (try? store.itemManifest(record)) ?? [] : []
        self.manifest = parts.sorted { $0.position < $1.position }
        indexedLinks = IndexedLink.links(store, record, parts: parts)
        originalText = (record.kind == "item" ? manifest.compactMap { $0.kind == "text" ? $0.text : nil }
                        : [record.text].compactMap { $0 }).joined(separator: "\n\n")
        super.init(frame: NSRect(x: 0, y: 0, width: 680, height: 690))
        controls = NSHostingView(rootView: TimelineInspector(record: record, store: store) { [weak self] link in
            self?.onRelated?(link)
        })
        for line in [headerLine, footerLine] { line.boxType = .separator; addSubview(line) }
        sourceIcon.contentTintColor = ReaderTheme.accent
        info.font = .systemFont(ofSize: 13, weight: .medium)
        info.lineBreakMode = .byTruncatingTail
        info.toolTip = RecordLabels.meta(record, store: store)
        status.font = .systemFont(ofSize: 12)
        status.lineBreakMode = .byTruncatingTail
        status.textColor = .secondaryLabelColor
        status.setAccessibilityIdentifier("detail-status")
        for view in [sourceIcon, info, status, controls!] as [NSView] { addSubview(view) }

        toTop.target = self
        toTop.action = #selector(returnToTop)
        toTop.isBordered = false
        toTop.image = NSImage(systemSymbolName: "arrow.up.circle", accessibilityDescription: nil)
        toTop.imagePosition = .imageLeading
        toTop.imageHugsTitle = true
        toTop.alignment = .left
        toTop.lineBreakMode = .byTruncatingTail
        toTop.font = .systemFont(ofSize: 13, weight: .medium)
        toTop.contentTintColor = ReaderTheme.accent
        toTop.setAccessibilityIdentifier("detail-top")
        toTop.setAccessibilityLabel(jxText("Back to top"))
        toTop.isHidden = true
        addSubview(toTop)

        // One native text document. Resizing the window grows the reading area.
        editor.isEditable = false
        editor.isSelectable = true
        editor.drawsBackground = false
        editor.textContainerInset = NSSize(width: 0, height: 18)
        editor.textContainer?.lineFragmentPadding = 0
        editor.isVerticallyResizable = true
        editor.autoresizingMask = [.width]
        editor.textContainer?.widthTracksTextView = true
        editor.selectedTextAttributes = [.backgroundColor: ReaderTheme.selection]
        editor.setAccessibilityIdentifier("detail-text")
        editor.setAccessibilityLabel(jxText("Saved text"))
        editor.usesFindBar = true
        NotificationCenter.default.addObserver(self,selector:#selector(updateQuote),
                                               name:NSTextView.didChangeSelectionNotification,object:editor)
        copyQuote.toolTip = jxText("Copy selected text with its source as Markdown")
        textScroll.documentView = editor
        // Keep the native document and gestures, without a gutter or a thumb over the last glyph.
        textScroll.hasVerticalScroller = false
        textScroll.hasHorizontalScroller = false
        textScroll.verticalScrollElasticity = .allowed
        textScroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled),
            name: NSView.boundsDidChangeNotification, object: textScroll.contentView)
        textScroll.drawsBackground = false
        addSubview(textScroll)
        if !indexedLinks.isEmpty {
            NotificationCenter.default.addObserver(self, selector: #selector(linkChanged(_:)),
                                                   name: LinkIndex.changed, object: nil)
        }

        if record.kind == "item" {
            for part in manifest where part.kind != "text" {
                rows.append(Row(partID: part.id, kind: part.kind,
                                label: Self.label(part),
                                url: part.url.flatMap { URL(string: $0) },
                                hit: part.id == highlightPartID))
            }
        } else {
            if let link = record.url {
                rows.append(Row(partID: nil, kind: "link", label: jxText("Link · ") + link,
                                url: URL(string: link), hit: false))
            }
            if FileManager.default.fileExists(atPath: store.file(record, "original").path) {
                rows.append(Row(partID: nil, kind: record.kind,
                                label: RecordLabels.partKindName(record.kind) + " · " + (record.filename ?? jxText("Original")),
                                url: nil, hit: false))
            }
        }

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("part"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.headerView = nil
        table.dataSource = self
        table.delegate = self
        table.allowsEmptySelection = false
        table.rowHeight = 26
        table.style = .inset
        table.backgroundColor = .clear
        table.setAccessibilityIdentifier("detail-parts")
        files.documentView = table
        files.hasVerticalScroller = true
        files.autohidesScrollers = true
        files.drawsBackground = false
        addSubview(files)
        files.isHidden = rows.isEmpty || (rows.count == 1 && rows.first?.kind == "link")
        for (button, action, id) in [
            (openButton, #selector(openSelected), "open"), (previewButton, #selector(previewSelected), "preview"),
            (copyQuote, #selector(copyCitation), "copy-quote"),
            (copyLink, #selector(copyAddress), "copy-link"), (retryButton, #selector(retryLink), "wechat-retry"),
            (smaller, #selector(changeSize(_:)), "smaller"), (larger, #selector(changeSize(_:)), "larger")
        ] {
            button.bezelStyle = .rounded
            button.target = self
            button.action = action
            button.setAccessibilityIdentifier("detail-" + id)
            addSubview(button)
        }
        for (button, label, symbol) in [(smaller,jxText("Decrease text size"),"textformat.size.smaller"),
                                        (larger,jxText("Increase text size"),"textformat.size.larger")] {
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?
                .withSymbolConfiguration(.init(pointSize: 16, weight: .medium))
            button.imagePosition = .imageOnly
            button.toolTip = label
            button.setAccessibilityLabel(label)
            button.isBordered = false
        }
        smaller.keyEquivalent = "-"
        larger.keyEquivalent = "="
        openButton.isBordered = false
        previewButton.keyEquivalent = " "
        copyLink.image = NSImage(systemSymbolName: "link", accessibilityDescription: nil)
        copyLink.imagePosition = .imageLeading
        copyLink.isBordered = false
        copyLink.contentTintColor = ReaderTheme.accent
        if let hit = rows.firstIndex(where: { $0.hit }) ?? rows.indices.first {
            table.selectRowIndexes(IndexSet(integer: hit), byExtendingSelection: false)
            table.scrollRowToVisible(hit)
        }
        updateButtons()
    }
    required init?(coder: NSCoder) { nil }
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if let old = window, old !== newWindow {
            savePosition()
            NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: old)
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.contentMinSize = NSSize(width: 520, height: 380)
        window?.initialFirstResponder = textScroll.isHidden ? table : editor
        if let window {
            NotificationCenter.default.addObserver(self, selector: #selector(savePosition),
                name: NSWindow.willCloseNotification, object: window)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.textBackgroundColor.setFill()
        dirtyRect.fill()
    }

    override func layout() {
        super.layout()
        let w = bounds.width, h = bounds.height
        // Align the document and both toolbars. Limit long lines on wide displays.
        let gutter = max(20, floor((w - max(720, fontSize * 44)) / 2))
        let margin = gutter
        sourceIcon.frame = NSRect(x: gutter, y: h - 36, width: 19, height: 19)
        info.frame = NSRect(x: gutter + 26, y: h - 36, width: max(0, w - 2*gutter - 298), height: 19)
        toTop.frame = NSRect(x: gutter - 2, y: h - 40, width: max(0, w - 2*gutter - 274), height: 28)
        controls.frame = NSRect(x: w - gutter - 270, y: h - 46, width: 270, height: 40)
        headerLine.frame = NSRect(x: gutter, y: h - 54, width: w - 2*gutter, height: 1)
        footerLine.frame = NSRect(x: gutter, y: 53, width: w - 2*gutter, height: 1)
        let listHeight: CGFloat = files.isHidden ? 0 : textScroll.isHidden ? h - 120 : min(92, CGFloat(rows.count)*29 + 8)
        files.frame = NSRect(x: gutter - 6, y: 58, width: w - 2*gutter + 12, height: listHeight)
        let bottom = files.isHidden ? 63 : 64 + listHeight
        let oldWidth = textScroll.frame.width
        let anchor = !restorePending && oldWidth > 0 && oldWidth != w ? position() : nil
        textScroll.frame = NSRect(x: 0, y: bottom, width: w, height: max(0, h - 63 - bottom))
        if editor.textContainerInset.width != margin {
            editor.textContainerInset = NSSize(width: margin, height: 16)
        }
        let width = textScroll.contentSize.width
        if width > 0 && editor.frame.width != width { editor.setFrameSize(NSSize(width: width, height: editor.frame.height)) }
        if width > 0, !textScroll.isHidden {
            if restorePending {
                restorePending = false
                restoreReading()
            } else if let anchor { scroll(to: anchor) }
        }
        smaller.frame = NSRect(x: gutter - 6, y: 13, width: 31, height: 28)
        larger.frame = NSRect(x: gutter + 26, y: 13, width: 31, height: 28)
        let right = w - gutter
        openButton.frame = NSRect(x: right - 116, y: 13, width: 120, height: 28)
        for button in [copyLink, previewButton] {
            button.frame = NSRect(x: right - 222, y: 13, width: 100, height: 28)
        }
        retryButton.frame = NSRect(x: right - 318, y: 13, width: 94, height: 28)
        copyQuote.frame = retryButton.frame.offsetBy(dx:-5,dy:0)
        if currentPage != nil, let detail = status.toolTip {
            let compact = w < 610 && !copyQuote.isHidden
            let short = currentPage?.article.map { jxText("%1$@ chars", $0.body.count.formatted()) } ?? jxText("Saved")
            let label = compact ? short : detail
            if status.stringValue != label { status.stringValue = label }
        }
        let start = smaller.isHidden ? gutter : gutter + 72
        let reserved: CGFloat = openButton.isHidden ? 0 : (retryButton.isHidden && copyQuote.isHidden) ? 226 : 324
        status.frame = NSRect(x: start, y: 18, width: max(0, right - reserved - start), height: 18)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    private var selectedSource: NSRange? {
        let range = editor.selectedRange()
        guard !textScroll.isHidden, currentPage != nil, retryButton.isHidden, editor.selectedRanges.count == 1,
              range.location != NSNotFound, range.length > 0,
              sourceRanges.contains(where:{ NSLocationInRange(range.location, $0) && NSMaxRange(range) <= NSMaxRange($0) })
        else { return nil }
        return range
    }
    @objc private func updateQuote() {
        let hidden = selectedSource == nil
        guard hidden != copyQuote.isHidden else { return }
        copyQuote.isHidden = hidden
        needsLayout = true
    }
    func citationMarkdown() -> String? {
        guard let range = selectedSource, let page = currentPage, let title = page.title,
              page.url == selectedRow?.url, let latest = selectedLink?.entry,
              latest.url == page.url, latest.title == title, latest.article?.body == page.article?.body,
              latest.article?.account == page.article?.account, latest.video?.description == page.video?.description,
              latest.video?.author == page.video?.author else { return nil }
        let source = page.article?.account ?? page.video?.author ?? ""
        let kind = page.video == nil ? jxText("WeChat") : jxText("Douyin caption")
        return SourceCitation.markdown((editor.string as NSString).substring(with:range),title:title,url:page.url,
                   metadata:[kind,source,jxText("Saved ") + RecordLabels.localTime(record.capturedAt)])
    }
    @objc private func copyCitation() {
        guard let markdown = citationMarkdown(), SourceCitation.write(markdown,to:.general) else {
            NSSound.beep()
            return
        }
        copyQuote.title = jxText("Copied")
        quoteFeedback?.cancel()
        quoteFeedback = Task { [weak self] in
            try? await Task.sleep(for:.seconds(1.5))
            if !Task.isCancelled { self?.copyQuote.title = jxText("Copy quote") }
        }
    }

    @objc private func copyAddress() {
        guard let url = selectedRow?.url else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        guard pasteboard.setString(url.absoluteString, forType: .string) else { return }
        copyLink.title = jxText("Copied")
        feedback?.cancel()
        feedback = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { self?.copyLink.title = jxText("Copy link") }
        }
    }

    // Anchor to the first visible line, not a percentage of a document whose
    // height changes when fonts or line breaks change.
    // During a window resize the parent can temporarily clip the document.
    // Use the clip view's actual scroll origin, independent of that clipping.
    private func position() -> ReadingSession.Position? {
        guard !editor.string.isEmpty, textScroll.contentView.bounds.minY > 1,
              let layout = editor.layoutManager, let container = editor.textContainer else { return nil }
        let y = max(0, textScroll.contentView.bounds.minY - editor.textContainerOrigin.y)
        let glyph = layout.glyphIndex(for: NSPoint(x: 1, y: y), in: container)
        guard glyph < layout.numberOfGlyphs else { return nil }
        let line = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        return .init(character: layout.characterIndexForGlyph(at: glyph), offset: y - line.minY)
    }

    private func scroll(to anchor: ReadingSession.Position) {
        guard anchor.character < editor.string.utf16.count, let layout = editor.layoutManager,
              let container = editor.textContainer else { return }
        layout.ensureLayout(for: container)
        let glyph = layout.glyphIndexForCharacter(at: anchor.character)
        let line = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        editor.scroll(NSPoint(x: 0, y: max(0, line.minY + editor.textContainerOrigin.y + anchor.offset)))
    }

    @objc private func savePosition() {
        guard let pageKey, !restorePending, !restoring else { return }
        reading.positions[pageKey] = position()
    }

    private func restoreReading() {
        restoring = true
        defer { restoring = false; scrolled() }
        let term = searchTerm
        if currentPage != nil || selectedLink == nil { searchTerm = "" }
        if !term.isEmpty, let hit = editor.string.range(of: term, options: [.caseInsensitive, .diacriticInsensitive]) {
            let range = NSRange(hit, in: editor.string)
            editor.setSelectedRange(range)
            editor.scrollRangeToVisible(range)
            editor.centerSelectionInVisibleArea(nil)
        } else if let pageKey, let anchor = reading.positions[pageKey] {
            scroll(to: anchor)
        } else {
            editor.scrollToBeginningOfDocument(nil)
        }
    }

    @objc private func scrolled() {
        let show = currentPage != nil && textScroll.contentView.bounds.minY > 72
        guard toTop.isHidden == show else { return }
        toTop.isHidden = !show
        sourceIcon.isHidden = show
        info.isHidden = show
    }

    @objc private func returnToTop() {
        editor.scrollToBeginningOfDocument(nil)
        window?.makeFirstResponder(editor)
    }

    @objc private func changeSize(_ sender: NSButton) {
        let anchor = position()
        let selection = editor.selectedRange()
        fontSize = min(24, max(13, fontSize + (sender === larger ? 1 : -1)))
        reading.fontSize = fontSize
        renderText()
        needsLayout = true
        layoutSubtreeIfNeeded()
        editor.setSelectedRange(selection)
        if let anchor { scroll(to: anchor) } else { editor.scrollToBeginningOfDocument(nil) }
    }

    private static func label(_ part: ItemPart) -> String {
        RecordLabels.partKindName(part.kind) + " · " + (part.filename ?? part.url ?? jxText("Original"))
    }

    func stagedCopy(_ row: Row) throws -> URL {
        guard let partID = row.partID else {

            let source = store.file(record, "original")
            guard FileManager.default.fileExists(atPath: source.path) else { throw LocalFailure(jxText("This file is not on this Mac.")) }
            return try stage(source, named: record.filename ?? jxText("Original"))
        }
        let source = store.file(record, "parts/" + partID)
        guard FileManager.default.fileExists(atPath: source.path) else { throw LocalFailure(jxText("This file is not on this Mac.")) }
        let name = manifest.first { $0.id == partID }?.filename ?? jxText("Original")
        return try stage(source, named: name)
    }
    private func stage(_ source: URL, named rawName: String) throws -> URL {
        var name = URL(fileURLWithPath: rawName).lastPathComponent
        if name.isEmpty || name == "." || name == ".." { name = jxText("Original") }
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
    private var selectedLink: IndexedLink? {
        guard let row = selectedRow, row.kind == "link" else { return nil }
        return indexedLinks.first { $0.partID == row.partID }
    }

    @objc private func linkChanged(_ note: Notification) {
        guard let file = note.object as? URL, indexedLinks.contains(where: { $0.file == file }) else { return }
        if !files.isHidden { table.reloadData(forRowIndexes: IndexSet(integersIn: 0..<rows.count), columnIndexes: IndexSet(integer: 0)) }
        guard selectedLink?.file == file else { return }
        updateButtons()
        if let error = note.userInfo?["error"] as? String { status.stringValue = error; retryButton.isEnabled = true }
    }

    @objc private func retryLink() {
        guard let link = selectedLink else { return }
        status.stringValue = link.loading
        retryButton.isEnabled = false
        Task { await LinkIndex.shared.load(link) }
    }

    private func renderText() {
        sourceRanges.removeAll()
        let text = NSMutableAttributedString()
        func add(_ value: String, size: CGFloat, weight: NSFont.Weight = .regular,
                 color: NSColor = .labelColor, gap: CGFloat = 12, line: CGFloat = 4, source: Bool = false) {
            guard !value.isEmpty else { return }
            let style = NSMutableParagraphStyle()
            style.lineSpacing = line
            style.paragraphSpacing = gap
            style.lineBreakMode = .byWordWrapping
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color, .paragraphStyle: style
            ]
            if text.length > 0 {
                text.append(NSAttributedString(string: "\n", attributes: text.attributes(at: text.length - 1, effectiveRange: nil)))
            }
            if source { sourceRanges.append(NSRange(location:text.length,length:value.utf16.count)) }
            text.append(NSAttributedString(string: value, attributes: attributes))
        }
        let stamp = RecordLabels.localTime(record.capturedAt)
        if let video = currentPage?.video {
            let sections = video.sections
            add(sections.title, size: max(23, fontSize + 9), weight: .semibold, gap: 9, line: 2,
                source: video.description.hasPrefix(sections.title))
            let published = video.published.map {
                jxText("Published ") + $0.formatted(.dateTime.year().month().day().locale(Locale(identifier: "en_US")))
            }
            let author = video.author.isEmpty ? nil : video.author
            add([author, video.duration, published].compactMap { $0 }.joined(separator: "    ·    "),
                size: 13, color: .secondaryLabelColor, gap: 22)
            if !sections.body.isEmpty {
                let tagsOnly = sections.body.split(whereSeparator: { $0.isWhitespace }).allSatisfy { $0.hasPrefix("#") }
                add(tagsOnly ? jxText("Topics") : jxText("Caption"), size: 13, weight: .medium, color: .secondaryLabelColor, gap: 5)
                add(sections.body, size: fontSize, gap: 18, line: 6, source: true)
            }
            if !originalText.isEmpty {
                add(jxText("My note"), size: 13, weight: .medium, color: .secondaryLabelColor, gap: 5)
                add(originalText, size: fontSize, gap: 18)
            }
            add(jxText("Saved ") + stamp, size: 13, color: .secondaryLabelColor)
        } else if let page = currentPage?.article {
            add(page.title, size: max(23, fontSize + 9), weight: .semibold, gap: 9, line: 2)
            add([page.account, jxText("Saved ") + stamp].filter { !$0.isEmpty }.joined(separator: "    ·    "),
                size: 13, color: .secondaryLabelColor, gap: 22)
            if !originalText.isEmpty {
                add(jxText("My note"), size: 13, weight: .medium, color: .secondaryLabelColor, gap: 5)
                add(originalText, size: fontSize, gap: 18)
                add(jxText("Saved article"), size: 13, weight: .medium, color: .secondaryLabelColor, gap: 6)
            }
            add(page.body, size: fontSize, gap: 12, line: 6, source: true)
        } else {
            add(RecordLabels.meta(record, store: store), size: 13, color: .secondaryLabelColor, gap: 16)
            add(originalText, size: fontSize, line: 6)
            if let row = selectedRow, row.kind == "link" {
                if let link = selectedLink {
                    add(link.entry?.issue.map { jxText($0) } ?? jxText("Link saved. Load the public page to read it here."), size: 16, weight: .medium)
                }
                add(row.url?.absoluteString ?? row.label, size: 14, color: ReaderTheme.accent)
            }
        }
        editor.textStorage?.setAttributedString(text)
        updateQuote()
        smaller.isEnabled = fontSize > 13
        larger.isEnabled = fontSize < 24
    }

    private func updateButtons() {
        let row = selectedRow
        let link = row?.kind == "link"
        let preview = selectedLink
        let entry = preview?.entry
        savePosition()
        currentPage = entry?.title == nil ? nil : entry
        pageKey = currentPage == nil ? nil : preview?.file
        toTop.title = currentPage?.title ?? ""
        toTop.toolTip = currentPage?.title.map { jxText("Back to top · ") + $0 }
        info.stringValue = preview?.label(entry) ?? RecordLabels.kindName(record, parts: manifest)
        openButton.isHidden = row == nil
        let symbol: String
        if entry?.video != nil {
            symbol = "play.rectangle"
            openButton.title = jxText("Open video")
            status.stringValue = jxText("Video details saved")
        } else if preview?.source == .wechat {
            symbol = "book"
            openButton.title = jxText("Live page")
            status.stringValue = entry?.article.map { jxText("Saved · ") + $0.body.count.formatted() + jxText(" characters") } ?? ""
        } else {
            symbol = link ? "link" : "doc.text"
            openButton.title = link ? jxText("Open link") : jxText("Open file")
            status.stringValue = ""
        }
        sourceIcon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        status.toolTip = status.stringValue.isEmpty ? info.toolTip : status.stringValue
        openButton.toolTip = row?.url?.absoluteString
        openButton.image = link ? NSImage(systemSymbolName: "arrow.up.right", accessibilityDescription: nil) : nil
        openButton.imagePosition = link ? .imageTrailing : .noImage
        copyLink.isHidden = !link || row?.url == nil
        copyLink.title = jxText("Copy link")
        copyLink.toolTip = openButton.toolTip
        previewButton.isHidden = row == nil || link
        previewButton.isEnabled = !previewButton.isHidden
        retryButton.title = entry == nil ? jxText("Load page") : jxText("Retry")
        retryButton.isHidden = preview == nil || currentPage != nil
        retryButton.isEnabled = true
        textScroll.isHidden = !link && originalText.isEmpty && row != nil
        if textScroll.isHidden { status.stringValue = RecordLabels.localTime(record.capturedAt) }
        smaller.isHidden = originalText.isEmpty && currentPage == nil
        larger.isHidden = smaller.isHidden
        renderText()
        restorePending = true
        scrolled()
        needsLayout = true
    }
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { LibrarySelection() }
    func tableViewSelectionDidChange(_ notification: Notification) { updateButtons() }

    @objc private func openSelected() {
        guard let row = selectedRow else { return }
        if row.kind == "link" {
            if let url = row.url { NSWorkspace.shared.open(url) }
            else { status.stringValue = jxText("Invalid link.") }
            return
        }
        do { NSWorkspace.shared.open(try stagedCopy(row)) }
        catch { status.stringValue = error.localizedDescription }
    }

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
        let item = rows[row]
        var title = item.label
        if item.kind == "link", let url = item.url {
            if let link = indexedLinks.first(where: { $0.partID == item.partID }),
               let cached = link.entry, let headline = cached.title {
                title = link.label(cached) + " · " + headline
            } else { title = url.host ?? item.label }
        }
        let cell = NSTextField(labelWithString: (item.hit ? "◆ " : "") + title)
        cell.toolTip = item.label
        cell.lineBreakMode = .byTruncatingMiddle
        if rows[row].hit { cell.textColor = ReaderTheme.accent }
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
