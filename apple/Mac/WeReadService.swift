import Foundation
import AppKit
import Security
import LocalAuthentication
import SwiftUI

enum WRKeychain {
    static var query: [String:Any] {
        [kSecClass as String:kSecClassGenericPassword,
         kSecAttrService as String:"cn.jianxiang.personal.mac.weread.v1",
         kSecAttrAccount as String:"WeRead"]
    }
    static func set(_ token: String) throws {
        let value = [kSecValueData as String:Data(token.utf8)]
        var item = query
        item[kSecAttrLabel as String] = "Jianxiang · WeRead"
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        item.merge(value) { _, new in new }
        let status = SecItemAdd(item as CFDictionary,nil)
        if status == errSecDuplicateItem {
            guard SecItemUpdate(query as CFDictionary,value as CFDictionary) == errSecSuccess else { throw WRFailure.secret }
        } else if status != errSecSuccess { throw WRFailure.secret }
    }
    // The legacy login keychain can show an ACL dialog even when LAContext
    // disallows UI. Scope its separate interaction switch to one synchronous
    // lookup, with no suspension, network calls or callbacks to the UI.
    private static let interactionLock = NSLock()
    static func read(interactive: Bool,
                     lookup: (CFDictionary, inout CFTypeRef?) -> OSStatus = { SecItemCopyMatching($0, &$1) }) throws -> String {
        var item = query
        item[kSecReturnData as String] = true
        interactionLock.lock()
        defer { interactionLock.unlock() }
        var previous = DarwinBoolean(false)
        if !interactive {
            let context = LAContext()
            context.interactionNotAllowed = true
            item[kSecUseAuthenticationContext as String] = context
            guard SecKeychainGetUserInteractionAllowed(&previous) == errSecSuccess,
                  SecKeychainSetUserInteractionAllowed(false) == errSecSuccess else { throw WRFailure.secret }
        }
        defer {
            if !interactive { SecKeychainSetUserInteractionAllowed(previous.boolValue) }
        }
        var value: CFTypeRef?
        guard lookup(item as CFDictionary,&value) == errSecSuccess,
              let data = value as? Data, let token = String(data:data,encoding:.utf8), !token.isEmpty
        else { throw WRFailure.secret }
        return token
    }
    static func erase() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard [errSecSuccess,errSecItemNotFound].contains(status) else { throw WRFailure.secret }
    }
}
struct WRAccess {
    var client: (String?, Bool) throws -> WRFetching = { supplied, interactive in
        WRGateway(try supplied ?? WRKeychain.read(interactive:interactive))
    }
    var save: (String) throws -> Void = WRKeychain.set
    var remove: () throws -> Void = WRKeychain.erase
}

extension Notification.Name {
    static let wrFind = Notification.Name("JXWeReadFind")
}

private final class WRWindow: NSWindow {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           let key = event.charactersIgnoringModifiers {
            if key == "f", WRReader.shared.hasLibrary, !WRReader.shared.configuring {
                NotificationCenter.default.post(name: .wrFind, object: self)
                return true
            }
            if key == "w" { performClose(nil); return true }
            if let action = ["v":"paste:","a":"selectAll:","x":"cut:","c":"copy:","z":"undo:"][key],
               NSApp.sendAction(NSSelectorFromString(action),to:nil,from:self) { return true }
        }
        return super.performKeyEquivalent(with:event)
    }
}

@MainActor
final class WRReader: ObservableObject {
    static let shared = WRReader()
    @Published private(set) var library = WRLibrary()
    @Published private(set) var stats = WRStats()
    @Published private(set) var running = false
    @Published private(set) var progress = ""
    @Published private(set) var issue = ""
    @Published var selected: String?
    @Published var query = ""
    @Published var filter = 0
    @Published var configuring = false
    private var access = WRAccess()
    private var disk: WRDisk?
    private var timer: Timer?
    private var run: Task<Void,Never>?
    private var window: NSWindow?
    private var retryAt = 0
    private var loaded = false
    private var now: Int { Int(Date().timeIntervalSince1970) }
    var available: Bool { disk != nil && !MacRuntimeProfile.isPreview }
    var hasLibrary: Bool { library.connected || !library.books.isEmpty || !library.account.isEmpty }

    func start() {
        guard !loaded, !MacRuntimeProfile.isPreview else { return }
        loaded = true
        do {
            let d = WRDisk(root:try LocalStore.applicationContainer().appendingPathComponent("WeRead",isDirectory:true))
            let saved = try d.load()
            library = saved
            disk = d
            stats = saved.stats
            issue = saved.error
            if saved.interrupted == true && !saved.automatic {
                progress = "Sync was interrupted. Click Sync now to resume."
            }
        } catch { issue = WRFailure.storage.message; return }
        timer = Timer.scheduledTimer(withTimeInterval:60,repeats:true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(self,selector:#selector(wake),
                                                         name:NSWorkspace.didWakeNotification,object:nil)
        tick()
    }
    @objc private func wake() { tick() }
    static func due(_ l: WRLibrary, now: Int) -> Bool {
        let resume = l.repairedInitialSync != true && l.lastSync == 0 && l.error == WRFailure.gateway.message
        return l.canAutoSync && (resume || l.interrupted == true || now - l.lastCheck >= 3600)
    }
    private func tick() {
        guard !running, now >= retryAt, Self.due(library,now:now) else { return }
        sync(background:true)
    }
    func open(id: String? = nil, term: String = "") {
        start()
        if let id {
            query = term
            selected = id
            filter = 0
            configuring = false
        }
        if window == nil {
            let w = WRWindow(contentRect:NSRect(x:0,y:0,width:906,height:620),
                             styleMask:[.titled,.closable,.miniaturizable,.resizable],backing:.buffered,defer:false)
            w.title = "WeRead · Jianxiang"
            w.contentMinSize = NSSize(width:796,height:556)
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView:WRPanel(reader:self))
            w.center()
            w.setFrameAutosaveName("JianxiangReading")
            window = w
        }
        NSApp.activate(ignoringOtherApps:true)
        window?.makeKeyAndOrderFront(nil)
    }
    private func publish(_ value: WRLibrary) throws {
        guard let disk else { throw WRFailure.storage }
        try disk.save(value)
        library = value
        stats = value.stats
        issue = value.error
        NotificationCenter.default.post(name:Notification.Name("JXTimelineRefresh"),object:nil)
    }
    private func update(_ change: (inout WRLibrary) throws -> Void) {
        guard available, !running else { return }
        var next = library
        do {
            try change(&next)
            try publish(next)
        } catch { issue = (error as? WRFailure ?? .storage).message }
    }
    func automatic(_ value: Bool) {
        update { $0.automatic = value }
        if value { tick() }
    }
    func bulk(_ value: Bool) {
        update { $0.bulk = value }
        if value && library.bulk { sync() }
    }
    func untrack(_ id: String) { update { $0.books[id]?.tracked = false } }
    func stop() {
        guard running else { return }
        progress = "Stopping…"
        run?.cancel()
    }
    func disconnect(remove: Bool) {
        update { next in
            if next.connected { try access.remove() }
            next.interrupted = false
            if remove { next = WRLibrary() }
            else {
                next.connected = false
                next.needsKeychainApproval = nil
                next.bulk = false
                next.error = ""
                next.automatic = false
            }
        }
        if !library.connected {
            configuring = false
            progress = ""
            query = ""
            selected = nil
            filter = 0
        }
    }
    func sync(token: String? = nil, auto: Bool? = nil, only: String? = nil,
              refresh: Bool = false, background: Bool = false) {
        guard available, !running, library.connected || token != nil else { return }
        // Background work may only consume a previously authorized credential.
        if background && (!library.canAutoSync || token != nil || auto != nil || only != nil || refresh) { return }
        let key = token?.trimmingCharacters(in:.whitespacesAndNewlines)
        if let key, key.isEmpty || key.count > 4096 || !key.utf8.allSatisfy({ $0 >= 33 && $0 <= 126 }) {
            issue = "Paste the entire API key, without spaces or a URL."
            return
        }
        running = true
        let old = stats
        let auth = access
        var initial = library
        if let auto { initial.automatic = auto }
        if only == nil { initial.repairedInitialSync = true }
        progress = "Connecting to WeRead…"
        issue = ""
        run = Task {
            defer { running = false; run = nil }
            // Keep network calls, parsing, and credential lookup off the main thread.
            let work = Task.detached(priority:.utility) { [self,initial] in
                var accepted = false
                var engine: WRSync?
                do {
                    let gateway = try auth.client(key,!background)
                    let worker = WRSync(gateway,initial,report:{ message in
                        Task { @MainActor in if self.running { self.progress = message } }
                    },checkpoint:{ snapshot in
                        try await MainActor.run {
                            try Task.checkCancellation()
                            try self.publish(snapshot)
                        }
                    })
                    engine = worker
                    try await worker.authenticate()
                    try Task.checkCancellation()
                    if let key { try auth.save(key) }
                    if worker.library.needsKeychainApproval == true {
                        worker.library.needsKeychainApproval = nil
                        worker.library.error = ""
                    }
                    if key != nil || only == nil {
                        worker.library.connected = true
                        worker.library.error = ""
                        worker.library.interrupted = true
                        let verified = worker.library
                        try await MainActor.run {
                            try self.publish(verified)
                            if key != nil { self.configuring = false }
                        }
                    }
                    accepted = true
                    try await worker.run(only:only,refresh:refresh)
                    try Task.checkCancellation()
                    var result = worker.library
                    if only == nil { result.lastCheck = Int(Date().timeIntervalSince1970) }
                    // A one-book refresh must not clear an unresolved history or catalog failure.
                    if only == nil { result.error = "" }
                    return (result as WRLibrary?, nil as WRFailure?, false)
                } catch {
                    let problem = error as? WRFailure ?? .network
                    return (accepted ? engine?.library : nil, problem as WRFailure?, Task.isCancelled)
                }
            }
            let (outcome,failure,stopped) = await withTaskCancellationHandler {
                await work.value
            } onCancel: { work.cancel() }
            var result = outcome ?? library
            result.interrupted = false
            if only == nil { result.repairedInitialSync = true }
            if stopped || Task.isCancelled {
                result.automatic = false
                progress = "Paused. Everything synced so far is on this Mac."
                result.error = ""
            } else if let failure {
                progress = ""
                result.error = failure == .auth && key != nil ? "WeRead rejected the key. Get a new one and paste the entire key." : failure.message
                if failure == .secret && key == nil {
                    result.needsKeychainApproval = true
                    result.error = "Keychain needs permission. Click Sync now. Choose Always Allow to remember access."
                }
                if only == nil && key == nil {
                    result.lastCheck = now
                    if failure == .auth || failure == .account { result.automatic = false }
                }
                retryAt = now + 3600
            } else {
                let s = result.stats
                let delta = (s.books - old.books,s.lines - old.lines,s.thoughts - old.thoughts)
                progress = delta == (0,0,0) ? "Up to date" :
                    "Added \(delta.0) books, \(delta.1) highlights and \(delta.2) thoughts"
                retryAt = 0
            }
            do { try publish(result) } catch { issue = WRFailure.storage.message }
        }
    }
    func chooseExport() {
        guard available, !running else { return }
        let panel = NSOpenPanel()
        panel.title = "Import your WeRead notes"
        panel.message = "Choose your own weread-cli JSON or JSONL export. Matching IDs update existing notes. Other notes stay intact."
        panel.prompt = "Import notes"
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK else { return }
        let urls = panel.urls
        let initial = library
        progress = "Importing notes…"
        running = true
        run = Task {
            defer { running = false; run = nil }
            let job = Task.detached(priority:.utility) {
                var result = initial
                for url in urls {
                    try Task.checkCancellation()
                    guard let size = try url.resourceValues(forKeys:[.fileSizeKey]).fileSize,
                          size <= 128 * 1024 * 1024 else { throw WRFailure.file }
                    result = try result.importing(Data(contentsOf:url))
                }
                return result
            }
            do {
                let result = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
                try Task.checkCancellation()
                let before = stats
                try publish(result)
                configuring = false
                progress = "Imported \(stats.lines - before.lines) highlights and \(stats.thoughts - before.thoughts) thoughts"
            } catch {
                progress = ""
                issue = Task.isCancelled ? "Import cancelled." : (error as? WRFailure ?? .file).message
            }
        }
    }
    #if WR_ACCEPTANCE
    func simulate(_ test: WRAccess, at location: WRDisk) throws {
        access = test
        disk = location
        library = try location.load()
        issue = library.error
        loaded = true
        stats = library.stats
    }
    func preview(_ value: WRLibrary) {
        library = value
        issue = value.error
        stats = value.stats
        loaded = true
        disk = WRDisk(root:FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    }
    #endif
}
