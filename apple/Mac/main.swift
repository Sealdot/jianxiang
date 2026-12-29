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


@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var item: NSStatusItem!
    private let state = NSMenuItem(title: jxText("Local queue"), action: nil, keyEquivalent: "")
    private let hotkeyState = NSMenuItem(title: jxText("Shortcut"), action: nil, keyEquivalent: "")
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
    private var readingItem: NSMenuItem?
    private var latestItem: NSMenuItem?
    private var receiptTimer: Timer?
    private var storeIssue: String?

    private var paired: Bool { Connection.current.identity != nil }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        PairedEndpoint.observe("armed")
        KnowledgeVault.shared.start()
        WRReader.shared.start()
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let image = NSImage(named: "MenuMark") ?? NSImage(systemSymbolName: "text.book.closed", accessibilityDescription: jxText("Jianxiang")) {
            item.button?.image = image
        } else {
            item.button?.title = jxText("Jianxiang")
        }
        item.button?.toolTip = jxText("Jianxiang · Click to write, right-click for options")
        item.button?.imagePosition = .imageLeading
        item.button?.setAccessibilityLabel(jxText("Jianxiang"))
        item.button?.setAccessibilityIdentifier("jx-menu-capture")
        item.button?.target = self
        item.button?.action = #selector(statusClicked)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        // Attach the menu only for a secondary click so the primary click still opens capture.
        menu = buildMenu()
        do {
            try bindStore()
        } catch {
            storeIssue = error.localizedDescription
            state.title = error.localizedDescription
        }
        do {
            shortcut = try HotKey(defaults: MacRuntimeProfile.preferences) { [weak self] in self?.present() }
            hotkeyState.title = jxText("Shortcut: ") + (shortcut?.spec.displayName ?? jxText("Off"))
        } catch {
            hotkeyState.title = error.localizedDescription
            item.button?.toolTip = error.localizedDescription
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        present()
        return false
    }

    private func buildMenu() -> NSMenu {
        let menu = NSMenu()
        let write = menu.addItem(withTitle: jxText("Quick Capture"), action: #selector(present), keyEquivalent: "")
        write.target = self
        let find = menu.addItem(withTitle: jxText("Open Jianxiang"), action: #selector(showFind), keyEquivalent: "f")
        find.target = self
        if !MacRuntimeProfile.isPreview {
            let reading = menu.addItem(withTitle: WRReader.shared.hasLibrary ? jxText("WeRead library…") : jxText("Connect WeRead…"),action:#selector(showWeRead),keyEquivalent:"")
            reading.target = self
            readingItem = reading
        }
        let tools = NSMenu()
        let management = menu.addItem(withTitle: jxText("Settings and tools"), action: nil, keyEquivalent: "")
        management.submenu = tools
        let language = NSMenu()
        tools.addItem(withTitle:"Language · 语言", action:nil, keyEquivalent:"").submenu = language
        for (key, title) in [("en","English (US)"),("zh-Hans","简体中文")] {
            let choice = language.addItem(withTitle:title, action:#selector(chooseLanguage(_:)), keyEquivalent:"")
            choice.target = self
            choice.representedObject = key
            choice.state = key == MacStrings.preferred ? .on : .off
        }
        language.addItem(.separator())
        language.addItem(withTitle:jxText("Applies on next launch"),action:nil,keyEquivalent:"")
        let library = tools.addItem(withTitle: jxText("Local libraries…"), action: #selector(showLibrary), keyEquivalent: "")
        library.target = self
        tools.addItem(.separator())
        let vault = tools.addItem(withTitle: jxText("Connect Obsidian vault…"), action: #selector(chooseVault), keyEquivalent: "")
        vault.target = self
        let archives = tools.addItem(withTitle: jxText("Run pending archives"), action: #selector(runArchives), keyEquivalent: "")
        archives.target = self
        tools.addItem(.separator())
        tools.addItem(state)
        tools.addItem(hotkeyState)
        connectItem = tools.addItem(withTitle: jxText("Pair device…"), action: #selector(connectOrDisconnect), keyEquivalent: "")
        connectItem?.target = self
        let settings = tools.addItem(withTitle: jxText("Connection settings…"), action: #selector(configure), keyEquivalent: "")
        settings.target = self
        let keys = tools.addItem(withTitle: jxText("Keyboard shortcut…"), action: #selector(configureHotkey), keyEquivalent: "")
        keys.target = self
        tools.addItem(.separator())
        latestItem = tools.addItem(withTitle: jxText("View last capture"), action: #selector(showLatest), keyEquivalent: "")
        latestItem?.target = self
        let web = tools.addItem(withTitle: jxText("Open in browser…"), action: #selector(openLibrary), keyEquivalent: "")
        web.target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: jxText("Quit Jianxiang"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.delegate = self
        return menu
    }

    @objc private func chooseLanguage(_ sender:NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        MacRuntimeProfile.preferences.set(key,forKey:MacStrings.preference)
        for item in sender.menu?.items ?? [] where item.representedObject != nil {
            item.state = item === sender ? .on : .off
        }
    }

    @objc private func statusClicked() {
        // Accessibility actions do not always have an event. The default action is capture.
        let event = NSApp.currentEvent
        let anchor = NSEvent.mouseLocation
        let context = event?.type == .rightMouseUp ||
            (event?.type == .leftMouseUp && event?.modifierFlags.contains(.control) == true)
        if context {
            let menu = menu ?? buildMenu()
            readingItem?.title = WRReader.shared.hasLibrary ? jxText("WeRead library…") : jxText("Connect WeRead…")
            self.menu = menu
            refreshMenu()
            menu.popUp(positioning: nil, at: anchor, in: nil)
        } else {
            // AppKit finishes status-item tracking before the panel takes key focus.
            let clicked = event?.type == .leftMouseUp
            DispatchQueue.main.async { [weak self] in self?.showCapture(at: clicked ? anchor : nil) }
        }
    }

    private func refreshMenu() {
        connectItem?.title = paired ? jxText("Disconnect device") : jxText("Pair device…")
        if let shortcut { hotkeyState.title = jxText("Shortcut: ") + shortcut.spec.displayName }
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
        store = disk
        storeIssue = nil
        // Loading the most recent receipt must never gate new captures.
        do {
            lastThought = try disk.records().first { $0.kind == "thought" || $0.kind == "item" }
        } catch {
            state.toolTip = error.localizedDescription
        }
        latestItem?.isHidden = lastThought == nil
        guard Connection.current.identity != nil else {
            state.title = jxText("Disconnected · %1$@ local", countPending(disk))
            return
        }
        auto = AutoSync(store: disk, didFinish: { [weak self] error in
            guard let self else { return }
            let count = self.countPending(disk)
            if self.paired {
                self.state.title = count > 0 ? jxText("%1$@ pending sync", count) : jxText("Local records synced")
            } else {
                self.state.title = count > 0 ? jxText("Standalone · %1$@ saved", count) : jxText("Standalone library")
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
        alert.messageText = jxText("Connect to Jianxiang")
        alert.informativeText = jxText("Enter the server address and pairing code. Use HTTPS for remote servers. Your previous queue stays with its library.")
        let address = NSTextField(string: Connection.current.address), key = NSSecureTextField()
        key.placeholderString = jxText("Owner pairing code")
        let stack = NSStackView(views: [address, key]); stack.orientation = .vertical
        stack.frame = NSRect(x: 0, y: 0, width: 350, height: 56)
        alert.accessoryView = stack
        alert.addButton(withTitle: jxText("Save")); alert.addButton(withTitle: jxText("Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn, !key.stringValue.isEmpty else { return }
        Task {
            do {
                let paired = try await Connection(address: address.stringValue, key: key.stringValue).pair(name: "Mac Quick Capture")
                if let old = Connection.current.identity, old != paired.identity {
                    let confirm = NSAlert()
                    confirm.messageText = jxText("Switch libraries or servers?")
                    confirm.informativeText = jxText("The current queue stays with the original library.")
                    confirm.addButton(withTitle: jxText("Switch")); confirm.addButton(withTitle: jxText("Cancel"))
                    guard confirm.runModal() == .alertFirstButtonReturn else { return }
                }
                try paired.save(); try bindStore()
            } catch { state.title = error.localizedDescription }
        }
    }

    // Save shortcut preferences and register the shortcut independently of pairing.
    @objc private func configureHotkey() {
        let alert = NSAlert()
        alert.messageText = jxText("Keyboard shortcut")
        alert.informativeText = jxText("Change or disable the shortcut for Quick Capture. This leaves your connection unchanged.")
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
        let disabled = NSButton(checkboxWithTitle: jxText("Disable global shortcut"), target: nil, action: nil)
        disabled.state = spec.disabled ? .on : .off
        let stack = NSStackView(views: [keyPicker, control, option, shift, command, disabled])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.frame = NSRect(x: 0, y: 0, width: 240, height: 168)
        alert.accessoryView = stack
        alert.addButton(withTitle: jxText("Save")); alert.addButton(withTitle: jxText("Cancel"))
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
            hotkeyState.title = jxText("Shortcut: ") + spec.displayName
        } catch {
            hotkeyState.title = jxText("Shortcut: ") + error.localizedDescription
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
        if let timeline = window as? TimelineWindow {
            timeline.orderFrontRegardless()
            timeline.makeKeyAndOrderFront(nil)
            if let search = timeline.initialFirstResponder { timeline.makeFirstResponder(search) }
            return
        }
        NSApp.activate()
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }

    @objc private func showWeRead() { WRReader.shared.open() }

    @objc private func showFind() {
        guard let store else { reportFailure(storeIssue ?? state.title); return }
        if findWindow == nil {
            // Search the current library. Merging requires a separate selection in Local libraries.
            let view = QuickFindView(store: store)
            view.onCapture = { [weak self] in self?.present() }
            let window = TimelineWindow(timeline: view)
            window.title = jxText("Jianxiang")
            findWindow = window
        }
        refreshTimeline()
        presentWindow(findWindow!)
    }

    @objc private func showLibrary() {
        guard let store else { state.title = jxText("Local queue unavailable"); return }
        if libraryWindow == nil {
            let view = LocalLibraryView(activeStore: store,
                                        bound: (try? LocalStore.boundLibraries()) ?? [],
                                        standalone: try? LocalStore.standalone())
            view.onMerged = { [weak self] _ in
                self?.refreshTimeline()
                self?.state.title = jxText("Merged · Syncing")
                self?.auto?.kick()
            }
            let window = NSWindow(contentRect: view.bounds,
                                  styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            window.title = jxText("Local libraries")
            window.contentView = view
            window.center()
            window.isReleasedWhenClosed = false
            libraryWindow = window
        }
        presentWindow(libraryWindow!)
    }

    // MARK: Quick capture
    @objc private func present() {
        showCapture(at: nil)
    }

    private func showCapture(at anchor: NSPoint?) {
        guard NSApp.modalWindow == nil else {
            NSApp.modalWindow?.makeKeyAndOrderFront(nil)
            return
        }
        if store == nil {
            do { try bindStore() }
            catch { storeIssue = error.localizedDescription }
        }
        guard store != nil else { reportFailure(storeIssue ?? state.title); return }
        hideReceipt()
        if panel == nil { makePanel() }
        guard let panel, let capture else { return }
        let pointer = anchor ?? NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(pointer) } ?? NSScreen.main
        panel.reveal(capture, visibleFrame: screen?.visibleFrame, anchor: anchor)
    }

    private func reportFailure(_ message: String) {
        state.title = message
        let alert = NSAlert()
        alert.messageText = jxText("Cannot open Quick Capture")
        alert.informativeText = message
        alert.addButton(withTitle: jxText("Retry"))
        alert.addButton(withTitle: jxText("Close"))
        NSApp.activate()
        alert.window.level = .floating
        alert.window.orderFrontRegardless()
        if alert.runModal() == .alertFirstButtonReturn {
            DispatchQueue.main.async { [weak self] in self?.present() }
        }
    }

    private func makePanel() {
        let p = InputPanel()
        guard let store else { return }
        do {
            let view = try QuickCaptureView(store: store, saved: { [weak self] record in
                guard let self, let store = self.store else { return }
                self.lastThought = record
                self.latestItem?.isHidden = false
                self.dismiss()
                self.capture = nil
                self.panel = nil
                self.feedback(jxText(" Saved"))
                (self.findWindow?.contentView as? QuickFindView)?.didCapture(record, in: store)
                self.auto?.kick()
                // Only newly saved links may load automatically. Older links require a reader action.
                if !MacRuntimeProfile.isPreview {
                    Task(priority: .utility) { await LinkIndex.shared.index(store, record: record) }
                }
                PostSave.recognize(record, store: store) { [weak self] in
                    self?.receipt?.update()
                    self?.refreshTimeline()
                }
            }, cancelled: { [weak self] in self?.dismiss() })
            view.onHome = { [weak self] in self?.showFind() }
            p.install(view)
            capture = view
            panel = p
        } catch { reportFailure(error.localizedDescription) }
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
                button.title = button.image == nil ? jxText("Jianxiang") : ""
                button.toolTip = jxText("Jianxiang · Click to write, right-click for options")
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
                alert.messageText = jxText("Saved on this Mac · Sync pending")
                let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 340, height: 140))
                let text = NSTextView(frame: scroll.contentView.bounds)
                text.isEditable = false
                text.string = record.text ?? QuickReceiptView.excerpt(record, store: store)
                text.autoresizingMask = [.width]
                scroll.hasVerticalScroller = true
                scroll.documentView = text
                alert.accessoryView = scroll
                alert.addButton(withTitle: jxText("Done"))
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
        panel?.orderOut(nil)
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
