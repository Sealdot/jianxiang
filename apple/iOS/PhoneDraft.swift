import Foundation

/// One unpublished quick capture per library. Only opaque part IDs are used as file names.
/// The drafts directory is hidden from the sync queue and independent of temporary imports.
struct PhoneDraft: Codable, Equatable {
    var id = ShareImport.newPartID()
    var textID = ShareImport.newPartID()
    var linkID = ShareImport.newPartID()
    var text = ""
    var link = ""
    // Persist inferred links with their IDs. Nil keeps 3.2 payloads byte-for-byte
    // reproducible when reconciling a crash between commit and draft cleanup.
    struct WebLink: Codable, Equatable, Sendable {
        let id: String
        let address: String
    }
    var webLinks: [WebLink]?
    var parts: [ItemPart] = []
    var unfinishedImport = false

    var hasContent: Bool { !text.isEmpty || !link.isEmpty || !parts.isEmpty || unfinishedImport }
    var canCommit: Bool {
        !unfinishedImport && (!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !parts.isEmpty)
    }
    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    static func addresses(in text: String) -> [String] {
        guard text.utf8.count <= 200000, text.range(of: "http", options: .caseInsensitive) != nil else { return [] }
        var found = [String](), seen = Set<String>()
        detector?.enumerateMatches(in: text, range: NSRange(text.startIndex..., in: text)) { result, _, stop in
            guard let result, let range = Range(result.range, in: text) else { return }
            let original = String(text[range])
            guard let url = ShareImport.bareLink(original), url.host?.isEmpty == false else { return }
            if seen.insert(url.absoluteString).inserted { found.append(url.absoluteString) }
            if found.count == 40 { stop.pointee = true }
        }
        return found
    }

    mutating func edit(_ value: String) {
        text = value
        let prior = webLinks ?? []
        webLinks = Self.addresses(in: value).map { address in
            prior.first(where: { $0.address == address }) ?? WebLink(id: ShareImport.newPartID(), address: address)
        }
    }

    static func directory(_ store: LocalStore) -> URL {
        store.root.appendingPathComponent(".iphone-quick-draft", isDirectory: true)
    }
    static func index(_ store: LocalStore) -> URL {
        directory(store).appendingPathComponent("draft.json")
    }

    private func validate() throws {
        let ids = [id, textID, linkID] + parts.map(\.id) + (webLinks ?? []).map(\.id)
        guard ids.allSatisfy({ UUID(uuidString: $0) != nil }),
              Set(ids).count == ids.count, parts.count <= 40,
              parts.allSatisfy({ ["image","file","pdf"].contains($0.kind) }) else {
            throw LocalFailure("The draft is incomplete. The original file was kept.")
        }
    }

    func persist(in store: LocalStore) throws {
        try validate()
        guard hasContent else { try Self.clear(in: store); return }
        let folder = Self.directory(store)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: Self.index(store), options: .atomic)
    }

    static func read(from store: LocalStore) throws -> PhoneDraft? {
        let index = index(store)
        guard FileManager.default.fileExists(atPath: index.path) else { return nil }
        let draft = try JSONDecoder().decode(PhoneDraft.self, from: Data(contentsOf: index))
        try draft.validate()
        // A crash after the atomic commit but before removing the draft must not duplicate it.
        let committed = store.root.appendingPathComponent(draft.id).appendingPathComponent("record.json")
        if FileManager.default.fileExists(atPath: committed.path) {
            let record = try JSONDecoder().decode(LocalRecord.self, from: Data(contentsOf: committed))
            let operation = try store.itemCommit(record)
            try store.verifyItem(record, commit: operation)
            let expected = try draft.payload(in: store)
            guard record.id == draft.id, record.isQuickCapture,
                  operation.manifest.count == expected.count else {
                throw LocalFailure("The draft and the saved note differ. Both were kept.")
            }
            for (draftPart, saved) in zip(expected, operation.manifest) {
                var part = draftPart.part
                if let file = draftPart.file { part.digest = try store.checksum(file) }
                guard part == saved else { throw LocalFailure("The draft and the saved note differ. Both were kept.") }
            }
            try clear(in: store)
            return nil
        }
        return draft
    }

    static func clear(in store: LocalStore) throws {
        let fm = FileManager.default, folder = directory(store)
        guard fm.fileExists(atPath: folder.path) else { return }
        // Detach atomically. A failed deletion can then be retried by the staging sweeper.
        let removed = store.root.appendingPathComponent(".staging-discard-" + UUID().uuidString)
        try fm.moveItem(at: folder, to: removed)
        try? fm.removeItem(at: removed)
    }

    func payload(in store: LocalStore) throws -> [ItemPartDraft] {
        try validate()
        guard canCommit else { throw LocalFailure("Finish importing the attachments or remove incomplete imports.") }
        var result: [ItemPartDraft] = []
        let detected = webLinks ?? []
        // A bare URL needs just one link part. Preserve mixed text, punctuation,
        // whitespace and non-normalized URL spellings verbatim as well.
        let onlyLink = detected.count == 1 && detected[0].address.utf8.elementsEqual(text.utf8)
        if !onlyLink && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            result.append(.init(part: ItemPart(id: textID, kind: "text", position: 0, text: text), file:nil))
        }
        let address = link.trimmingCharacters(in: .whitespacesAndNewlines)
        if !address.isEmpty {
            guard let url = ShareImport.bareLink(address) else { throw LocalFailure("Start links with http:// or https://.") }
            result.append(.init(part: ItemPart(id: linkID, kind: "link", position: result.count, url: url.absoluteString), file:nil))
        }
        // Derived metadata must not crowd an original attachment out of the item.
        for found in detected where result.count + parts.count < 40 && found.address != address {
            guard ShareImport.bareLink(found.address) != nil else { continue }
            result.append(.init(part: ItemPart(id: found.id, kind: "link", position: result.count,
                                               url: found.address), file: nil))
        }
        guard result.count + parts.count <= 40 else { throw LocalFailure("Save no more than 40 items at a time.") }
        if onlyLink && !result.contains(where: { $0.part.url == detected.first?.address }) {
            throw LocalFailure("Save up to 40 links and attachments at a time.")
        }
        for var part in parts {
            let file = Self.directory(store).appendingPathComponent(part.id)
            guard FileManager.default.isReadableFile(atPath: file.path) else {
                throw LocalFailure("Could not read “" + (part.filename ?? "attachment") + "”. Remove it and add it again.")
            }
            part.position = result.count
            result.append(.init(part:part, file:file))
        }
        return result
    }

    func commit(to store: LocalStore) throws -> LocalRecord {
        try ShareImport.save(payload(in: store), note:"", recordID:id, source:LocalRecord.quickSource, store:store)
    }
}
