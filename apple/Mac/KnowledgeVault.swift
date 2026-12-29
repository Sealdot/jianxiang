import Foundation
import AppKit
import Security
import Darwin

extension Notification.Name {
    static let JXChooseKnowledgeVault = Notification.Name("JXChooseKnowledgeVault")
    static let JXArchiveLocalRecords = Notification.Name("JXArchiveLocalRecords")
    static let JXRunKnowledgeArchives = Notification.Name("JXRunKnowledgeArchives")
}

private struct VaultScope: Codable, Equatable {
    let target: String
    let vault: String
    let revision: Int
    let libraryId: String
    let serverInstanceId: String
    let device: String
}

private struct VaultBinding: Codable {
    let vault: String
    let name: String
    let bookmark: Data
    let scoped: Bool
    let localLibrary: String
    let volume: UInt64
    let inode: UInt64
    var remote: VaultScope?
}

private struct VaultTask: Decodable {
    struct Attachment: Decodable { let digest: String; let path: String; let filename: String; let size: Int? }
    struct Ref: Decodable { let id: String; let kind: String; let version: Int }
    let id: String
    let note_name: String
    let markdown: String
    let attachments: [Attachment]
    let record: Ref
    let scope: VaultScope

    enum CodingKeys: String, CodingKey { case id, note_name, markdown, attachments, record }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        note_name = try c.decode(String.self, forKey: .note_name)
        markdown = try c.decode(String.self, forKey: .markdown)
        attachments = try c.decode([Attachment].self, forKey: .attachments)
        record = try c.decode(Ref.self, forKey: .record)
        scope = try VaultScope(from: decoder)
    }
}

private struct VaultServerError: Decodable { let detail: String? }
private struct VaultServerStatus: Decodable { let status: String }
private struct VaultClaim: Decodable { let claimed: Bool }

/// Invoked on the file writer's background queue immediately before its exclusive rename.
private final class VaultPublishAuthorization: @unchecked Sendable {
    private let completed = DispatchSemaphore(value: 0)
    private var approved = false

    func check(_ request: URLRequest, using session: URLSession, expected: VaultScope) throws {
        let task = session.dataTask(with: request) { data, response, error in
            defer { self.completed.signal() }
            guard error == nil, (response as? HTTPURLResponse)?.statusCode == 200, let data,
                  (try? JSONDecoder().decode(VaultClaim.self, from: data))?.claimed == true,
                  (try? JSONDecoder().decode(VaultScope.self, from: data)) == expected else { return }
            self.approved = true
        }
        task.resume()
        guard completed.wait(timeout: .now() + request.timeoutInterval + 1) == .success else {
            task.cancel()
            throw LocalFailure(jxText("Device approval is missing. The archive request is still pending."))
        }
        guard approved else { throw LocalFailure(jxText("Device or vault access expired. Archiving stopped.")) }
    }
}

@MainActor
final class KnowledgeVault {
    static let shared = KnowledgeVault()
    private let fm = FileManager.default
    private let session = PairedEndpoint.session
    private var observers: [NSObjectProtocol] = []
    private var busy = false

    private var directory: URL {
        get throws {
            #if DEBUG
            if let root = ProcessInfo.processInfo.environment["JX_ACCEPT_CONTAINER"] {
                return URL(fileURLWithPath: root).appendingPathComponent("Vaults", isDirectory: true)
            }
            #endif
            return try LocalStore.applicationContainer().appendingPathComponent("Vaults", isDirectory: true)
        }
    }

    private init() {}

    func start() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: .JXChooseKnowledgeVault, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.onGesture { try await self?.chooseVault() } }
        })
        observers.append(center.addObserver(forName: .JXArchiveLocalRecords, object: nil, queue: .main) { [weak self] notification in
            let ids = notification.userInfo?["ids"] as? [String] ?? []
            guard !ids.isEmpty else { return }
            Task { @MainActor in self?.onGesture { try await self?.archiveLocal(ids) } }
        })
        observers.append(center.addObserver(forName: .JXRunKnowledgeArchives, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.onGesture { try await self?.runTasks() } }
        })
    }

    func stop() {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
    }

    private func onGesture(_ action: @escaping () async throws -> Void) {
        guard !busy else { return }
        busy = true
        Task { @MainActor in
            defer { busy = false }
            do { try await action() }
            catch { message(jxText("Archive incomplete"), error.localizedDescription) }
        }
    }

    private func message(_ title: String, _ text: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.addButton(withTitle: jxText("OK"))
        alert.runModal()
    }

    private func bindings() throws -> [VaultBinding] {
        let file = try directory.appendingPathComponent("bindings-v1.json")
        do { return try JSONDecoder().decode([VaultBinding].self, from: Data(contentsOf: file)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [] }
    }

    private func save(_ binding: VaultBinding) throws {
        var entries = try bindings()
        entries.removeAll { $0.vault == binding.vault }
        entries.append(binding)
        let folder = try directory
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let url = folder.appendingPathComponent("bindings-v1.json")
        try JSONEncoder().encode(entries).write(to: url, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func localScope(_ store: LocalStore, _ connection: Connection) -> String {
        let parts = [store.root.standardizedFileURL.path,
                     connection.identity?.libraryId ?? "local", connection.identity?.serverInstanceId ?? "local"]
        return KnowledgeVaultWriter.hash(Data(parts.joined(separator: "\u{0}").utf8))
    }

    private func location(_ url: URL) throws -> (UInt64, UInt64) {
        var st = stat()
        guard lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else {
            throw LocalFailure(jxText("Choose the vault folder itself."))
        }
        return (UInt64(UInt32(bitPattern: st.st_dev)), UInt64(st.st_ino))
    }

    private func access(_ binding: VaultBinding) throws -> (URL, Bool) {
        var stale = false
        let options: URL.BookmarkResolutionOptions = binding.scoped ? [.withSecurityScope, .withoutUI] : [.withoutUI]
        let url = try URL(resolvingBookmarkData: binding.bookmark, options: options, relativeTo: nil, bookmarkDataIsStale: &stale)
        let started = binding.scoped && url.startAccessingSecurityScopedResource()
        do {
            guard !binding.scoped || started else { throw LocalFailure(jxText("Folder access expired. Choose the vault again.")) }
            guard !stale, try location(url) == (binding.volume, binding.inode) else {
                throw LocalFailure(jxText("Folder access changed. Choose the vault again."))
            }
            return (url, started)
        } catch {
            if started { url.stopAccessingSecurityScopedResource() }
            throw error
        }
    }

    private func chooseVault() async throws {
        let connection = Connection.current
        let local = localScope(try LocalStore.open(), connection)
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = jxText("Allow access")
        panel.message = jxText("Choose an Obsidian vault. Once you confirm, Jianxiang saves your Markdown note and the selected files in a folder named Jianxiang Archive.")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let (volume, inode) = try location(url)
        let existing = try bindings().first { $0.volume == volume && $0.inode == inode && $0.localLibrary == local }
        let bookmark: Data, scoped: Bool
        do {
            bookmark = try url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
            scoped = true
        } catch {
            // Non-sandboxed signed or ad hoc builds use a regular bookmark, still confined to the
            // exact directory selected above. A sandboxed build must have the scoped entitlement.
            let task = SecTaskCreateFromSelf(nil)
            let sandboxed = task.flatMap { SecTaskCopyValueForEntitlement($0, "com.apple.security.app-sandbox" as CFString, nil) } as? Bool
            guard sandboxed != true else { throw error }
            bookmark = try url.bookmarkData(options: [.minimalBookmark], includingResourceValuesForKeys: nil, relativeTo: nil)
            scoped = false
        }
        var binding = VaultBinding(vault: existing?.vault ?? UUID().uuidString.lowercased(), name: url.lastPathComponent,
                                   bookmark: bookmark, scoped: scoped, localLibrary: local, volume: volume, inode: inode,
                                   remote: existing?.remote)
        try requireCurrent(connection)
        try save(binding)
        guard let identity = connection.identity, !connection.key.isEmpty else {
            message(jxText("Local vault connected"), binding.name)
            return
        }
        let body: [String: Any] = ["vault": binding.vault, "name": binding.name, "subdir": ""]
        do {
            let data = try await api("api/knowledge/targets/obsidian", connection: connection, method: "POST", body: body)
            let scope = try JSONDecoder().decode(VaultScope.self, from: data)
            let state = try JSONDecoder().decode(VaultServerStatus.self, from: data)
            guard state.status == "active" else { throw LocalFailure(jxText("The server revoked this destination. Reconnect it in Settings.")) }
            guard scope.vault == binding.vault, scope.libraryId == identity.libraryId,
                  scope.serverInstanceId == identity.serverInstanceId, !scope.device.isEmpty else {
                throw LocalFailure(jxText("The archive destination belongs to a different device or library."))
            }
            try requireCurrent(connection)
            binding.remote = scope
            try save(binding)
            message(jxText("Archive destination connected"), binding.name + jxText(" · This Mac, web and iPhone"))
        } catch {
            message(jxText("Local vault connected"), jxText("The web and iPhone apps cannot access this destination yet. Reconnect and choose the same folder again.\n") + error.localizedDescription)
        }
    }

    private func requireCurrent(_ connection: Connection) throws {
        guard Connection.current.revision == connection.revision else { throw LocalFailure(jxText("The active library or device authorization changed.")) }
    }

    private func request(_ path: String, connection: Connection, method: String = "GET", body: [String: Any]? = nil) throws -> URLRequest {
        guard let identity = connection.identity, !connection.key.isEmpty else { throw LocalFailure(jxText("Connect to a library to review its pending requests.")) }
        try requireCurrent(connection)
        var req = URLRequest(url: try connection.endpoint().appendingPathComponent(path), timeoutInterval: 30)
        req.httpMethod = method
        req.setValue("Bearer " + connection.key, forHTTPHeaderField: "Authorization")
        req.setValue(identity.libraryId, forHTTPHeaderField: "X-JX-Library")
        req.setValue(identity.serverInstanceId, forHTTPHeaderField: "X-JX-Instance")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        return req
    }

    private func api(_ path: String, connection: Connection, method: String = "GET", body: [String: Any]? = nil) async throws -> Data {
        let req = try request(path, connection: connection, method: method, body: body)
        let (data, response) = try await session.data(for: req)
        try requireCurrent(connection)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            let detail = (try? JSONDecoder().decode(VaultServerError.self, from: data))?.detail ?? jxText("Server returned %1$@.", code)
            throw LocalFailure(detail)
        }
        return data
    }

    private func object<T: Encodable>(_ value: T) throws -> [String: Any] {
        guard let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any] else {
            throw LocalFailure(jxText("Invalid archive receipt."))
        }
        return json
    }

    private func select(_ entries: [(text: String, selected: Bool)], targets: [VaultBinding] = [],
                        title: String, detail: String) -> (Set<Int>, VaultBinding?)? {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle: jxText("Archive"))
        alert.addButton(withTitle: jxText("Cancel"))
        let width: CGFloat = 490
        let height = CGFloat(max(entries.count, 1)) * 26 + 8
        let list = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        var buttons: [NSButton] = []
        for (index, entry) in entries.enumerated() {
            let button = NSButton(checkboxWithTitle: entry.text, target: nil, action: nil)
            button.toolTip = entry.text
            button.state = entry.selected ? .on : .off
            button.frame = NSRect(x: 3, y: height - CGFloat(index + 1) * 26, width: width - 22, height: 24)
            button.setAccessibilityLabel(entry.text)
            list.addSubview(button)
            buttons.append(button)
        }
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: width, height: min(height, 300)))
        scroll.hasVerticalScroller = height > 300
        scroll.documentView = list
        list.scroll(NSPoint(x: 0, y: height))
        let accessory = NSView(frame: NSRect(x: 0, y: 0, width: width, height: scroll.frame.height + (targets.isEmpty ? 0 : 40)))
        accessory.addSubview(scroll)
        var picker: NSPopUpButton?
        if !targets.isEmpty {
            let p = NSPopUpButton(frame: NSRect(x: 0, y: scroll.frame.height + 5, width: width, height: 30), pullsDown: false)
            p.setAccessibilityLabel(jxText("Destination vault"))
            for b in targets { p.addItem(withTitle: b.name + " · " + b.vault.prefix(8)) }
            if targets.count > 1 {
                p.insertItem(withTitle: jxText("Choose a vault"), at: 0)
                p.item(at: 0)?.isEnabled = false
                p.selectItem(at: 0)
            }
            accessory.addSubview(p)
            picker = p
        }
        alert.accessoryView = accessory
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        var binding: VaultBinding?
        if let picker {
            let index = picker.indexOfSelectedItem - (targets.count > 1 ? 1 : 0)
            guard targets.indices.contains(index) else { message(jxText("Nothing archived"), jxText("Choose a destination vault.")); return nil }
            binding = targets[index]
        }
        return (Set(buttons.indices.filter { buttons[$0].state == .on }), binding)
    }

    private struct PairedPreview: Decodable {
        struct Row: Decodable {
            struct Word: Decodable { let text: String }
            struct Attachment: Decodable { let digest: String; let filename: String? }
            let words: [Word]
            let links: [String]
            let attachments: [Attachment]
            let clue: String
            let source: String
        }
        let records: [Row]
        let previewHash: String
    }

    private struct PairedJob: Decodable {
        struct Operation: Decodable { let id: String; let target: String; let status: String; let remote_ref: String? }
        let operations: [Operation]
    }

    private func routeFolder(_ binding: VaultBinding, store: LocalStore) throws -> URL {
        let physical = [String(binding.volume), String(binding.inode), store.root.standardizedFileURL.path].joined(separator: "\u{0}")
        return try directory.appendingPathComponent("Routes").appendingPathComponent(KnowledgeVaultWriter.hash(Data(physical.utf8)))
    }

    // Returns nil if the selected record is still local-only. Existing paired archives always
    // retain their server ledger and a cloud action never quietly becomes an offline duplicate.
    private func pairedArchive(_ source: VaultRecordSelection, selected: Set<String>, binding: VaultBinding,
                               store: LocalStore, connection: Connection) async throws -> String? {
        let route = try routeFolder(binding, store: store)
        let prior = try KnowledgeVaultRoute.existing(root: route, record: source.record.id)
        if prior == .local { return nil }
        guard let scope = binding.remote, !connection.key.isEmpty, let identity = connection.identity,
              identity.libraryId == scope.libraryId, identity.serverInstanceId == scope.serverInstanceId else {
            if prior == .paired { throw LocalFailure(jxText("Reconnect to your paired library to verify this archive.")) }
            return nil
        }
        let record = source.record
        let kind = record.kind == "item" ? "items" : record.kind == "thought" ? "thoughts" : "captures"
        let key = kind + ":" + record.id
        let selectedParts = source.parts.filter { selected.contains($0.id) }
        // Unified item parts retain the same stable ID on the server. Legacy records use the
        // named source fields. Supplemental OCR/notes are selected only by explicit checkboxes.
        let legacy = ["words": "text:0", "link": "link:0", "original": "att:0", "ocr": "ocr:0", "clue": "clue:0"]
        let ids = selectedParts.map { legacy[$0.id] ?? $0.id }
        var body: [String: Any] = ["records": [["kind": kind, "id": record.id]], "targets": [scope.target],
                                   "selection": [key: ids]]
        let preview: PairedPreview
        do {
            preview = try JSONDecoder().decode(PairedPreview.self, from:
                await api("api/knowledge/preview", connection: connection, method: "POST", body: body))
        } catch let error as URLError where prior == nil && [.notConnectedToInternet, .cannotConnectToHost, .cannotFindHost].contains(error.code) {
            return nil
        }
        guard let row = preview.records.first else {
            if prior == .paired { throw LocalFailure(jxText("The library could not find this archive. Check your connection.")) }
            return nil
        }
        var words: [String] = [], links: [String] = [], files: [String] = [], clue = ""
        for part in selectedParts {
            switch part.content {
            case .words(let value):
                if part.id == "clue" { clue = value } else { words.append(value) }
            case .link(let value): links.append(value)
            case .file(let url, let expected):
                let actual = try KnowledgeVaultWriter.hashFile(url)
                if let expected, expected != actual { throw LocalFailure(jxText("The local file has changed since you saved it.")) }
                files.append(actual + "|" + part.label)
            }
        }
        guard row.source == record.source, row.words.map(\.text).sorted() == words.sorted(),
              row.links.sorted() == links.sorted(), row.clue == clue,
              row.attachments.map({ $0.digest + "|" + ($0.filename ?? jxText("Original")) }).sorted() == files.sorted() else {
            throw LocalFailure(jxText("The synced version differs from this selection. Preview the record again before archiving."))
        }
        try KnowledgeVaultRoute.reserve(.paired, root: route, record: record.id)
        body["previewHash"] = preview.previewHash
        let job = try JSONDecoder().decode(PairedJob.self, from:
            await api("api/knowledge/archive", connection: connection, method: "POST", body: body))
        guard let op = job.operations.first(where: { $0.target == scope.target }) else { throw LocalFailure(jxText("Could not find the archive request for this destination.")) }
        if op.status == "succeeded", let location = op.remote_ref { return jxText("Already archived · ") + location }
        guard ["pending", "running"].contains(op.status) else {
            throw LocalFailure(jxText("This archive needs review. Open the destination receipt on the web or iPhone."))
        }
        let tasks = try JSONDecoder().decode([VaultTask].self, from: await api("api/knowledge/tasks", connection: connection))
        guard let task = tasks.first(where: { $0.id == op.id && $0.scope == scope }) else {
            throw LocalFailure(jxText("The server accepted the request. Continue in Pending archives."))
        }
        return jxText("Verified · ") + (try await execute(task, binding: binding, connection: connection))
    }

    private func archiveLocal(_ ids: [String]) async throws {
        guard !ids.isEmpty else { return }
        let connection = Connection.current
        let store = try LocalStore.open()
        let local = localScope(store, connection)
        let available = try bindings().filter { $0.localLibrary == local }
        guard !available.isEmpty else { throw LocalFailure(jxText("Choose a vault that this library can access.")) }
        var seen = Set<String>()
        let records = try ids.filter { seen.insert($0).inserted }.map { try VaultRecordSelection(id: $0, store: store) }
        let entries = records.enumerated().flatMap { index, record in
            record.parts.map { (row: index, part: $0) }
        }
        guard !entries.isEmpty else { throw LocalFailure(jxText("The selected records contain nothing to archive.")) }
        let labels = entries.map { entry in
            (text: "\(entry.row + 1) · \(entry.part.preview)", selected: entry.part.initiallySelected)
        }
        let detail = jxText("The archive keeps your selection, record ID, capture time and source. Synced records also include library tags. Changes to the selection or files create a new version.")
        guard let (indices, choice) = select(labels, targets: available, title: jxText("Choose what to archive"), detail: detail),
              let binding = choice else { return }
        guard !indices.isEmpty else { message(jxText("Nothing archived"), jxText("No content selected.")); return }
        try requireCurrent(connection)
        let (root, scoped) = try access(binding)
        defer { if scoped { root.stopAccessingSecurityScopedResource() } }
        let journal = try directory.appendingPathComponent("Receipts").appendingPathComponent(binding.vault)
        var results: [String] = []
        for (i, source) in records.enumerated() {
            let ids = Set(indices.compactMap { entries[$0].row == i ? entries[$0].part.id : nil })
            guard !ids.isEmpty else { continue }
            do {
                if let outcome = try await pairedArchive(source, selected: ids, binding: binding, store: store, connection: connection) {
                    results.append(outcome)
                    continue
                }
                let route = try routeFolder(binding, store: store)
                let proof = try await Task.detached(priority: .utility) {
                    let package = try source.package(ids: ids, vault: binding.vault, library: local)
                    try KnowledgeVaultRoute.reserve(.local, root: route, record: source.record.id)
                    return try KnowledgeVaultWriter.publish(root: root, journalDirectory: journal, operation: package.operation,
                        noteName: package.noteName, markdown: package.markdown, originals: package.files) {
                        guard Connection.current.revision == connection.revision else { throw LocalFailure(jxText("The active library changed during archiving.")) }
                    }
                }.value
                results.append(jxText("Verified · ") + proof.note.path)
            } catch {
                results.append(jxText("Incomplete · %1$@ · ", source.record.id) + error.localizedDescription)
            }
        }
        message(binding.name, results.joined(separator: "\n"))
    }

    private func runTasks() async throws {
        let connection = Connection.current
        let local = localScope(try LocalStore.open(), connection)
        let tasks = try JSONDecoder().decode([VaultTask].self, from: await api("api/knowledge/tasks", connection: connection))
        guard !tasks.isEmpty else { message(jxText("Pending archives"), jxText("This device has no pending archives.")); return }
        let targets = try bindings().filter { $0.localLibrary == local }
        let matched = tasks.compactMap { task -> (VaultTask, VaultBinding)? in
            guard let b = targets.first(where: { $0.remote == task.scope && $0.vault == task.scope.vault }) else { return nil }
            return (task, b)
        }
        guard !matched.isEmpty else { throw LocalFailure(jxText("The library needs access to the destination. Choose its vault again.")) }
        let entries = matched.map { (text: jxText("%1$@ · %2$@ · %3$@ files", $0.1.name, $0.0.note_name, $0.0.attachments.count), selected: true) }
        guard let (indices, _) = select(entries, title: jxText("Run approved archives"), detail: jxText("You approved these items individually on the web or iPhone. Each request writes only to the vault shown.")) else { return }
        var results: [String] = []
        for index in indices.sorted() {
            let (task, binding) = matched[index]
            do {
                let path = try await execute(task, binding: binding, connection: connection)
                results.append(jxText("Verified · %1$@/%2$@", binding.name, path))
            } catch {
                results.append(jxText("Incomplete · %1$@/%2$@ · ", binding.name, task.note_name) + error.localizedDescription)
            }
        }
        if tasks.count > matched.count { results.append(jxText("Vault access must be renewed for %1$@ other requests.", tasks.count - matched.count)) }
        message(jxText("Archive results"), results.isEmpty ? jxText("No requests selected.") : results.joined(separator: "\n"))
    }

    private func execute(_ task: VaultTask, binding: VaultBinding, connection: Connection) async throws -> String {
        guard let identity = connection.identity, identity.libraryId == task.scope.libraryId,
              identity.serverInstanceId == task.scope.serverInstanceId, binding.remote == task.scope,
              binding.vault == task.scope.vault, UUID(uuidString: task.id)?.uuidString.lowercased() == task.id else {
            throw LocalFailure(jxText("This request does not match the current library, device or vault authorization."))
        }
        let store = try LocalStore.open()
        let archiveRoute = try routeFolder(binding, store: store)
        let scope = try object(task.scope)
        let route = "api/knowledge/tasks/" + task.id
        func claim() async throws {
            let data = try await api(route + "/claim", connection: connection, method: "POST", body: scope)
            guard try JSONDecoder().decode(VaultClaim.self, from: data).claimed,
                  try JSONDecoder().decode(VaultScope.self, from: data) == task.scope else {
                throw LocalFailure(jxText("The request or destination changed. Reload the archive receipt."))
            }
        }
        try await claim()
        let (root, scoped) = try access(binding)
        defer { if scoped { root.stopAccessingSecurityScopedResource() } }
        let temp = fm.temporaryDirectory.appendingPathComponent("jx-vault-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: temp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: temp) }
        var published = false
        do {
            var pieces: [VaultOriginal] = []
            for file in task.attachments {
                guard file.digest.utf8.count == 64, file.digest.allSatisfy({ "0123456789abcdef".contains($0) }) else {
                    throw LocalFailure(jxText("Invalid file checksum."))
                }
                let req = try request(route + "/files/" + file.digest, connection: connection)
                let (download, response) = try await session.download(for: req)
                defer { try? fm.removeItem(at: download) }
                guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw LocalFailure(jxText("Could not retrieve the selected file.")) }
                try requireCurrent(connection)
                let local = temp.appendingPathComponent(UUID().uuidString)
                try fm.moveItem(at: download, to: local)
                let prefix = KnowledgeVaultWriter.folder + "/" + task.id + "/"
                guard file.path.hasPrefix(prefix + "attachments/") else { throw LocalFailure(jxText("The archive path does not match this request.")) }
                let relative = String(file.path.dropFirst(prefix.count))
                pieces.append(.init(path: relative, digest: file.digest, size: file.size, source: local))
            }
            try await claim()
            let journal = try directory.appendingPathComponent("Receipts").appendingPathComponent(binding.vault)
            let originals = pieces
            let authorization = try request(route + "/claim", connection: connection, method: "POST", body: scope)
            let transport = session
            try KnowledgeVaultRoute.reserve(.paired, root: archiveRoute, record: task.record.id)
            let proof = try await Task.detached(priority: .utility) {
                try KnowledgeVaultWriter.publish(root: root, journalDirectory: journal, operation: task.id,
                                                  noteName: task.note_name, markdown: task.markdown, originals: originals) {
                    guard Connection.current.revision == connection.revision else { throw LocalFailure(jxText("The library changed during archiving.")) }
                    try VaultPublishAuthorization().check(authorization, using: transport, expected: task.scope)
                    guard Connection.current.revision == connection.revision else { throw LocalFailure(jxText("The library changed during archiving.")) }
                }
            }.value
            published = true
            let body = try scope.merging(object(proof)) { current, _ in current }
            let data = try await api(route + "/receipt", connection: connection, method: "POST", body: body)
            guard try JSONDecoder().decode(VaultServerStatus.self, from: data).status == "succeeded" else {
                throw LocalFailure(jxText("Files written. Waiting for the server to verify all content."))
            }
            return proof.note.path
        } catch {
            // A lost receipt leaves the claim recoverable. Publishing the same operation re-reads
            // the existing bundle, even after the process exits before the service acknowledges it.
            if !published {
                var reason = scope
                reason["reason"] = String(error.localizedDescription.prefix(250))
                _ = try? await api(route + "/reject", connection: connection, method: "POST", body: reason)
            }
            throw error
        }
    }
}
