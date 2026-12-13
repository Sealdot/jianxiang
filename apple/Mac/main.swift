import AppKit

// Derived OCR runs only after the record is durable; it never blocks saving.
// 3.0 items index images through the shared NativeLibrary helper (per-part
// ocr-<id>.txt / candidate-<id>.txt); a lone legacy "image" record keeps the
// ocr.json convention so older stores still read.
enum PostSave {
    static func recognize(_ record: LocalRecord, store: LocalStore, done: @escaping @MainActor () -> Void = {}) {
        Task { @MainActor in
            if record.kind == "item" { await NativeLibrary.indexImages(record, store: store) }
            if record.kind == "image" {
                _ = try? await Task.detached(priority: .utility) { try store.recognizeIfNeeded(record) }.value
            }
            done()
        }
    }
}


final class InputPanel: NSPanel {
    override var canBecomeKey: Bool { true }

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

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var item: NSStatusItem!
    private let state = NSMenuItem(title: "Local queue", action: nil, keyEquivalent: "")
    private let hotkeyState = NSMenuItem(title: "Shortcut", action: nil, keyEquivalent: "")
    private var connectItem: NSMenuItem?
    private var menu: NSMenu?
    private var shortcut: HotKey?
    private var store: LocalStore?
    private var auto: AutoSync?
    private var panel: InputPanel?
    private var capture: QuickCaptureView?
    private var receiptPanel: NSPanel?
    private var receipt: QuickReceiptView?
    private var findWindow: NSWindow?
    private var libraryWindow: NSWindow?
    private var lastThought: LocalRecord?
    private var latestItem: NSMenuItem?
    private var receiptTimer: Timer?
    private var previous: NSRunningApplication?

    private var paired: Bool { Connection.current.identity != nil }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        PairedEndpoint.observe("armed")
        KnowledgeVault.shared.start()
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let image = NSImage(systemSymbolName: "text.book.closed", accessibilityDescription: "Jianxiang") {
            item.button?.image = image
        } else {
            item.button?.title = "Jianxiang"
        }
        item.button?.toolTip = "Jianxiang · Click to write, right-click for options"
        item.button?.target = self
        item.button?.action = #selector(statusClicked)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        // Attach the menu only for a secondary click so the primary click still opens capture.
        menu = buildMenu()
        do {
            try bindStore()
            shortcut = try HotKey(defaults: MacRuntimeProfile.preferences) { [weak self] in self?.present() }
            hotkeyState.title = "Shortcut: " + (shortcut?.spec.displayName ?? "Off")
        } catch {
            state.title = error.localizedDescription
        }
    }

    private func buildMenu() -> NSMenu {
        let menu = NSMenu()
        let write = menu.addItem(withTitle: "Quick Capture", action: #selector(present), keyEquivalent: "")
        write.target = self
        let find = menu.addItem(withTitle: "Open Jianxiang", action: #selector(showFind), keyEquivalent: "f")
        find.target = self
        let tools = NSMenu()
        let management = menu.addItem(withTitle: "Settings and tools", action: nil, keyEquivalent: "")
        management.submenu = tools
        let library = tools.addItem(withTitle: "Local libraries…", action: #selector(showLibrary), keyEquivalent: "")
        library.target = self
        tools.addItem(.separator())
        let vault = tools.addItem(withTitle: "Connect Obsidian vault…", action: #selector(chooseVault), keyEquivalent: "")
        vault.target = self
        let archives = tools.addItem(withTitle: "Run pending archives", action: #selector(runArchives), keyEquivalent: "")
        archives.target = self
        tools.addItem(.separator())
        tools.addItem(state)
        tools.addItem(hotkeyState)
        connectItem = tools.addItem(withTitle: "Pair device…", action: #selector(connectOrDisconnect), keyEquivalent: "")
        connectItem?.target = self
        let settings = tools.addItem(withTitle: "Connection settings…", action: #selector(configure), keyEquivalent: "")
        settings.target = self
        let keys = tools.addItem(withTitle: "Keyboard shortcut…", action: #selector(configureHotkey), keyEquivalent: "")
        keys.target = self
        tools.addItem(.separator())
        latestItem = tools.addItem(withTitle: "View last capture", action: #selector(showLatest), keyEquivalent: "")
        latestItem?.target = self
        let web = tools.addItem(withTitle: "Open in browser…", action: #selector(openLibrary), keyEquivalent: "")
        web.target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Jianxiang", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.delegate = self
        return menu
    }

    @objc private func statusClicked() {
        guard let event = NSApp.currentEvent else { return }
        if event.type == .rightMouseUp {
            let menu = menu ?? buildMenu()
            self.menu = menu
            refreshMenu()
            item.menu = menu
            item.button?.performClick(nil)
            item.menu = nil
        } else {
            present()
        }
    }

    private func refreshMenu() {
        connectItem?.title = paired ? "Disconnect device" : "Pair device…"
        hotkeyState.title = "Shortcut: " + (shortcut?.spec.displayName ?? HotKeySpec.resolve(MacRuntimeProfile.preferences).displayName)
        latestItem?.isHidden = lastThought == nil
    }

    private func bindStore() throws {
        auto?.stop()
        auto = nil
        // Keep the standalone library separate. Pairing never uploads or merges earlier captures.
        panel?.orderOut(nil)
        panel = nil
        capture = nil
        hideReceipt()
        receipt = nil
        findWindow?.close()
        findWindow = nil
        libraryWindow?.close()
        libraryWindow = nil
        lastThought = nil
        store = nil
        let disk = try LocalStore.open()
        lastThought = try disk.records().first { $0.kind == "thought" || $0.kind == "item" }
        latestItem?.isHidden = lastThought == nil
        store = disk
        guard Connection.current.identity != nil else {
            state.title = "Disconnected · \(countPending(disk)) local"
            return
        }
        auto = AutoSync(store: disk, didFinish: { [weak self] error in
            guard let self else { return }
            let count = self.countPending(disk)
            if self.paired {
                self.state.title = count > 0 ? "\(count) pending sync" : "Local records synced"
            } else {
                self.state.title = count > 0 ? "Standalone · \(count) saved" : "Standalone library"
            }
            self.state.toolTip = error
            self.receipt?.update()
        })
        auto?.start()
    }
    private func countPending(_ disk: LocalStore) -> Int {
        (try? disk.records().filter(disk.pending).count) ?? 0
    }

    // MARK: Connection
    // Pairing requires a user action. Disconnect stops AutoSync and clears the pairing.
    // Never trigger pairing automatically on launch, network loss or credential failure.
    @objc private func connectOrDisconnect() {
        guard paired else { configure(); return }
        auto?.stop()
        auto = nil
        do {
            try Connection.disconnect()
            try bindStore()
        } catch {
            state.title = error.localizedDescription
            try? bindStore()
        }
    }

    @objc private func configure() {
        // Isolated acceptance counts presentations of this actual pairing panel, without reading window contents.
        PairedEndpoint.observe("pairing-presented")
        let alert = NSAlert()
        alert.messageText = "Connect to Jianxiang"
        alert.informativeText = "Enter the server address and pairing code. Use HTTPS for remote servers. Your previous queue stays with its library."
        let address = NSTextField(string: Connection.current.address), key = NSSecureTextField()
        key.placeholderString = "Owner pairing code"
        let stack = NSStackView(views: [address, key]); stack.orientation = .vertical
        stack.frame = NSRect(x: 0, y: 0, width: 350, height: 56)
        alert.accessoryView = stack
        alert.addButton(withTitle: "Save"); alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn, !key.stringValue.isEmpty else { return }
        Task {
            do {
                let paired = try await Connection(address: address.stringValue, key: key.stringValue).pair(name: "Mac Quick Capture")
                if let old = Connection.current.identity, old != paired.identity {
                    let confirm = NSAlert()
                    confirm.messageText = "Switch libraries or servers?"
                    confirm.informativeText = "The current queue stays with the original library."
                    confirm.addButton(withTitle: "Switch"); confirm.addButton(withTitle: "Cancel")
                    guard confirm.runModal() == .alertFirstButtonReturn else { return }
                }
                try paired.save(); try bindStore()
            } catch { state.title = error.localizedDescription }
        }
    }

    // Save shortcut preferences and register the shortcut independently of pairing.
    @objc private func configureHotkey() {
        let alert = NSAlert()
        alert.messageText = "Keyboard shortcut"
        alert.informativeText = "Change or disable the shortcut for Quick Capture. This leaves your connection unchanged."
        var spec = HotKeySpec.resolve(MacRuntimeProfile.preferences)
        let keyPicker = NSPopUpButton()
        keyPicker.addItems(withTitles: HotKeySpec.keys.map(\.label))
        if let index = HotKeySpec.keys.firstIndex(where: { $0.name == spec.keyName }) {
            keyPicker.selectItem(at: index)
        }
        let control = NSButton(checkboxWithTitle: "⌃ Control", target: nil, action: nil)
        let option = NSButton(checkboxWithTitle: "⌥ Option", target: nil, action: nil)
        let shift = NSButton(checkboxWithTitle: "⇧ Shift", target: nil, action: nil)
        let command = NSButton(checkboxWithTitle: "⌘ Command", target: nil, action: nil)
        control.state = spec.control ? .on : .off
        option.state = spec.option ? .on : .off
        shift.state = spec.shift ? .on : .off
        command.state = spec.command ? .on : .off
        let disabled = NSButton(checkboxWithTitle: "Disable global shortcut", target: nil, action: nil)
        disabled.state = spec.disabled ? .on : .off
        let stack = NSStackView(views: [keyPicker, control, option, shift, command, disabled])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.frame = NSRect(x: 0, y: 0, width: 240, height: 168)
        alert.accessoryView = stack
        alert.addButton(withTitle: "Save"); alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        spec.keyName = HotKeySpec.keys[keyPicker.indexOfSelectedItem].name
        spec.keyCode = HotKeySpec.keys[keyPicker.indexOfSelectedItem].code
        spec.control = control.state == .on
        spec.option = option.state == .on
        spec.shift = shift.state == .on
        spec.command = command.state == .on
        spec.disabled = disabled.state == .on
        HotKeySpec.persist(spec, to: MacRuntimeProfile.preferences)
        shortcut = nil
        do {
            shortcut = try HotKey(spec: spec) { [weak self] in self?.present() }
            hotkeyState.title = "Shortcut: " + spec.displayName
        } catch {
            hotkeyState.title = "Shortcut: " + error.localizedDescription
            state.title = error.localizedDescription
        }
    }

    // MARK: User-initiated bridge notifications
    @objc private func chooseVault() {
        NotificationCenter.default.post(name: ArchiveBridge.chooseKnowledgeVault, object: nil)
    }
    @objc private func runArchives() {
        NotificationCenter.default.post(name: ArchiveBridge.runKnowledgeArchives, object: nil)
    }

    // MARK: Windows
    @objc private func openLibrary() {
        do { NSWorkspace.shared.open(try Connection.current.endpoint()) }
        catch { state.title = error.localizedDescription }
    }

    private func presentWindow(_ window: NSWindow) {
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    @objc private func showFind() {
        guard let store else { state.title = "Local queue unavailable"; return }
        if findWindow == nil {
            // Search the current library. Merging requires a separate selection in Local libraries.
            let view = QuickFindView(store: store)
            let window = NSWindow(contentRect: view.bounds,
                                  styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            window.title = "Jianxiang"
            window.contentView = view
            window.center()
            window.isReleasedWhenClosed = false
            findWindow = window
        }
        refreshTimeline()
        presentWindow(findWindow!)
    }

    @objc private func showLibrary() {
        guard let store else { state.title = "Local queue unavailable"; return }
        if libraryWindow == nil {
            let view = LocalLibraryView(activeStore: store,
                                        bound: (try? LocalStore.boundLibraries()) ?? [],
                                        standalone: try? LocalStore.standalone())
            view.onMerged = { [weak self] _ in
                self?.refreshTimeline()
                self?.state.title = "Merged · Syncing"
                self?.auto?.kick()
            }
            let window = NSWindow(contentRect: view.bounds,
                                  styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            window.title = "Local libraries"
            window.contentView = view
            window.center()
            window.isReleasedWhenClosed = false
            libraryWindow = window
        }
        presentWindow(libraryWindow!)
    }

    // MARK: Capture panel
    @objc private func present() {
        if panel?.isKeyWindow == true { capture?.collapse(); return }
        if let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier != ProcessInfo.processInfo.processIdentifier { previous = front }
        if panel == nil { makePanel() }
        guard let capture else {
            item.button?.toolTip = state.title
            feedback(" Draft unavailable")
            return
        }
        hideReceipt()
        capture.resume()
        NSApp.activate()
        panel?.makeKeyAndOrderFront(nil)
        panel?.makeFirstResponder(capture.input)
    }

    private func makePanel() {
        let p = InputPanel(contentRect: NSRect(x: 0, y: 0, width: 560, height: 138),
                           styleMask: [.borderless], backing: .buffered, defer: false)
        p.center()
        p.hasShadow = true
        p.isOpaque = false
        p.backgroundColor = .clear
        p.title = "Jianxiang"
        p.titleVisibility = .hidden
        p.titlebarAppearsTransparent = true
        p.level = .floating
        p.isReleasedWhenClosed = false
        p.isMovableByWindowBackground = true
        p.hidesOnDeactivate = true
        p.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        guard let store else { return }
        do {
            let view = try QuickCaptureView(store: store, saved: { [weak self] record in
                guard let self, let store = self.store else { return }
                self.lastThought = record
                self.latestItem?.isHidden = false
                self.dismiss()
                self.capture = nil
                self.panel = nil
                self.feedback(" Saved")
                self.refreshTimeline()
                self.auto?.kick()
                PostSave.recognize(record, store: store) { [weak self] in
                    self?.receipt?.update()
                    self?.refreshTimeline()
                }
            }, cancelled: { [weak self] in self?.dismiss() })
            p.setContentSize(view.frame.size)
            view.wantsLayer = true
            view.layer?.cornerRadius = 14
            view.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
            view.layer?.masksToBounds = true
            p.contentView = view
            capture = view
            panel = p
        } catch { state.title = error.localizedDescription }
    }

    private func refreshTimeline() {
        NotificationCenter.default.post(name: Notification.Name("JXTimelineRefresh"), object: nil)
    }

    private var feedbackTimer: Timer?
    private func feedback(_ text: String) {
        feedbackTimer?.invalidate()
        item.button?.title = text
        feedbackTimer = Timer.scheduledTimer(withTimeInterval: 1.4, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let button = self?.item.button else { return }
                button.title = button.image == nil ? "Jianxiang" : ""
                button.toolTip = "Jianxiang · Click to write, right-click for options"
            }
        }
    }

    private func hideReceipt() {
        receiptTimer?.invalidate()
        receiptTimer = nil
        receiptPanel?.orderOut(nil)
    }

    @objc private func showLatest() {
        guard let lastThought, let store else { return }
        hideReceipt()
        let view = QuickReceiptView(record: lastThought, store: store, address: (try? Connection.current.endpoint().absoluteString) ?? "",
            resumeWork: { [weak self] in self?.hideReceipt() },
            locate: { [weak self] url in
                self?.hideReceipt()
                NSWorkspace.shared.open(url)
            }, showLocal: { [weak self] record in
                self?.hideReceipt()
                let alert = NSAlert()
                alert.messageText = "Saved on this Mac · Sync pending"
                let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 340, height: 140))
                let text = NSTextView(frame: scroll.contentView.bounds)
                text.isEditable = false
                text.string = record.text ?? QuickReceiptView.excerpt(record, store: store)
                text.autoresizingMask = [.width]
                scroll.hasVerticalScroller = true
                scroll.documentView = text
                alert.accessoryView = scroll
                alert.addButton(withTitle: "Done")
                alert.runModal()
            })
        let p = NSPanel(contentRect: view.bounds, styleMask: [.nonactivatingPanel, .borderless],
                        backing: .buffered, defer: false)
        p.contentView = view
        p.level = .floating
        p.hasShadow = true
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        if let frame = (NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main)?.visibleFrame {
            p.setFrameTopLeftPoint(NSPoint(x: frame.maxX - view.frame.width - 16, y: frame.maxY - 12))
        }
        receipt = view
        receiptPanel = p
        p.orderFrontRegardless()
        receiptTimer = Timer.scheduledTimer(withTimeInterval: 8, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.hideReceipt() }
        }
    }

    private func dismiss() {
        let restore = NSApp.isActive
        panel?.orderOut(nil)
        if restore, let previous {
            NSApp.yieldActivation(to: previous)
            previous.activate()
        }
        previous = nil
    }
}

extension AppDelegate: NSMenuDelegate {}

MainActor.assumeIsolated {
    let application = NSApplication.shared
    let delegate = AppDelegate()
    application.delegate = delegate
    application.setActivationPolicy(.accessory)
    withExtendedLifetime(delegate) { application.run() }
}
