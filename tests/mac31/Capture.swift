import AppKit

struct CaptureProbe {
    @MainActor static func main() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        let store = try LocalStore(root: root.appendingPathComponent("records"))
        var saved = [LocalRecord]()
        var cancelled = false
        let view = try QuickCaptureView(store: store, saved: { saved.append($0) }, cancelled: { cancelled = true })
        // Exercise the real panel without activating an app on a contributor's desktop.
        let timeline = QuickFindView(store: store)
        let homeWindow = TimelineWindow(timeline: timeline)
        defer { homeWindow.close() }
        precondition(homeWindow.styleMask.contains(.nonactivatingPanel) && homeWindow.canBecomeKey)
        precondition(!homeWindow.hidesOnDeactivate && !homeWindow.becomesKeyOnlyIfNeeded && homeWindow.level == .normal)
        let search = homeWindow.initialFirstResponder as! NSSearchField
        precondition(search.accessibilityIdentifier() == "find-query")
        let books = timeline.subviews.first { $0.accessibilityIdentifier() == "open-weread" }!
        for width: CGFloat in [560, 668, 734] {
            homeWindow.setContentSize(NSSize(width: width,height: 510))
            timeline.layoutSubtreeIfNeeded()
            precondition(!books.isHidden && timeline.bounds.contains(books.frame))
            for other in timeline.subviews where other !== books && !other.isHidden {
                precondition(!books.frame.intersects(other.frame), "WeRead obscures a timeline control")
            }
        }
        _ = homeWindow.makeFirstResponder(search)
        var requests = 0
        timeline.onCapture = { requests += 1 }
        let newNote = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: homeWindow.windowNumber, context: nil, characters: "n", charactersIgnoringModifiers: "n",
            isARepeat: false, keyCode: 45)!
        precondition(homeWindow.performKeyEquivalent(with: newNote) && requests == 1)
        precondition(!homeWindow.isVisible && !NSApp.isActive)
        print("PASS timeline search focus and Command-N routing")
        let opening = InputPanel.Opening(time: 1, front: 5, events: [0, 0])
        precondition(opening.canRetry(at: .init(time: 1.45, front: 5, events: [0, 0])))
        precondition(!opening.canRetry(at: .init(time: 1.05, front: 5, events: [1, 0])))
        precondition(!opening.canRetry(at: .init(time: 1.05, front: 6, events: [0, 0])))
        precondition(!opening.canRetry(at: .init(time: 2, front: 5, events: [0, 0])))
        let panel = InputPanel()
        panel.install(view)
        defer { panel.close() }
        precondition(panel.styleMask.contains(.nonactivatingPanel))
        precondition(!panel.hidesOnDeactivate && panel.canBecomeKey && !panel.becomesKeyOnlyIfNeeded)
        precondition(panel.contentView === view && panel.initialFirstResponder === view.input)
        for visible in [NSRect(x: -1920, y: -80, width: 1920, height: 1050),
                        NSRect(x: 0, y: 0, width: 1440, height: 870),
                        NSRect(x: 1440, y: 310, width: 860, height: 650)] {
            for x in [visible.minX, visible.midX, visible.maxX] {
                let pointer = NSPoint(x: x, y: visible.maxY + 10)
                let origin = InputPanel.origin(size: panel.frame.size, frame: visible, anchor: pointer)
                let placed = NSRect(origin: origin, size: panel.frame.size)
                precondition(visible.contains(placed) && abs(placed.maxY - visible.maxY + 8) < 1)
                let keyOrigin = InputPanel.origin(size: panel.frame.size, frame: visible, anchor: nil)
                precondition(visible.contains(NSRect(origin: keyOrigin, size: panel.frame.size)))
            }
        }
        func button(_ id: String) -> NSButton {
            view.subviews.compactMap { $0 as? NSButton }.first { $0.accessibilityIdentifier() == id }!
        }
        precondition(button("capture-save").isEnabled == false && !button("capture-home").isHidden)
        view.resume()
        precondition(panel.firstResponder === view.input)
        view.commit()
        precondition(saved.isEmpty && !cancelled)
        view.input.insertText("Home draft", replacementRange: NSRange(location:0, length:0))
        precondition(button("capture-save").isEnabled)
        var home = false
        view.onHome = { home = true }
        button("capture-home").performClick(nil)
        precondition(home && cancelled && CaptureDraft.read(store).text == "Home draft")
        cancelled = false
        let shortcut = NSEvent.keyEvent(with:.keyDown, location:.zero, modifierFlags:.command, timestamp:0,
            windowNumber:panel.windowNumber, context:nil, characters:"a", charactersIgnoringModifiers:"a",
            isARepeat:false, keyCode:0)!
        precondition(panel.performKeyEquivalent(with: shortcut) && view.input.selectedRange().length == 10)
        precondition(!panel.isVisible && !NSApp.isActive)
        print("PASS nonactivating panel, screen bounds, initial responder, empty input, home draft and Select All")
        let compact = view.frame.height
        let route = CaptureTextView.action
        precondition(route(36, [], true) == .system && route(53, [], true) == .system)
        precondition(route(36, .shift, false) == .newline && route(36, .command, false) == .save)
        precondition(route(76, [], false) == .save && route(53, [], false) == .cancel)
        func press(_ code: UInt16, _ flags: NSEvent.ModifierFlags = []) {
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                                         timestamp: 0, windowNumber: 0, context: nil, characters: "\r",
                                         charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: code)!
            view.input.keyDown(with: event)
        }
        view.input.string = "Line one"
        view.input.setSelectedRange(NSRange(location: 8, length: 0))
        press(36, .shift)
        precondition(view.input.string == "Line one\n" && saved.isEmpty)
        press(53)
        precondition(cancelled && CaptureDraft.read(store).text == "Line one\n")
        press(36)
        precondition(saved.count == 1 && view.input.string.isEmpty)
        view.input.string = "Another note"
        press(36, .command)
        precondition(saved.count == 2 && saved[0].id != saved[1].id)
        let first = try store.itemManifest(saved[0])
        let second = try store.itemManifest(saved[1])
        precondition(first[0].text == "Line one\n" && second[0].text == "Another note")
        let file = root.appendingPathComponent("sample.txt")
        try Data("text".utf8).write(to: file)
        view.attach(file)
        let homeButton = button("capture-home")
        precondition(!homeButton.isHidden && homeButton.frame.minX >= button("capture-remove").frame.maxX)
        precondition(homeButton.frame.maxX < button("capture-save").frame.minX)
        precondition(view.frame.height > compact && view.parts.count == 1)
        let staged = CaptureDraft.staged(store, view.parts[0])
        let original = view.parts[0]
        let manifest = CaptureDraft.json(store)
        let backup = root.appendingPathComponent("before.json")
        let fm = FileManager.default
        try fm.moveItem(at: manifest, to: backup)
        try fm.createDirectory(at: manifest, withIntermediateDirectories: false)
        try Data("new".utf8).write(to: file)
        precondition(!view.restagePart(original, from: file))
        let old = try Data(contentsOf: staged)
        precondition(old == Data("text".utf8) && view.parts[0] == original)
        try fm.removeItem(at: manifest)
        try fm.moveItem(at: backup, to: manifest)
        precondition(view.restagePart(original, from: file))
        let updated = CaptureDraft.read(store).parts[0]
        precondition(updated.id == original.id && updated.digest != original.digest && !fm.fileExists(atPath: staged.path))
        try fm.removeItem(at: CaptureDraft.staged(store, updated))
        view.input.string = "Keep this draft"
        press(36)
        precondition(saved.count == 2 && CaptureDraft.read(store).text == "Keep this draft")
        precondition(CaptureDraft.read(store).parts.count == 1)
        view.remove(at: 0)
        press(36)
        precondition(saved.count == 3 && view.frame.height == compact && view.parts.isEmpty)
        let duplicate = CaptureDraft(id: saved[0].id, text: "Different", textPartID: nil, parts: [])
        try duplicate.persist(store)
        let recovered = try QuickCaptureView(store: store, saved: { saved.append($0) }, cancelled: {})
        recovered.commit()
        precondition(saved.count == 3)
        recovered.saveCopy()
        precondition(saved.count == 4 && saved[3].id != saved[0].id)
        let copy = try store.itemManifest(saved[3])
        precondition(copy.first?.text == "Different")
        print("PASS staging rollback, recover as new, Return, keypad, Shift, Command, IME routing, Esc, repeat capture, missing original and retry")
    }
}
