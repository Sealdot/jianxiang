import AppKit
import UniformTypeIdentifiers
import ImageIO
import Darwin

// Text field semantics for the editor used by the probes and for any single-line
// field embedded in the panel. Esc closes the panel while keeping the in-flight
// keystroke inside the field editor's buffer (a cancelled commit does not wipe
// the text the user just typed), Return commits the current draft.
final class QuickEntry: NSObject, NSTextFieldDelegate {
    private let save: (String) throws -> LocalRecord
    private let close: (Bool) -> Void
    private let draft: ((String) throws -> Void)?
    private let failed: (String) -> Void

    init(save: @escaping (String) throws -> LocalRecord,
         close: @escaping (Bool) -> Void,
         failed: @escaping (String) -> Void) {
        self.save = save; self.close = close; self.failed = failed; self.draft = nil
    }
    init(draft: @escaping (String) throws -> Void, save: @escaping (String) throws -> LocalRecord,
         close: @escaping (Bool) -> Void, failed: @escaping (String) -> Void) {
        self.save = save; self.close = close; self.failed = failed; self.draft = draft
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
        if command == #selector(NSResponder.cancelOperation(_:)) {
            if textView.hasMarkedText() { return false }
            let text = textView.string
            if let draft { do { try draft(text) } catch { failed(error.localizedDescription) } }
            if let field = control as? NSTextField { field.stringValue = text }
            close(false)
            return true
        }
        if command == #selector(NSResponder.insertNewline(_:)) {
            if textView.hasMarkedText() { return false }
            let text = textView.string
            guard !text.isEmpty else { close(false); return true }
            do {
                _ = try save(text)
                textView.string = ""
                close(true)
            } catch { failed(error.localizedDescription) }
            return true
        }
        return false
    }
}

// A resumable single-line draft kept next to the records, so a quit still restores it.
struct QuickDraft: Codable {
    var id = UUID().uuidString.lowercased()
    var text = ""
    static let name = ".quick-draft.json"
    static func read(_ store: LocalStore) throws -> QuickDraft {
        let file = store.root.appendingPathComponent(name)
        guard let data = try? Data(contentsOf: file) else { return QuickDraft() }
        var draft = try JSONDecoder().decode(QuickDraft.self, from: data)
        if FileManager.default.fileExists(atPath: store.root.appendingPathComponent(draft.id).path) {
            try? FileManager.default.removeItem(at: file)
            draft = QuickDraft()
        }
        return draft
    }
    func persist(_ store: LocalStore) throws {
        try JSONEncoder().encode(self).write(to: store.root.appendingPathComponent(Self.name), options: .atomic)
    }
    func clear(_ store: LocalStore) throws {
        try? FileManager.default.removeItem(at: store.root.appendingPathComponent(Self.name))
    }
}

// Persisted mixed-capture draft. Staged originals are copied into the store at
// selection time so quitting mid-edit resumes the exact same material; the draft
// id doubles as the record id so a retried publish dedupes server-side.
// Restore every part in order. Keep missing, changed and malformed entries visible.
// Preserve invalid JSON separately. A published record must match exactly to retire its draft.
struct CaptureDraft: Codable {
    struct DraftPart: Codable, Equatable {
        var id: String
        var kind: String        // link | image | pdf | file
        var filename: String?
        var mime: String?
        var url: String?
        var storageID: String? = nil
        var digest: String? = nil   // SHA-256 of the staged copy. Older 3.0 drafts may omit it.
    }
    var id: String
    var text: String
    var textPartID: String?
    var parts: [DraftPart]
    var legacyDigest: String? = nil
    var recoveryError: String? = nil
    var warnings: [String] = []   // Runtime recovery messages stay in memory.

    enum CodingKeys: String, CodingKey { case id, text, textPartID, parts, legacyDigest }

    static let partLimit = 40
    static let byteLimit = 100 * 1024 * 1024

    static func json(_ store: LocalStore) -> URL { store.root.appendingPathComponent(".capture-draft.json") }
    static func dir(_ store: LocalStore) -> URL { store.root.appendingPathComponent(".capture-draft", isDirectory: true) }
    static func staged(_ store: LocalStore, _ part: DraftPart) -> URL {
        let name = part.storageID ?? part.id
        return dir(store).appendingPathComponent(UUID(uuidString: name) == nil ? ".invalid" : name)
    }
    static func marker(_ store: LocalStore) -> URL {
        store.root.appendingPathComponent(".capture-draft.migrated")
    }

    static func fresh(_ store: LocalStore) -> CaptureDraft {
        CaptureDraft(id: UUID().uuidString.lowercased(), text: "", textPartID: nil, parts: [])
    }

    static func read(_ store: LocalStore) -> CaptureDraft {
        var draft = fresh(store)
        var warnings: [String] = []
        let file = json(store)
        if FileManager.default.fileExists(atPath: file.path) {
            guard let data = try? Data(contentsOf: file) else {
                draft.recoveryError = jxText("Cannot read the draft. Restore file access and try again.")
                return draft
            }
            if let decoded = try? JSONDecoder().decode(CaptureDraft.self, from: data) {
                draft = decoded
            } else {
                let kept = store.root.appendingPathComponent(
                    ".capture-draft.corrupt-" + UUID().uuidString.lowercased(), isDirectory: true)
                let fm = FileManager.default
                do {
                    try fm.createDirectory(at: kept, withIntermediateDirectories: false)
                    try data.write(to: kept.appendingPathComponent("draft.json"), options: .withoutOverwriting)
                    if fm.fileExists(atPath: dir(store).path) {
                        try fm.moveItem(at: dir(store), to: kept.appendingPathComponent("originals"))
                    }
                    try fm.removeItem(at: file)
                    warnings.append(jxText("The damaged draft and staged files are available in ") + kept.lastPathComponent)
                } catch {
                    draft.recoveryError = jxText("Cannot preserve the entire draft. Restore file access and try again.")
                    return draft
                }
            }
        } else if let migrated = migrateLegacy(store, warnings: &warnings) {
            draft = migrated
        }
        if UUID(uuidString: draft.id) == nil {
            draft.id = UUID().uuidString.lowercased()
            warnings.append(jxText("The draft ID was damaged. Jianxiang assigned a new one."))
        }
        if let partID = draft.textPartID, UUID(uuidString: partID) == nil { draft.textPartID = nil }
        // Only a matching kind, manifest, text and file bytes prove this draft was saved.
        // Let the user decide what to do with a conflicting published record.
        if publishedFileExists(draft.id, store: store) {
            if publishedMatches(draft, store: store), (try? draft.markMigration(store)) != nil {
                clear(store)
                return fresh(store)
            }
            warnings.append(jxText("Another record uses this ID. Your draft is safe. Review it and try again."))
        }
        // Keep every part and flag problems individually.
        for part in draft.parts where part.url == nil {
            if UUID(uuidString: part.id) == nil {
                warnings.append(jxText("Damaged part ID: ") + (part.filename ?? part.id))
            } else if !FileManager.default.fileExists(atPath: staged(store, part).path) {
                warnings.append(jxText("Missing file: ") + (part.filename ?? part.id))
            } else if let digest = part.digest,
                      (try? store.checksum(staged(store, part))) != digest {
                warnings.append(jxText("File changed: ") + (part.filename ?? part.id))
            }
        }
        draft.warnings = warnings
        return draft
    }

    // Recover the previous one-line draft with its UUID and exact text. Keep the original file.
    // The migration marker records its checksum to avoid restoring the same draft twice.
    private static func migrateLegacy(_ store: LocalStore, warnings: inout [String]) -> CaptureDraft? {
        let legacy = store.root.appendingPathComponent(QuickDraft.name)
        guard let data = try? Data(contentsOf: legacy) else { return nil }
        let digest = LocalStore.sha256(data)
        if let marker = try? String(contentsOf: marker(store), encoding: .utf8), marker == digest {
            return nil
        }
        guard let quick = try? JSONDecoder().decode(QuickDraft.self, from: data),
              UUID(uuidString: quick.id) != nil else {
            warnings.append(jxText("Could not read the previous draft. The file is intact: ") + QuickDraft.name)
            return nil
        }
        var draft = CaptureDraft(id: quick.id, text: quick.text, textPartID: nil, parts: [])
        draft.legacyDigest = digest
        do {
            try draft.persist(store)
            try draft.markMigration(store)
            warnings.append(jxText("Restored the previous draft and kept its original file."))
        } catch { warnings.append(jxText("The previous draft is available. Save it locally to continue. Its original file is intact.")) }
        return draft
    }
    func markMigration(_ store: LocalStore) throws {
        if let legacyDigest { try Data(legacyDigest.utf8).write(to: Self.marker(store), options: .atomic) }
    }

    private static func publishedFileExists(_ id: String, store: LocalStore) -> Bool {
        FileManager.default.fileExists(atPath: store.root.appendingPathComponent(id)
            .appendingPathComponent("record.json").path)
    }

    // Deduplicate only if the kind, manifest, exact text and file bytes match.
    static func publishedMatches(_ draft: CaptureDraft, store: LocalStore) -> Bool {
        let dir = store.root.appendingPathComponent(draft.id)
        guard UUID(uuidString: draft.id) != nil, let record = try? JSONDecoder().decode(LocalRecord.self,
                from: Data(contentsOf: dir.appendingPathComponent("record.json"))), record.id == draft.id else { return false }
        if ["thought", "text"].contains(record.kind) {
            return draft.parts.isEmpty && record.text == draft.text && (try? store.verifyLegacy(record)) != nil
        }
        guard record.kind == "item", ["Mac Quick Capture", "Mac \u{901F}\u{8BB0}"].contains(record.source), let commit = try? store.itemCommit(record),
              (try? store.verifyItem(record, commit: commit)) != nil else { return false }
        let manifest = commit.manifest
        let intents = CapturePlanner.compose(text: draft.text, textPartID: draft.textPartID ?? "",
                                             parts: draft.parts) { staged(store, $0) }
        guard intents.count == manifest.count else { return false }
        for (intent, part) in zip(intents, manifest) {
            guard intent.part.id == part.id, intent.part.kind == part.kind,
                  intent.part.text == part.text, intent.part.url == part.url,
                  intent.part.filename == part.filename, intent.part.mime == part.mime else { return false }
        }
        for part in draft.parts where part.url == nil {
            guard let published = manifest.first(where: { $0.id == part.id }),
                  let digest = published.digest else { return false }
            if part.digest == digest { continue }
            guard FileManager.default.fileExists(atPath: staged(store, part).path),
                  (try? store.checksum(staged(store, part))) == digest else { return false }
        }
        return true
    }

    func persist(_ store: LocalStore) throws {
        if let recoveryError { throw LocalFailure(recoveryError) }
        try JSONEncoder().encode(self).write(to: Self.json(store), options: .atomic)
    }
    static func clear(_ store: LocalStore) {
        try? FileManager.default.removeItem(at: json(store))
        try? FileManager.default.removeItem(at: dir(store))
    }
}

enum PasteChoice: Equatable {
    case files([URL])
    case image(Data)
    case link(String)
    case text(String)
    case none
}

// Pure input-planning helpers shared with the probes; the NSPasteboard itself is
// read only inside an explicit paste.
enum CapturePlanner {
    // One paste offers several representations; pick exactly one in this priority:
    // explicit file URLs, raw image bytes, a standalone URL, then text.
    static func choose(files: [URL], image: Data?, url: String?, text: String?) -> PasteChoice {
        if !files.isEmpty { return .files(files) }
        if let image, !image.isEmpty { return .image(image) }
        if let url, isStandaloneURL(url) { return .link(url.trimmingCharacters(in: .whitespacesAndNewlines)) }
        if let text, !text.isEmpty {
            return isStandaloneURL(text) ? .link(text.trimmingCharacters(in: .whitespacesAndNewlines)) : .text(text)
        }
        return .none
    }
    static func isStandaloneURL(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: { $0.isWhitespace }),
              let url = URL(string: trimmed),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host != nil else { return false }
        return true
    }
    static func kind(of url: URL) -> (kind: String, mime: String) {
        let type = UTType(filenameExtension: url.pathExtension.lowercased())
        if type?.conforms(to: .image) == true { return ("image", type?.preferredMIMEType ?? "image/png") }
        if type?.conforms(to: .pdf) == true { return ("pdf", "application/pdf") }
        return ("file", type?.preferredMIMEType ?? "application/octet-stream")
    }
    static func imageMime(_ data: Data) -> (kind: String, mime: String, ext: String) {
        guard let uti = CGImageSourceCreateWithData(data as CFData, nil).flatMap({ CGImageSourceGetType($0) }) as String?,
              let type = UTType(uti), type.conforms(to: .image) else {
            return ("image", "image/png", "png")
        }
        return ("image", type.preferredMIMEType ?? "image/png", type.preferredFilenameExtension ?? "png")
    }
    // The text part keeps a stable UUID stored on the draft so an interrupted
    // publish replayed later carries the identical manifest.
    static func compose(text: String, textPartID: String, parts: [CaptureDraft.DraftPart],
                        staged: (CaptureDraft.DraftPart) -> URL) -> [ItemPartDraft] {
        var drafts: [ItemPartDraft] = []
        var position = 0
        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            drafts.append(ItemPartDraft(part: ItemPart(id: textPartID, kind: "text",
                                                     position: position, text: text, url: nil, digest: nil,
                                                     filename: nil, mime: "text/plain"), file: nil))
            position += 1
        }
        for part in parts {
            drafts.append(ItemPartDraft(part: ItemPart(id: part.id, kind: part.kind, position: position,
                                                     text: nil, url: part.url, digest: nil,
                                                     filename: part.filename, mime: part.mime),
                                        file: part.url == nil ? staged(part) : nil))
            position += 1
        }
        return drafts
    }
}


// A status-item click may arrive while a different app still owns activation.
// Keep the panel independent of that transition. Recompute its position on every invocation.
final class InputPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    // A transient loss of key status can arrive after status-item tracking.
    // Retry only during opening, before another interaction or app switch.
    struct Opening {
        let time: TimeInterval
        let front: pid_t?
        let events: [UInt32]

        @MainActor static func snapshot() -> Opening {
            let actions: [CGEventType] = [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown, .scrollWheel]
            return Opening(time: ProcessInfo.processInfo.systemUptime,
                           front: NSWorkspace.shared.frontmostApplication?.processIdentifier,
                           events: actions.map { CGEventSource.counterForEventType(.combinedSessionState, eventType: $0) })
        }
        func canRetry(at current: Opening) -> Bool {
            current.time - time < 0.8 && front != nil && front == current.front && events == current.events
        }
    }
    private var opening: Opening?
    private var presentation = 0
    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 560, height: 138),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        title = jxText("Jianxiang")
        isFloatingPanel = true
        level = .floating
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = false
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient]
        hasShadow = true
        isOpaque = false
        backgroundColor = .clear
        animationBehavior = .none
        setAccessibilityIdentifier("jx-capture-panel")
    }
    required init?(coder: NSCoder) { nil }

    func install(_ editor: QuickCaptureView) {
        setContentSize(editor.frame.size)
        editor.wantsLayer = true
        editor.layer?.cornerRadius = 14
        editor.layer?.masksToBounds = true
        contentView = editor
        initialFirstResponder = editor.input
    }

    static func origin(size: NSSize, frame: NSRect, anchor: NSPoint?) -> NSPoint {
        let x = (anchor?.x ?? frame.midX) - size.width / 2
        let top = anchor == nil ? frame.midY + frame.height * 0.18 + size.height / 2 : frame.maxY - 8
        return NSPoint(x: max(frame.minX + 8, min(x, frame.maxX - size.width - 8)).rounded(),
                       y: max(frame.minY + 8, min(top - size.height, frame.maxY - size.height - 8)).rounded())
    }

    func reveal(_ editor: QuickCaptureView, visibleFrame: NSRect?, anchor: NSPoint?) {
        presentation &+= 1
        opening = .snapshot()
        if let visibleFrame {
            setFrameOrigin(Self.origin(size: frame.size, frame: visibleFrame, anchor: anchor))
        } else { center() }
        orderFrontRegardless()
        makeKeyAndOrderFront(nil)
        editor.resume()
        let token = presentation
        DispatchQueue.main.async { [weak self, weak editor] in
            guard let self, self.presentation == token, self.isVisible, let editor else { return }
            if !self.isKeyWindow { self.makeKey() }
            if self.isKeyWindow && self.firstResponder !== editor.input { editor.resume() }
        }
    }

    override func resignKey() {
        super.resignKey()
        let token = presentation
        DispatchQueue.main.async { [weak self] in
            guard let self, self.presentation == token, !self.isKeyWindow, self.isVisible,
                  self.attachedSheet == nil, NSApp.modalWindow == nil,
                  let editor = self.contentView as? QuickCaptureView, !editor.choosingFile else { return }
            let initial = self.opening
            self.opening = nil
            if initial?.canRetry(at: .snapshot()) == true && self.isOnActiveSpace && NSApp.keyWindow == nil {
                self.makeKey()
                if self.isKeyWindow {
                    editor.resume()
                    return
                }
            }
            editor.collapse()
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if let editor = contentView as? QuickCaptureView, firstResponder === editor.input,
           !editor.input.hasMarkedText(), event.modifierFlags.intersection([.command, .control, .option]) == .command {
            let shift = event.modifierFlags.contains(.shift)
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "a" where !shift: editor.input.selectAll(nil)
            case "c" where !shift: editor.input.copy(nil)
            case "x" where !shift: editor.input.cut(nil)
            case "v": editor.input.paste(nil)
            case "z": if shift { editor.input.undoManager?.redo() } else { editor.input.undoManager?.undo() }
            case "w" where !shift: editor.collapse()
            case "f" where !shift: editor.goHome()
            default: return super.performKeyEquivalent(with: event)
            }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, attachedSheet == nil, NSApp.modalWindow == nil,
           let capture = contentView as? QuickCaptureView, !(firstResponder is NSTextView),
           !capture.input.hasMarkedText() {
            switch CaptureTextView.action(event.keyCode, event.modifierFlags, composing: false) {
            case .cancel: capture.collapse(); return
            case .save: if !event.isARepeat { capture.commit() }; return
            default: break
            }
        }
        super.sendEvent(event)
    }
}

final class CaptureTextView: NSTextView {
    var submit: (() -> Void)?
    var collapse: (() -> Void)?
    var explicitPaste: (() -> Void)?
    enum KeyAction { case system, save, newline, cancel }
    static func action(_ code: UInt16, _ flags: NSEvent.ModifierFlags, composing: Bool) -> KeyAction {
        guard !composing else { return .system }
        if code == 53 { return .cancel }
        guard code == 36 || code == 76 else { return .system }
        if flags.contains(.shift) { return .newline }
        return flags.intersection([.control, .option]).isEmpty ? .save : .system
    }
    override func keyDown(with event: NSEvent) {
        switch Self.action(event.keyCode, event.modifierFlags, composing: hasMarkedText()) {
        case .save: if !event.isARepeat { submit?() }
        case .cancel: collapse?()
        case .newline: insertNewlineIgnoringFieldEditor(nil)
        case .system: super.keyDown(with: event)
        }
    }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if string.isEmpty && !hasMarkedText() {
            (jxText("Capture a thought…") as NSString).draw(at: NSPoint(x: 15, y: 13),
                withAttributes: [.foregroundColor: NSColor.placeholderTextColor, .font: font ?? NSFont.systemFont(ofSize: 16)])
        }
    }
    override func paste(_ sender: Any?) { explicitPaste?() }
    override func pasteAsPlainText(_ sender: Any?) { explicitPaste?() }
}

// The non-modal quick capture panel body: multi-line original text plus staged
// attachments (files keep their name and type; links stay link parts). The draft persists across restarts and failed publishes.
@MainActor
final class QuickCaptureView: NSView, NSTextViewDelegate, NSTableViewDataSource, NSTableViewDelegate {
    let input = CaptureTextView()
    private let hint = NSTextField(labelWithString: "")
    private let table = NSTableView()
    private let scroll = NSScrollView()
    private let copyButton = NSButton(title: jxText("Save as new"), target: nil, action: nil)
    private var attachmentControls: [NSView] = []
    var onHome: (() -> Void)?
    private(set) var choosingFile = false
    private let keys = NSTextField(labelWithString: jxText("⇧↵ New line  ·  Esc Keep draft"))
    private let home = NSButton(title: jxText("Open Jianxiang"), target: nil, action: nil)
    private let submit = ReaderAction(title: jxText("Save ↵"), target: nil, action: nil)
    private let restage = NSButton(title: jxText("Replace…"), target: nil, action: nil)
    private let remove = NSButton(title: jxText("Remove"), target: nil, action: nil)
    private let store: LocalStore
    private var draft: CaptureDraft
    private let saved: (LocalRecord) -> Void
    private let cancelled: () -> Void

    init(store: LocalStore, saved: @escaping (LocalRecord) -> Void, cancelled: @escaping () -> Void) throws {
        self.store = store
        self.saved = saved
        self.cancelled = cancelled
        self.draft = CaptureDraft.read(store)
        if let recoveryError = draft.recoveryError { throw LocalFailure(recoveryError) }
        super.init(frame: NSRect(x: 0, y: 0, width: 560, height: 138))

        scroll.frame = NSRect(x: 0, y: 38, width: 560, height: 100)
        input.textContainerInset = NSSize(width: 10, height: 13)
        input.isVerticallyResizable = true
        input.autoresizingMask = [.width]
        input.textContainer?.widthTracksTextView = true
        input.allowsUndo = true
        input.frame = scroll.contentView.bounds
        input.isRichText = false
        input.insertionPointColor = ReaderTheme.accent
        input.selectedTextAttributes = [.backgroundColor: ReaderTheme.selection]
        input.font = .systemFont(ofSize: 16)
        input.string = draft.text
        input.setSelectedRange(NSRange(location: (draft.text as NSString).length, length: 0))
        input.delegate = self
        input.setAccessibilityLabel(jxText("Capture text"))
        input.setAccessibilityIdentifier("capture-input")
        input.isAutomaticQuoteSubstitutionEnabled = false
        scroll.documentView = input
        scroll.hasVerticalScroller = true
        scroll.autoresizingMask = [.width]
        addSubview(scroll)

        table.frame = NSRect(x: 0, y: 38, width: 560, height: 46)
        let nameColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name"))
        nameColumn.width = 530
        table.addTableColumn(nameColumn)
        table.headerView = nil
        table.dataSource = self
        table.delegate = self
        table.setAccessibilityIdentifier("capture-attachments")
        let clip = NSScrollView(frame: NSRect(x: 0, y: 38, width: 560, height: 46))
        clip.documentView = table
        clip.hasVerticalScroller = true
        clip.autoresizingMask = [.width]
        clip.drawsBackground = false
        addSubview(clip)

        let add = NSButton(title: jxText("Attach…"), target: nil, action: nil)
        add.target = self; add.action = #selector(chooseFiles)
        add.frame = NSRect(x: 10, y: 4, width: 96, height: 26)
        add.bezelStyle = .rounded
        add.setAccessibilityIdentifier("capture-choose-files")
        addSubview(add)
        restage.target = self; restage.action = #selector(restageSelection)
        restage.frame = NSRect(x: 110, y: 4, width: 96, height: 26)
        restage.bezelStyle = .rounded
        restage.setAccessibilityIdentifier("capture-restage")
        addSubview(restage)
        remove.target = self; remove.action = #selector(removeSelection)
        remove.frame = NSRect(x: 210, y: 4, width: 86, height: 26)
        remove.bezelStyle = .rounded
        remove.setAccessibilityIdentifier("capture-remove")
        addSubview(remove)
        attachmentControls = [clip, restage, remove]
        add.toolTip = jxText("Paste or drop files here. Up to 40 parts, 100 MB each.")
        home.frame = NSRect(x: 110, y: 4, width: 145, height: 26)
        home.bezelStyle = .rounded
        home.image = NSImage(named: "MenuMark") ?? NSImage(systemSymbolName: "text.book.closed", accessibilityDescription: nil)
        home.imagePosition = .imageLeading
        home.target = self
        home.action = #selector(goHome)
        home.toolTip = jxText("Keep draft and open timeline  ⌘F")
        home.setAccessibilityIdentifier("capture-home")
        addSubview(home)
        keys.frame = NSRect(x: 297, y: 8, width: 176, height: 18)
        keys.font = .systemFont(ofSize: 11)
        keys.textColor = .secondaryLabelColor
        keys.alignment = .right
        addSubview(keys)
        submit.target = self
        submit.action = #selector(saveSelection)
        submit.frame = NSRect(x: 480, y: 4, width: 74, height: 26)
        submit.bezelStyle = .rounded
        submit.toolTip = jxText("Return to save, Shift–Return for a new line, Esc to keep your draft and close")
        submit.setAccessibilityIdentifier("capture-save")
        submit.isBordered = false
        addSubview(submit)
        hint.frame = NSRect(x: 10, y: 52, width: 540, height: 16)
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .systemRed
        hint.isHidden = true
        addSubview(hint)
        copyButton.target = self
        copyButton.action = #selector(saveCopy)
        copyButton.isHidden = true
        copyButton.frame = NSRect(x: 424, y: 0, width: 128, height: 24)
        addSubview(copyButton)

        registerForDraggedTypes([.fileURL])
        input.submit = { [weak self] in self?.commit() }
        input.collapse = { [weak self] in self?.collapse() }
        input.explicitPaste = { [weak self] in self?.explicitPaste() }
        reloadAttachments()
        if !draft.warnings.isEmpty { fail(draft.warnings.joined(separator: "; ")) }
    }
    required init?(coder: NSCoder) { nil }

    var parts: [CaptureDraft.DraftPart] { draft.parts }

    func resume() {
        window?.makeFirstResponder(input)
        input.scrollRangeToVisible(input.selectedRange())
    }

    // Resolve the editor surface under the drawing appearance, including the first dark frame.
    override func draw(_ dirtyRect: NSRect) {
        NSColor.textBackgroundColor.setFill()
        dirtyRect.fill()
    }

    @objc func goHome() {
        guard !input.hasMarkedText(), let onHome else { return }
        draft.text = input.string
        if persistDraft() {
            cancelled()
            onHome()
        }
    }
    private func updateActions() {
        submit.isEnabled = !draft.parts.isEmpty || !input.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let selected = table.selectedRow
        remove.isEnabled = draft.parts.indices.contains(selected)
        restage.isEnabled = remove.isEnabled && draft.parts[selected].url == nil
    }

    func tableViewSelectionDidChange(_ notification: Notification) { updateActions() }

    private func fail(_ message: String) {
        hint.stringValue = message
        hint.isHidden = false
        hint.toolTip = message
        arrange()
    }

    @discardableResult private func persistDraft() -> Bool {
        do { try draft.persist(store); return true } catch { fail(error.localizedDescription); return false }
    }

    func textDidChange(_ notification: Notification) {
        draft.text = input.string
        input.needsDisplay = true
        updateActions()
        if !input.hasMarkedText() { persistDraft() }
    }

    private func reloadAttachments() {
        table.reloadData()
        if draft.parts.count == 1 {
            table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        }
        updateActions()
        arrange()
    }
    private func arrange() {
        let empty = draft.parts.isEmpty
        attachmentControls.forEach { $0.isHidden = empty }
        keys.isHidden = !empty
        home.frame.origin.x = empty ? 110 : 313
        let bottom: CGFloat = empty ? 38 : 84
        let height = bottom + (hint.isHidden ? 0 : 22) + 100
        if frame.height != height {
            if let window {
                var rect = window.frame
                rect.origin.y += rect.height - height
                rect.size.height = height
                if let frame = window.screen?.visibleFrame {
                    rect.origin.y = max(frame.minY, min(frame.maxY - height, rect.origin.y))
                }
                window.setFrame(rect, display: true)
            } else { setFrameSize(NSSize(width: 560, height: height)) }
        }
        hint.frame.origin.y = bottom + 2
        hint.frame.size.width = copyButton.isHidden ? 540 : 406
        copyButton.frame.origin.y = bottom - 1
        scroll.frame.origin.y = height - 100
    }

    private func describe(_ part: CaptureDraft.DraftPart) -> String {
        let kind = ["link": jxText("Link"), "image": jxText("Image"), "pdf": "PDF", "file": jxText("File")][part.kind] ?? part.kind
        let name = part.filename ?? part.url ?? part.id
        guard part.url == nil else { return kind + " · " + name }
        if UUID(uuidString: part.id) == nil { return jxText("⚠ Invalid part ID · ") + name }
        if !FileManager.default.fileExists(atPath: CaptureDraft.staged(store, part).path) {
            return jxText("⚠ Missing file · ") + name
        }
        return kind + " · " + name
    }

    // MARK: table
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        LibrarySelection()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { draft.parts.count }
    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        let cell = NSTextField(labelWithString: describe(draft.parts[row]))
        cell.lineBreakMode = .byTruncatingMiddle
        return cell
    }
    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { true }

    @objc private func chooseFiles() {
        choosingFile = true
        defer {
            choosingFile = false
            window?.makeKeyAndOrderFront(nil)
            resume()
        }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.prompt = jxText("Add to draft")
        guard panel.runModal() == .OK else { return }
        attachMany(panel.urls)
    }

    @objc private func removeSelection() { removeSelected() }
    @objc private func saveSelection() { if !input.hasMarkedText() { commit() } }

    @objc private func restageSelection() {
        choosingFile = true
        defer {
            choosingFile = false
            window?.makeKeyAndOrderFront(nil)
            resume()
        }
        guard table.selectedRow >= 0, table.selectedRow < draft.parts.count else { return }
        let part = draft.parts[table.selectedRow]
        guard part.url == nil else { fail(jxText("Links do not require a replacement file.")); return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.prompt = jxText("Replace file")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        _ = restagePart(part, from: url)
    }

    // Removing a part also clears its staged copy.
    // The original file stays where the user put it.
    func removeSelected() {
        guard table.selectedRow >= 0 else { return }
        remove(at: table.selectedRow)
    }
    func remove(at index: Int) {
        guard draft.parts.indices.contains(index) else { return }
        let part = draft.parts.remove(at: index)
        guard persistDraft() else { draft.parts.insert(part, at: index); return }
        if part.url == nil, UUID(uuidString: part.id) != nil { try? FileManager.default.removeItem(at: CaptureDraft.staged(store, part)) }
        repaired()
    }

    private func repaired() {
        if copyButton.isHidden { hint.isHidden = true }
        reloadAttachments()
        resume()
    }

    // Replace the staged copy under the same part ID and refresh its checksum.
    @discardableResult
    func restagePart(_ part: CaptureDraft.DraftPart, from url: URL) -> Bool {
        do {
            let size = (try url.resourceValues(forKeys: [.fileSizeKey])).fileSize ?? 0
            guard size <= CaptureDraft.byteLimit else {
                throw LocalFailure(jxText("“%1$@” exceeds 100 MB. Compress or split the file.", url.lastPathComponent))
            }
            guard let index = draft.parts.firstIndex(where: { $0.id == part.id }) else { return false }
            var fixed = part
            let type = CapturePlanner.kind(of: url)
            fixed.filename = url.lastPathComponent
            fixed.kind = type.kind
            fixed.mime = type.mime
            if UUID(uuidString: fixed.id) == nil { fixed.id = UUID().uuidString.lowercased() }
            // The old manifest remains usable even if the process exits before the atomic write.
            fixed.storageID = UUID().uuidString.lowercased()
            fixed.digest = try stage(fixed, from: url)
            draft.parts[index] = fixed
            guard persistDraft() else {
                draft.parts[index] = part
                try? FileManager.default.removeItem(at: CaptureDraft.staged(store, fixed))
                return false
            }
            try? FileManager.default.removeItem(at: CaptureDraft.staged(store, part))
            repaired()
            return true
        } catch { fail(error.localizedDescription); return false }
    }

    // MARK: attachments
    private func stage(_ part: CaptureDraft.DraftPart, from source: URL) throws -> String {
        let fm = FileManager.default
        let resolved = source.resolvingSymlinksInPath()
        let facts = try resolved.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard facts.isRegularFile == true, (1...CaptureDraft.byteLimit).contains(facts.fileSize ?? 0),
              UUID(uuidString: part.id) != nil else { throw LocalFailure(jxText("The file is unreadable, empty or larger than 100 MB.")) }
        let directory = CaptureDraft.dir(store)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let temp = directory.appendingPathComponent(".incoming-" + UUID().uuidString)
        defer { try? fm.removeItem(at: temp) }
        try fm.copyItem(at: resolved, to: temp)
        let digest = try store.checksum(temp)
        guard Darwin.rename(temp.path, CaptureDraft.staged(store, part).path) == 0 else {
            throw LocalFailure(jxText("Could not add the file. You can still recover the draft."))
        }
        return digest
    }

    private func append(_ part: CaptureDraft.DraftPart) -> Bool {
        guard draft.parts.count < CaptureDraft.partLimit else {
            fail(jxText("Split this record into two. Each record can hold up to %1$@ parts.", CaptureDraft.partLimit))
            return false
        }
        draft.parts.append(part)
        guard persistDraft() else {
            draft.parts.removeLast()
            if part.url == nil { try? FileManager.default.removeItem(at: CaptureDraft.staged(store, part)) }
            return false
        }
        reloadAttachments()
        resume()
        return true
    }

    // Return nil on success or a helpful reason for each failed file.
    @discardableResult
    private func attachOne(_ url: URL) -> String? {
        do {
            let size = (try url.resourceValues(forKeys: [.fileSizeKey])).fileSize ?? 0
            guard size <= CaptureDraft.byteLimit else {
                throw LocalFailure(jxText("This file exceeds 100 MB. Compress or split it."))
            }
            let type = CapturePlanner.kind(of: url)
            var part = CaptureDraft.DraftPart(id: UUID().uuidString.lowercased(), kind: type.kind,
                                            filename: url.lastPathComponent, mime: type.mime, url: nil,
                                            digest: nil)
            guard draft.parts.count < CaptureDraft.partLimit else { throw LocalFailure(jxText("This record is full.")) }
            part.digest = try stage(part, from: url)
            return append(part) ? nil : hint.stringValue
        } catch { return error.localizedDescription }
    }

    func attach(_ url: URL) {
        if let issue = attachOne(url) { keepRejected(url.lastPathComponent, reason: issue) }
    }
    private func keepRejected(_ name: String, reason: String) {
        let part = CaptureDraft.DraftPart(id: UUID().uuidString.lowercased(), kind: "file", filename: name, mime: nil, url: nil)
        draft.parts.append(part)
        _ = persistDraft()
        reloadAttachments()
        fail("“" + name + jxText("” could not be added: ") + reason + jxText(". Replace or remove this item."))
    }

    // Identify every failed file in a batch for replacement or removal.
    private func attachMany(_ urls: [URL]) {
        guard urls.count <= CaptureDraft.partLimit - draft.parts.count else {
            keepRejected(jxText("Selection of %1$@ files", urls.count), reason: jxText("Too many files for one record. Choose fewer files.")); return
        }
        urls.forEach(attach)
    }

    func attachImage(_ data: Data) {
        do {
            guard draft.parts.count < CaptureDraft.partLimit else { throw LocalFailure(jxText("This record is full.")) }
            guard data.count <= CaptureDraft.byteLimit else { throw LocalFailure(jxText("The pasted image exceeds 100 MB.")) }
            let type = CapturePlanner.imageMime(data)
            var part = CaptureDraft.DraftPart(id: UUID().uuidString.lowercased(), kind: type.kind,
                                            filename: jxText("Pasted image.") + type.ext, mime: type.mime, url: nil,
                                            digest: nil)
            try FileManager.default.createDirectory(at: CaptureDraft.dir(store), withIntermediateDirectories: true)
            try data.write(to: CaptureDraft.staged(store, part))
            part.digest = try store.checksum(CaptureDraft.staged(store, part))
            if !append(part) { keepRejected(part.filename ?? part.kind, reason: hint.stringValue) }
        } catch { keepRejected(jxText("Pasted image"), reason: error.localizedDescription) }
    }

    func attachLink(_ url: URL) {
        let part = CaptureDraft.DraftPart(id: UUID().uuidString.lowercased(), kind: "link",
                                        filename: nil, mime: nil, url: url.absoluteString)
        if !append(part) { keepRejected(url.absoluteString, reason: hint.stringValue) }
    }

    // NSPasteboard.general is touched only here — the explicit paste path.
    private func explicitPaste() {
        let board = NSPasteboard.general
        let files = board.readObjects(forClasses: [NSURL.self],
                                      options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        let image = board.data(forType: .png) ?? board.data(forType: .tiff)
            ?? board.data(forType: NSPasteboard.PasteboardType("public.jpeg"))
        let url = board.string(forType: .URL)
        let text = board.string(forType: .string)
        switch CapturePlanner.choose(files: files, image: image, url: url, text: text) {
        case .files(let list): attachMany(list)
        case .image(let data): attachImage(data)
        case .link(let value):
            if let link = URL(string: value) { attachLink(link) }
        case .text(let value):
            input.insertText(value, replacementRange: input.selectedRange())
        case .none: break
        }
    }

    // MARK: drag in
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        sender.draggingPasteboard.canReadObject(forClasses: [NSURL.self],
                                              options: [.urlReadingFileURLsOnly: true]) ? .copy : []
    }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty else { return false }
        attachMany(urls)
        return true
    }

    // MARK: keys
    // Even plain notes use the unified item format. Keep the original draft until the
    // stable IDs, checksums, text and bytes all match on readback.
    func commit() {
        guard !input.hasMarkedText() else { return }
        guard !draft.parts.isEmpty || !input.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            resume()
            return
        }
        do {
            draft.text = input.string
            if draft.textPartID == nil {
                draft.textPartID = UUID().uuidString.lowercased()
            }
            try draft.persist(store)
            // A missing, changed or invalid part blocks the whole save.
            var blocked: [String] = []
            for index in draft.parts.indices where draft.parts[index].url == nil {
                let part = draft.parts[index]
                guard UUID(uuidString: part.id) != nil else {
                    blocked.append(jxText("Damaged part ID: ") + (part.filename ?? part.id)); continue
                }
                let file = CaptureDraft.staged(store, part)
                guard FileManager.default.fileExists(atPath: file.path) else {
                    blocked.append(jxText("Missing file: ") + (part.filename ?? part.id)); continue
                }
                let sha = try store.checksum(file)
                if let digest = part.digest, digest != sha {
                    blocked.append(jxText("File changed: ") + (part.filename ?? part.id)); continue
                }
                if part.digest == nil { draft.parts[index].digest = sha }   // Add the missing checksum to a 3.0 draft.
            }
            if !blocked.isEmpty {
                fail(blocked.joined(separator: "; ") + jxText(". Choose Remove or Replace to continue."))
                return
            }
            let drafts = CapturePlanner.compose(text: input.string, textPartID: draft.textPartID!,
                                                parts: draft.parts) { CaptureDraft.staged(store, $0) }
            guard !drafts.isEmpty else { collapse(); return }
            guard drafts.count <= CaptureDraft.partLimit else {
                throw LocalFailure(jxText("Split this record into two. Each record can hold up to %1$@ parts.", CaptureDraft.partLimit))
            }
            // Reuse the receipt only if the kind, manifest, text and bytes match.
            // Preserve the draft and the published record on conflict.
            let publishedFile = store.root.appendingPathComponent(draft.id)
                .appendingPathComponent("record.json")
            if FileManager.default.fileExists(atPath: publishedFile.path) {
                guard CaptureDraft.publishedMatches(draft, store: store),
                      let existing = try? JSONDecoder().decode(LocalRecord.self,
                               from: Data(contentsOf: publishedFile)) else {
                    copyButton.isHidden = false
                    throw LocalFailure(jxText("This ID already exists. Save a new entry to keep both."))
                }
                try draft.markMigration(store)
                finish(existing)
                return
            }
            let record = try store.item(drafts, source: "Mac Quick Capture", id: draft.id)
            let manifest = try store.itemManifest(record)
            guard manifest.count == drafts.count else { throw LocalFailure(jxText("The saved part count differs. Try again.")) }
            for (expect, part) in zip(drafts, manifest) {
                guard expect.part.id == part.id, expect.part.kind == part.kind,
                      expect.part.text == part.text, expect.part.url == part.url,
                      expect.part.filename == part.filename else {
                    throw LocalFailure(jxText("The saved content differs. Your files remain in the draft."))
                }
            }
            guard CaptureDraft.publishedMatches(draft, store: store) else { throw LocalFailure(jxText("The saved files differ from the draft. Your draft is safe.")) }
            try draft.markMigration(store)
            finish(record)
        } catch { fail(error.localizedDescription) }   // Keep the draft on failure.
    }
    @objc func saveCopy() {
        guard !copyButton.isHidden, !input.hasMarkedText() else { return }
        var copy = draft
        copy.id = UUID().uuidString.lowercased()
        copy.textPartID = nil
        copy.text = input.string
        for index in copy.parts.indices {
            if copy.parts[index].url == nil && copy.parts[index].storageID == nil {
                copy.parts[index].storageID = copy.parts[index].id
            }
            copy.parts[index].id = UUID().uuidString.lowercased()
        }
        do { try copy.persist(store) } catch { fail(error.localizedDescription); return }
        draft = copy
        copyButton.isHidden = true
        commit()
    }

    private func finish(_ record: LocalRecord) {
        CaptureDraft.clear(store)
        draft = .fresh(store)
        input.string = ""
        input.undoManager?.removeAllActions(withTarget: input)
        hint.isHidden = true
        reloadAttachments()
        saved(record)
    }
    func collapse() {
        draft.text = input.string
        if persistDraft() { cancelled() }
    }
}

// Non-modal saved receipt: shows what was kept locally, lets the user reopen the
// original, and reports sync coverage without taking keyboard focus.
@MainActor
final class QuickReceiptView: NSView {
    private let record: LocalRecord
    private let store: LocalStore
    private let status = NSTextField(labelWithString: "")
    private let title = NSTextField(labelWithString: "")
    private var proxies: [ActionProxy] = []

    init(record: LocalRecord, store: LocalStore, address: String,
         resumeWork: @escaping () -> Void, locate: @escaping (URL) -> Void,
         showLocal: @escaping (LocalRecord) -> Void) {
        self.record = record
        self.store = store
        super.init(frame: NSRect(x: 0, y: 0, width: 320, height: 96))
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.frame = NSRect(x: 14, y: 62, width: 292, height: 20)
        title.lineBreakMode = .byTruncatingTail
        addSubview(title)
        status.frame = NSRect(x: 14, y: 42, width: 292, height: 18)
        status.font = .systemFont(ofSize: 11)
        status.textColor = .secondaryLabelColor
        addSubview(status)
        let open = NSButton(title: jxText("Open"), target: nil, action: nil)
        open.frame = NSRect(x: 10, y: 8, width: 90, height: 26)
        open.bezelStyle = .rounded
        open.setAccessibilityIdentifier("receipt-open-original")
        let done = NSButton(title: jxText("Done"), target: nil, action: nil)
        done.frame = NSRect(x: 106, y: 8, width: 96, height: 26)
        done.bezelStyle = .rounded
        done.setAccessibilityIdentifier("receipt-resume")
        let local = NSButton(title: jxText("Local copy"), target: nil, action: nil)
        local.frame = NSRect(x: 208, y: 8, width: 100, height: 26)
        local.bezelStyle = .rounded
        local.setAccessibilityIdentifier("receipt-show-local")
        addSubview(open); addSubview(done); addSubview(local)
        func wire(_ button: NSButton, _ run: @escaping () -> Void) {
            let proxy = ActionProxy(run)
            button.target = proxy
            button.action = #selector(ActionProxy.invoke)
            proxies.append(proxy)
        }
        wire(open) { [weak self] in
            guard let self else { return }
            if let url = FindActions.localOriginalURL(of: self.record, store: self.store) { locate(url) }
            else { showLocal(self.record) }
        }
        wire(done) { resumeWork() }
        wire(local) { showLocal(record) }
        title.stringValue = Self.excerpt(record, store: store)
        update()
    }
    required init?(coder: NSCoder) { nil }

    nonisolated static func excerpt(_ record: LocalRecord, store: LocalStore? = nil) -> String {
        if let store { return RecordLabels.title(record, store: store) }
        if let text = record.text, let line = RecordLabels.firstLine(text) { return line }
        if let url = record.url { return url }
        if let name = record.filename { return name }
        return RecordLabels.partKindName(record.kind)
    }
    func update() {
        let pending = store.pending(record)
        status.stringValue = pending ? jxText("Saved locally · Sync pending") : jxText("Synced to library")
        title.stringValue = Self.excerpt(record, store: store)
    }
}

// Where Enter opens: the durable local original — record original, first stored
// item part file, the recorded link, or the record directory in Finder.
enum FindActions {
    static func localOriginalURL(of record: LocalRecord, store: LocalStore) -> URL? {
        let original = store.file(record, "original")
        if FileManager.default.fileExists(atPath: original.path) { return original }
        if record.kind == "item", let manifest = try? store.itemManifest(record),
           let part = manifest.first(where: { $0.digest != nil }) {
            let file = store.file(record, "parts/" + part.id)
            if FileManager.default.fileExists(atPath: file.path) { return file }
            if let link = manifest.first(where: { $0.url != nil })?.url, let url = URL(string: link) {
                return url
            }
        }
        if let link = record.url, let url = URL(string: link) { return url }
        return nil
    }
    static func reveal(_ record: LocalRecord, store: LocalStore) {
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: store.root.appendingPathComponent(record.id).path)
    }
}

// Retained NSButton target for closures.
final class ActionProxy: NSObject {
    private let run: () -> Void
    init(_ run: @escaping () -> Void) { self.run = run }
    @objc func invoke() { run() }
}
