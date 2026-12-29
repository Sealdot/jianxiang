import Foundation
import Darwin

struct NativeRemoteHit: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    let evidence: String
    let partID: String?
    let capturedAt: String
    var kind = "items"
    var version: Int? = nil
    var materialID: String? = nil
    var originalPath: String? = nil
    var manifestHash: String? = nil
    var contentVersion: Int? = nil
    var timelineKind: String? = nil
    var matchedDigest: String? {
        guard let path = originalPath, path.hasPrefix("/api/files/") else { return nil }
        let digest = String(path.dropFirst("/api/files/".count))
        return NativeLibrary.validDigest(digest) ? digest : nil
    }
}

struct NativeLegacyRecord: Codable, Identifiable, Sendable {
    let id: String
    var version: Int?
    var title: String?
    var kind: String?
    var filename: String?
    var digest: String?
    var source: String?
    var captured_at: String?
    var created_at: String?
    var text: String?
    var edited_text: String?
    var original_text: String?
    var ocr_text: String?
    var candidate: String?
    var url: String?
    var clue: String?
    var caption: String?
    var card_id: String?
    var card_title: String?
    var capture_id: String?
    var captures: [NativeLegacyRecord]?
    var thoughts: [NativeLegacyRecord]?
    var materials: [NativeLegacyRecord]?
    var displayName: String {
        let values = [title, caption, filename, candidate, text, original_text, url]
        return values.compactMap { $0 }.first { !$0.isEmpty } ?? id
    }
}

enum NativeLibrary {
    static func validDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func legacyCache(_ connection: Connection, _ store: LocalStore) throws -> URL {
        let scope = try LocalStore.scopeName(identity(connection))
        guard try String(contentsOf: store.root.appendingPathComponent(".library-scope"), encoding: .utf8) == scope else {
            throw LocalFailure("The earlier record belongs to a different library.")
        }
        return store.root.appendingPathComponent(".legacy-cache", isDirectory: true)
    }

    static func legacyDocument(_ hit: NativeRemoteHit, connection: Connection, store: LocalStore) async throws -> NativeLegacyRecord {
        guard UUID(uuidString: hit.id) != nil, ["captures","cards","thoughts"].contains(hit.kind) else {
            throw LocalFailure("Invalid ID for an earlier record.")
        }
        let cache = try legacyCache(connection, store)
        let directory = cache.appendingPathComponent(hit.kind + "/" + hit.id, isDirectory: true)
        let document = directory.appendingPathComponent(String(hit.version ?? 0) + ".json")
        let row: NativeLegacyRecord
        let path = (hit.kind == "thoughts" ? "api/items/thoughts/" : "api/" + hit.kind + "/") + hit.id
        do {
            _ = try await verifyEndpoint(connection)
            row = try await json(NativeLegacyRecord.self, path, connection)
        } catch is URLError {
            guard let saved = try? Data(contentsOf: document) else { throw LocalFailure("This earlier record is unavailable offline.") }
            row = try JSONDecoder().decode(NativeLegacyRecord.self, from: saved)
        }
        _ = try legacyCache(connection, store)
        guard row.id == hit.id, hit.version == nil || row.version == hit.version else {
            throw LocalFailure("The earlier record changed. Search again.")
        }
        if let material = hit.materialID {
            guard let found = row.materials?.first(where: { $0.id == material }),
                  hit.matchedDigest == nil || found.digest == hit.matchedDigest else { throw LocalFailure("The matched material changed.") }
        }
        if let digest = hit.matchedDigest {
            let originals = [row] + (row.materials ?? []) + (row.captures ?? [])
            guard let matched = originals.first(where: { $0.digest == digest }) else { throw LocalFailure("The matching file differs from the earlier record.") }
            _ = try await legacyOriginal(matched, connection: connection, store: store)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(row).write(to: document, options: .atomic)
        return row
    }

    static func legacyOriginal(_ row: NativeLegacyRecord, connection: Connection, store: LocalStore) async throws -> URL {
        guard let digest = row.digest, validDigest(digest) else { throw LocalFailure("Missing file checksum.") }
        let root = try legacyCache(connection, store)
        let directory = root.appendingPathComponent("originals/" + digest, isDirectory: true)
        var name = ((row.filename ?? "Original") as NSString).lastPathComponent
        if name.isEmpty || name == "." || name == ".." { name = "Original" }
        let file = directory.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: file.path), try store.checksum(file) == digest { return file }
        let (download, response) = try await PairedEndpoint.session.download(for: request("api/files/" + digest, connection))
        defer { try? FileManager.default.removeItem(at: download) }
        try requireSuccess(response)
        guard try store.checksum(download) == digest else { throw LocalFailure("Could not verify the original file.") }
        _ = try legacyCache(connection, store)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let staging = directory.appendingPathComponent(".copy-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: staging) }
        try FileManager.default.copyItem(at: download, to: staging)
        try syncFile(staging)
        guard rename(staging.path, file.path) == 0, try store.checksum(file) == digest else {
            throw LocalFailure("Could not read the local copy of this earlier file.")
        }
        return file
    }
    private struct Part: Decodable {
        let item_id: String
        let version: Int
        let id: String
        let kind: String
        let position: Int
        let text: String?
        let url: String?
        let digest: String?
        let filename: String?
        let mime: String?
        let size: Int?
        let ocr_text: String?
        let candidate: String?
        var part: ItemPart {
            ItemPart(id: id, kind: kind, position: position, text: text, url: url, digest: digest, filename: filename, mime: mime)
        }
    }

    private struct Detail: Decodable {
        let id: String
        let version: Int
        let versions: [Int]
        let source: String
        let captured_at: String
        let manifest_hash: String
        let parts: [Part]
        let clue: String?
        let category: String?
        let note: String?
        let tags: String?
    }
    private struct Version: Decodable {
        let item_id: String
        let operation: String
        let version: Int
        let manifest: [ItemPart]
    }
    private struct CacheMetadata: Codable {
        let version: Int
        let digest: String
        let collections: [String]
        let annotations: [String]
    }
    private static func identity(_ connection: Connection) throws -> LibraryIdentity {
        guard let target = connection.identity, !connection.key.isEmpty, connection.revision == Connection.current.revision else {
            throw LocalFailure("The connection changed. Return to the active library.")
        }
        return target
    }
    private static func request(_ path: String, _ connection: Connection, query: [URLQueryItem] = []) throws -> URLRequest {
        let target = try identity(connection)
        let endpoint = try connection.endpoint().appendingPathComponent(path)
        guard var parts = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else { throw LocalFailure("Invalid server address.") }
        if !query.isEmpty {
            parts.queryItems = query
            parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        guard let url = parts.url else { throw LocalFailure("Invalid record address.") }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.setValue("Bearer " + connection.key, forHTTPHeaderField: "Authorization")
        request.setValue(target.libraryId, forHTTPHeaderField: "X-JX-Library")
        request.setValue(target.serverInstanceId, forHTTPHeaderField: "X-JX-Instance")
        return request
    }
    private static func requireSuccess(_ response: URLResponse) throws {
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { throw SyncHTTP(status: code, retryAfter: 0) }
    }
    private static func json<T: Decodable>(_ type: T.Type, _ path: String, _ connection: Connection,
                                           query: [URLQueryItem] = []) async throws -> T {
        let (data, response) = try await PairedEndpoint.session.data(for: request(path, connection, query: query))
        try requireSuccess(response)
        guard data.count <= 32 * 1024 * 1024 else { throw LocalFailure("The server returned too much data.") }
        return try JSONDecoder().decode(type, from: data)
    }
    private static func verifyEndpoint(_ connection: Connection) async throws -> LibraryIdentity {
        let target = try identity(connection)
        let live = try await json(LibraryIdentity.self, "api/health", connection)
        guard target.libraryId == live.libraryId, target.serverInstanceId == live.serverInstanceId,
              target.profile == nil || target.profile == live.profile else {
            throw LocalFailure("The server now uses a different library.")
        }
        return target
    }

    static func matchesScope(_ store: LocalStore, _ connection: Connection) -> Bool {
        (try? legacyCache(connection,store)) != nil
    }

    static func lookup(_ query: String, connection: Connection, offset: Int = 0,
                       type: String = "", since: String = "", until: String = "", collectionID: String = "") async throws -> [NativeRemoteHit] {
        struct Page: Decodable {
            struct Hit: Decodable {
                struct Tag: Decodable { let category: String? }
                let timeline: Tag?
                let id: String, kind: String, title: String, field: String, snippet: String, at: String
                let part_id: String?, material_id: String?, original_url: String?
                let version: Int?, content_version: Int?, manifest_hash: String?
            }
            let items: [Hit]
        }
        _ = try await verifyEndpoint(connection)
        var filters = [URLQueryItem(name: "q", value: String(query.prefix(250))), URLQueryItem(name: "limit", value: "100"),
                       URLQueryItem(name: "offset", value: String(max(0, offset)))]
        var topic = collectionID
        if !topic.isEmpty && UUID(uuidString: topic) == nil {
            struct Topic: Decodable { let id: String; let name: String }
            let topics = try await json([Topic].self, "api/topics", connection)
            let matches = topics.filter { $0.name == topic }
            guard matches.count == 1, let match = matches.first else { return [] }
            topic = match.id
        }
        for (name, value) in [("type", type), ("since", since), ("until", until), ("topic", topic)] where !value.isEmpty {
            filters.append(URLQueryItem(name: name, value: value))
        }
        let page = try await json(Page.self, "api/search", connection, query: filters)
        _ = try identity(connection)
        return page.items.compactMap { row in
            guard ["items","captures","cards","thoughts"].contains(row.kind), UUID(uuidString: row.id) != nil else { return nil }
            return NativeRemoteHit(id: row.id, title: row.title, evidence: row.field + " · " + row.snippet,
                                   partID: row.part_id, capturedAt: row.at, kind: row.kind, version: row.version,
                                   materialID: row.material_id, originalPath: row.original_url,
                                   manifestHash: row.manifest_hash, contentVersion: row.content_version,
                                   timelineKind: row.timeline?.category)
        }
    }

    static func fetch(_ id: String, connection: Connection, store: LocalStore, match: NativeRemoteHit? = nil) async throws -> LocalRecord {
        guard UUID(uuidString: id) != nil else { throw LocalFailure("Invalid record ID.") }
        let target = try await verifyEndpoint(connection)
        let scope = try LocalStore.scopeName(target)
        guard try String(contentsOf: store.root.appendingPathComponent(".library-scope"), encoding: .utf8) == scope else {
            throw LocalFailure("The selected record belongs to another library.")
        }
        let path = "api/items/" + id
        let detail = try await json(Detail.self, path, connection)
        guard detail.id == id, (1...40).contains(detail.parts.count), let contentVersion = detail.versions.max(),
              contentVersion > 0, detail.version >= contentVersion,
              detail.parts.allSatisfy({ $0.item_id == id && $0.version == contentVersion && UUID(uuidString: $0.id) != nil }) else {
            throw LocalFailure("The record and its parts have different versions.")
        }
        if let match {
            guard match.id == id, match.kind == "items",
                  match.version == nil || match.version == detail.version,
                  match.contentVersion == nil || match.contentVersion == contentVersion,
                  match.manifestHash == nil || match.manifestHash == detail.manifest_hash else {
                throw LocalFailure("This record changed. Search again to open the current version.")
            }
            if let partID = match.partID {
                guard let part = detail.parts.first(where: { $0.id == partID }),
                      match.matchedDigest == nil || part.digest == match.matchedDigest else {
                    throw LocalFailure("The matching file changed. Search again.")
                }
            }
        }
        let manifest = detail.parts.map { $0.part }
        let version = try await json(Version.self, path + "/versions/" + String(contentVersion), connection)
        guard version.item_id == id, version.version == contentVersion, UUID(uuidString: version.operation) != nil,
              LocalStore.manifestHash(manifest) == detail.manifest_hash,
              LocalStore.manifestHash(version.manifest) == detail.manifest_hash else { throw LocalFailure("The server manifest failed verification.") }
        let fm = FileManager.default
        let incoming = store.root.appendingPathComponent(".incoming-" + UUID().uuidString, isDirectory: true)
        let draft = try LocalStore(root: incoming)
        defer { try? fm.removeItem(at: incoming) }
        let record = LocalRecord(id: id, kind: "item", capturedAt: detail.captured_at, source: detail.source)
        let directory = incoming.appendingPathComponent(id, isDirectory: true)
        try fm.createDirectory(at: directory.appendingPathComponent("parts"), withIntermediateDirectories: true)
        for part in detail.parts {
            if ["image", "pdf", "file"].contains(part.kind) {
                guard let digest = part.digest, digest.count == 64, let size = part.size, (1...100*1024*1024).contains(size) else {
                    throw LocalFailure("Invalid file size or checksum.")
                }
                guard validDigest(digest) else { throw LocalFailure("Invalid file checksum.") }
                let url = try request("api/files/" + digest, connection)
                let (download, response) = try await PairedEndpoint.session.download(for: url)
                defer { try? fm.removeItem(at: download) }
                try requireSuccess(response)
                guard try download.resourceValues(forKeys: [.fileSizeKey]).fileSize == size,
                      try draft.checksum(download) == digest else { throw LocalFailure("The download size or checksum differs from the original.") }
                try fm.copyItem(at: download, to: draft.file(record, "parts/" + part.id))
                try draft.acknowledge(record, "part-" + part.id)
            }
            if let ocr = part.ocr_text, !ocr.isEmpty {
                try Data(ocr.utf8).write(to: draft.file(record, "ocr-" + part.id + ".txt"), options: .atomic)
            }
            if let title = part.candidate, !title.isEmpty {
                try Data(title.utf8).write(to: draft.file(record, "candidate-" + part.id + ".txt"), options: .atomic)
            }
        }
        let groups = try await groupNames(id, connection: connection)
        let tags = (detail.tags?.data(using: .utf8)).flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
        let annotation = [detail.clue, detail.category, detail.note].compactMap { $0 }.filter { !$0.isEmpty } + tags
        let meta = CacheMetadata(version: detail.version, digest: detail.manifest_hash, collections: groups, annotations: annotation)
        let encoder = JSONEncoder()
        let commit = ItemCommit(operationId: version.operation, baseVersion: contentVersion-1,
                                source: record.source, captured_at: record.capturedAt, manifest: manifest)
        try encoder.encode(commit).write(to: draft.file(record, "commit.json"), options: .atomic)
        try encoder.encode(record).write(to: draft.file(record, "record.json"), options: .atomic)
        try encoder.encode(meta).write(to: draft.file(record, "remote-metadata.json"), options: .atomic)
        try Data().write(to: draft.file(record, ".remote-copy"))
        try draft.acknowledge(record, "commit")
        try draft.verifyItem(record, commit: commit)
        for part in manifest where part.digest != nil {
            try syncFile(draft.file(record, "parts/" + part.id))
        }
        for file in ["record.json", "commit.json", "remote-metadata.json", "commit.ack", ".remote-copy"] {
            try syncFile(draft.file(record, file))
        }
        _ = try identity(connection)
        return try publish(record, incoming: draft, store: store, metadata: meta)
    }

    private static func syncFile(_ url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.synchronize()
    }
    private static func groupNames(_ id: String, connection: Connection) async throws -> [String] {
        struct Topic: Decodable {
            struct Member: Decodable { let kind: String; let id: String }
            let name: String
            let members: [Member]
        }
        return try await json([Topic].self, "api/topics", connection).filter { topic in
            topic.members.contains { $0.kind == "items" && $0.id == id }
        }.map { $0.name }
    }

    private static func publish(_ record: LocalRecord, incoming: LocalStore, store: LocalStore,
                                metadata: CacheMetadata) throws -> LocalRecord {
        let fm = FileManager.default
        let lock = Darwin.open(store.root.appendingPathComponent(".import.lock").path, O_RDWR | O_CREAT, 0o600)
        guard lock >= 0 else { throw LocalFailure("Cannot coordinate local access.") }
        defer { Darwin.close(lock) }
        guard flock(lock, LOCK_EX) == 0 else { throw LocalFailure("Cannot lock the local record.") }
        let destination = store.root.appendingPathComponent(record.id)
        let source = incoming.root.appendingPathComponent(record.id)
        if fm.fileExists(atPath: destination.path) {
            let existing = try JSONDecoder().decode(LocalRecord.self, from: Data(contentsOf: destination.appendingPathComponent("record.json")))
            let local = try store.itemCommit(existing)
            try store.verifyItem(existing, commit: local)
            if LocalStore.manifestHash(local.manifest) == metadata.digest {
                for name in try fm.contentsOfDirectory(atPath: source.path)
                    where name == "remote-metadata.json" || name.hasPrefix("ocr-") || name.hasPrefix("candidate-") {
                    try Data(contentsOf: source.appendingPathComponent(name)).write(to: destination.appendingPathComponent(name), options: .atomic)
                }
                return existing
            }
            guard fm.fileExists(atPath: destination.appendingPathComponent(".remote-copy").path),
                  let previous = cached(record, store: store), metadata.version > previous.version else {
                throw LocalFailure("The server version differs. Your local files are intact.")
            }
            // Store both versions before the atomic directory exchange. A crash cannot hide either original.
            let history = store.root.appendingPathComponent(".history/" + record.id, isDirectory: true)
            try fm.createDirectory(at: history, withIntermediateDirectories: true)
            let parked = history.appendingPathComponent(UUID().uuidString)
            try fm.moveItem(at: source, to: parked)
            guard renameatx_np(AT_FDCWD, parked.path, AT_FDCWD, destination.path, UInt32(RENAME_SWAP)) == 0 else {
                throw LocalFailure("Could not switch to the server version. You can still read your local files.")
            }
        } else {
            try fm.moveItem(at: source, to: destination)
        }
        try store.verifyItem(record, commit: store.itemCommit(record))
        return record
    }

    private static func cached(_ record: LocalRecord, store: LocalStore) -> CacheMetadata? {
        guard let bytes = try? Data(contentsOf: store.file(record, "remote-metadata.json")) else { return nil }
        return try? JSONDecoder().decode(CacheMetadata.self, from: bytes)
    }
    static func collections(_ record: LocalRecord, store: LocalStore) -> [String] {
        cached(record, store: store)?.collections ?? []
    }
    static func annotations(_ record: LocalRecord, store: LocalStore) -> [String] {
        cached(record, store: store)?.annotations ?? []
    }

    static func indexImages(_ record: LocalRecord, store: LocalStore) async {
        await Task.detached(priority: .utility) {
            guard let parts = try? store.itemManifest(record) else { return }
            for part in parts where part.kind == "image" {
                let name = store.file(record, "ocr-" + part.id + ".txt")
                guard !FileManager.default.fileExists(atPath: name.path) else { continue }
                let recognition = BookOCR.read(store.file(record, "parts/" + part.id))
                guard recognition.status == "done" else { continue }
                try? Data(recognition.text.utf8).write(to: name, options: .atomic)
                if let title = recognition.candidate {
                    try? Data(title.utf8).write(to: store.file(record, "candidate-" + part.id + ".txt"), options: .atomic)
                }
            }
        }.value
    }
}

// Derived metadata never changes a manifest, an original or its upload queue.
#if !os(macOS)
// Only the Mac target ships these resources. Other targets retain the existing English labels.
private func jxText(_ english:String, _ args:Any...) -> String {
    guard !args.isEmpty else { return english }
    return String(format:english,arguments:args.map { String(describing:$0) as NSString })
}
#endif

enum TimelineKind: String, Codable, CaseIterable {
    case reading, idea, plan, reference, keep, pending
    var label: String {
        switch self {
        case .reading: return jxText("Reading")
        case .idea: return jxText("Idea")
        case .plan: return jxText("Plan")
        case .reference: return jxText("Reference")
        case .keep: return jxText("Keep as is")
        case .pending: return jxText("To sort")
        }
    }
}

struct TimelineLink: Codable, Hashable {
    let kind: String
    let id: String
    let title: String
    let relation: String
    let reason: String
    var localOnly: Bool? = nil
    var key: String { kind + "/" + id }
    var valid: Bool { ["items", "cards"].contains(kind) && UUID(uuidString: id) != nil }
}

struct TimelineReply: Codable, Equatable {
    let category: TimelineKind
    let manual: Bool
    let summary: String
    let reason: String
    let revision: Int
    let related: [TimelineLink]
}

struct TimelineFact {
    var book: String?
    let category: TimelineKind
    let summary: String
    let reason: String
    let text: String
    private let suggest: Bool

    func displayTitle(_ cached: String?) -> String {
        guard let cached, !cached.isEmpty else { return summary }
        if summary.hasPrefix(cached + "，") || summary.hasPrefix(cached + ",") { return summary }
        return cached
    }

    init(raw: String, ocr: String = "", candidates: [String] = [], file: String? = nil, link: String? = nil) {
        func normalized(_ value: String) -> String {
            value.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "《》")))
        }
        let words = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = words.isEmpty ? (link ?? file ?? ocr) : words
        let source = words + "\n" + ocr
        text = String(source.prefix(2048))
        var titles = Set<String>()
        for candidate in candidates {
            let clean = normalized(candidate)
            if (1...80).contains(clean.count), !clean.contains("://"), !clean.contains("《"), !clean.contains("》") {
                titles.insert(clean)
            }
        }
        for part in source.split(separator: "《", omittingEmptySubsequences: false).dropFirst() {
            guard let close = part.firstIndex(of: "》") else { continue }
            let clean = normalized(String(part[..<close]))
            if (1...80).contains(clean.count) { titles.insert(clean) }
            if titles.count > 1 { break }
        }
        book = titles.count == 1 ? titles.first : nil
        let folded = words.replacingOccurrences(of: "：", with: ":").lowercased()
        let prefix = ["\u{60F3}\u{6CD5}:", "idea:", "\u{8BA1}\u{5212}:", "plan:"].first(where: { folded.hasPrefix($0) })
        let headline = prefix.map { String(title.dropFirst($0.count)) } ?? title
        #if os(macOS)
        // Keep the Mac 3.1 timeline and its paired service on first-clause titles.
        let separators = "。！？!?；;，,"
        #else
        let separators = "。！？!?；;"
        #endif
        let clause = headline.split(whereSeparator: { $0.isNewline || separators.contains($0) })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.first(where: { !$0.isEmpty })
        let lead = words.isEmpty ? book ?? clause ?? "Original" : clause ?? words
        let trimmed = String(lead).trimmingCharacters(in: CharacterSet(charactersIn: ",，"))
        summary = trimmed.prefix(41).count <= 40 ? (trimmed.isEmpty ? String(lead.prefix(40)) : trimmed) : String(trimmed.prefix(39)) + "…"
        if titles.count > 1 {
            category = .pending
            reason = "Multiple book titles found. Choose a link manually."
        } else if let book {
            category = .reading
            reason = "Book title · “" + book + "”"
        } else if folded.hasPrefix("\u{60F3}\u{6CD5}:") || folded.hasPrefix("idea:") {
            category = .idea
            reason = "Starts with an idea label"
        } else if folded.hasPrefix("\u{8BA1}\u{5212}:") || folded.hasPrefix("plan:") {
            category = .plan
            reason = "Starts with a plan label"
        } else if words.isEmpty && (link != nil || file != nil) {
            category = .reference
            reason = link != nil ? "Web link" : "Saved attachment"
        } else if !words.contains(where: \.isWhitespace), let url = URL(string: words),
                  ["http","https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil {
            category = .reference
            reason = "Web link"
        } else {
            category = .pending
            reason = "You can sort this later."
        }
        suggest = titles.count < 2 && category != .reference
    }

    init(_ record: LocalRecord, store: LocalStore, parts: [ItemPart]? = nil) {
        let parts = parts ?? ((try? store.itemManifest(record)) ?? [])
        var candidates = [String]()
        var ocr = ""
        let title = store.confirmedTitle(record)
        if let title { candidates.append(title) }
        if record.kind == "image", let scan = store.recognized(record) {
            ocr = scan.text
            if title == nil, let first = scan.candidate { candidates.append(first) }
        }
        for part in parts where part.kind == "image" && UUID(uuidString: part.id) != nil {
            func value(_ name: String) -> String? {
                try? String(contentsOf: store.file(record, name + "-" + part.id + ".txt"), encoding: .utf8)
            }
            let recognized = value("ocr")
            let guess = value("candidate")
            if let recognized { ocr += recognized + "\n" }
            if title == nil, let guess { candidates.append(guess) }
            if recognized == nil && guess == nil,
               let data = try? Data(contentsOf: store.file(record, ".ocr-" + part.id)),
               let old = try? JSONDecoder().decode(Recognition.self, from: data) {
                ocr += old.text + "\n"
                if title == nil, let first = old.candidate { candidates.append(first) }
            }
        }
        self.init(raw: record.text ?? parts.compactMap(\.text).joined(separator: "\n"),
                  ocr: ocr, candidates: candidates, file: record.filename ?? parts.compactMap(\.filename).first,
                  link: record.url ?? parts.compactMap(\.url).first)
    }

    // Limit noisy partial matches to suggestions: a shared phrase never commits an association.
    func relation(to other: TimelineFact, id: String) -> TimelineLink? {
        if let book, book == other.book {
            return TimelineLink(kind: "items", id: id, title: other.summary, relation: "exact", reason: "Same book · " + book)
        }
        guard suggest, other.suggest, book == nil || other.book == nil else { return nil }
        let ignored = Set(["\u{4E0B}\u{6B21}", "\u{8FD9}\u{4E2A}", "\u{65F6}\u{5019}", "\u{6211}\u{4EEC}", "\u{4ECA}\u{5929}", "\u{53EF}\u{4EE5}", "\u{4E00}\u{4E2A}", "\u{8BA1}\u{5212}", "\u{60F3}\u{6CD5}", "\u{660E}\u{5929}", "\u{4ED6}\u{4EEC}", "\u{8FD8}\u{662F}", "\u{4EE5}\u{540E}", "\u{5982}\u{679C}"])
        for fragment in text.prefix(140).split(whereSeparator: { !$0.isLetter }) {
            if fragment.count > 3 && fragment.allSatisfy(\.isASCII)
                && !["idea","plan","https","http","with","that","have","from","this","will","then","next","about"].contains(fragment.lowercased())
                && other.text.localizedCaseInsensitiveContains(fragment) {
                return TimelineLink(kind: "items", id: id, title: other.summary, relation: "suggested", reason: "Also mentions “" + fragment + "”")
            }
            for (a,b) in zip(fragment,fragment.dropFirst()) where !a.isASCII && !b.isASCII {
                let pair = String([a,b])
                if !ignored.contains(pair), other.text.contains(pair) {
                    return TimelineLink(kind: "items", id: id, title: other.summary, relation: "suggested", reason: "Also mentions “" + pair + "”")
                }
            }
        }
        return nil
    }
}

struct TimelineState: Codable {
    var starred = false
    var manual: TimelineKind?
    var links: [String:String] = [:]
    var synced: TimelineReply?
    var categoryChanged = false
    var changedLinks = Set<String>()
    var generation = UUID()
    var dirty: Bool { categoryChanged || !changedLinks.isEmpty }

    func category(_ fact: TimelineFact) -> TimelineKind {
        manual ?? (categoryChanged ? fact.category : synced?.category ?? fact.category)
    }

    mutating func assign(_ category: TimelineKind?) {
        manual = category
        categoryChanged = true
    }

    mutating func assign(_ link: TimelineLink, _ action: String?) {
        links[link.key] = action
        if link.localOnly != true { changedLinks.insert(link.key) }
    }

    func resolved(_ links: [TimelineLink]) -> [TimelineLink] {
        var seen = Set<String>()
        // A synced peer may have removed a link. Do not infer it again from the same local text.
        let applicable = links.filter { synced == nil || $0.localOnly == true || changedLinks.contains($0.key) }
        let combined: [TimelineLink] = ((synced?.related ?? []) + applicable).compactMap { item in
            let action = synced == nil || item.localOnly == true || changedLinks.contains(item.key) ? self.links[item.key] : nil
            guard item.valid, seen.insert(item.key).inserted, action != "hide" else { return nil }
            if action == "link" {
                return TimelineLink(kind: item.kind, id: item.id, title: item.title, relation: "confirmed", reason: "Linked by you",localOnly: item.localOnly)
            }
            return item
        }
        return combined.filter { $0.relation != "suggested" } + combined.filter { $0.relation == "suggested" }
    }

    func conflicts(with server: TimelineReply) -> Bool {
        dirty && server.revision != (synced?.revision ?? 0)
    }

    func requestChanges(revision: Int) throws -> [String:Any] {
        var changes: [String:Any] = ["revision": revision]
        if categoryChanged {
            guard manual != .pending else { throw LocalFailure("Restore automatic sorting first.") }
            changes["category"] = manual?.rawValue as Any? ?? NSNull()
        }
        if let key = changedLinks.sorted().first {
            let parts = key.split(separator: "/",omittingEmptySubsequences: false).map(String.init)
            let action = links[key] ?? "reset"
            guard parts.count == 2, ["items","cards"].contains(parts[0]),
                  UUID(uuidString: parts[1]) != nil, ["link","hide","reset"].contains(action) else {
                throw LocalFailure("Invalid link target.")
            }
            changes["target"] = ["kind":parts[0],"id":parts[1],"action":action]
        }
        return changes
    }

    private static let lock = NSLock()
    private static func location(_ store: LocalStore, _ id: String) throws -> URL {
        guard UUID(uuidString: id) != nil else { throw LocalFailure("Invalid record ID.") }
        return store.root.appendingPathComponent(".timeline", isDirectory: true).appendingPathComponent(id + ".json")
    }
    static func read(_ store: LocalStore, _ id: String) throws -> Self {
        let path = try location(store,id)
        guard FileManager.default.fileExists(atPath: path.path) else {
            // A stable token also protects two editors racing on a previously untouched record.
            var empty = Self()
            empty.generation = UUID(uuidString: id)!
            return empty
        }
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: path))
    }
    mutating func save(_ store: LocalStore, _ id: String) throws {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        let path = try Self.location(store,id)
        guard try Self.read(store,id).generation == generation else {
            throw LocalFailure("Someone changed this record. Reopen it to see the latest version.")
        }
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions:0o700])
        var next = self
        next.generation = UUID()
        let data = try JSONEncoder().encode(next)
        try data.write(to: path, options: .atomic)
        guard try Data(contentsOf: path) == data else { throw LocalFailure("Could not verify your changes.") }
        self = next
    }

    // Inspect only this store. Rebuilding on demand lets OCR and corrections take effect on reopen.
    static func nearby(_ store: LocalStore, _ id: String, _ fact: TimelineFact, _ state: Self) throws -> [TimelineLink] {
        var exact = [TimelineLink](), possible = [TimelineLink]()
        for record in try store.records() where record.id != id {
            try Task.checkCancellation()
            let key = "items/" + record.id
            let known = state.links[key] == "link"
            if possible.count >= 4 && fact.book == nil && !known { continue }
            let other = TimelineFact(record, store: store)
            let localOnly = record.kind != "item" || !store.acknowledged(record,"commit")
            if known {
                exact.append(TimelineLink(kind: "items", id: record.id, title: other.summary, relation: "confirmed", reason: "Linked by you",localOnly: localOnly))
            } else if var match = fact.relation(to: other, id: record.id) {
                match.localOnly = localOnly
                if match.relation == "exact" { exact.append(match) }
                else if possible.count < 4 { possible.append(match) }
            }
        }
        return exact + possible
    }
}

extension NativeLibrary {
    static func readTimeline(_ record: LocalRecord, store: LocalStore, connection: Connection) async throws -> TimelineReply {
        _ = try legacyCache(connection,store)
        guard record.kind == "item", UUID(uuidString: record.id) != nil, !store.pending(record) else {
            throw LocalFailure("Your changes will sync after the original.")
        }
        _ = try await verifyEndpoint(connection)
        let result = try await json(TimelineReply.self,"api/items/" + record.id + "/timeline",connection)
        _ = try legacyCache(connection,store)
        return result
    }

    static func editTimeline(_ record: LocalRecord, store: LocalStore, connection: Connection, changes: [String: Any]) async throws -> TimelineReply {
        _ = try legacyCache(connection,store)
        guard record.kind == "item", UUID(uuidString: record.id) != nil, !store.pending(record) else {
            throw LocalFailure("Your changes will sync after the original.")
        }
        _ = try await verifyEndpoint(connection)
        var req = try request("api/items/" + record.id + "/timeline", connection)
        req.httpMethod = "PUT"
        req.httpBody = try JSONSerialization.data(withJSONObject: changes)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (bytes,response) = try await PairedEndpoint.session.data(for: req)
        try requireSuccess(response)
        _ = try legacyCache(connection,store)
        return try JSONDecoder().decode(TimelineReply.self, from: bytes)
    }
}

import SwiftUI

#if os(macOS)
// Use an explicit list of display strings. Records, API keys, source identifiers
// and archive paths are independent of the chosen interface language.
enum MacStrings {
    static let preference = "jx.interface.language"
    static var preferred: String {
        MacRuntimeProfile.preferences.string(forKey:preference) == "zh-Hans" ? "zh-Hans" : "en"
    }
    #if WR_ACCEPTANCE
    static var language = "en"
    static var bundle: Bundle {
        let folder = URL(fileURLWithPath:#filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Mac/\(language).lproj")
        return Bundle(url:folder) ?? .main
    }
    #else
    // Resolve once at launch so existing windows and new sheets use one language.
    static let language = preferred
    static let bundle = Bundle.main.url(forResource:language,withExtension:"lproj")
        .flatMap { Bundle(url:$0) } ?? .main
    #endif
}

func jxText(_ english:String, _ args:Any...) -> String {
    let format = MacStrings.bundle.localizedString(forKey:english,value:english,table:"Localizable")
    guard !args.isEmpty else { return format }
    return String(format:format,arguments:args.map { String(describing:$0) as NSString })
}

enum ReaderTheme {
    // Standalone native test runners do not contain an asset catalog.
    static let accent = NSColor(named: "AccentColor") ?? NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 117/255, green: 215/255, blue: 184/255, alpha: 1)
            : NSColor(srgbRed: 20/255, green: 103/255, blue: 84/255, alpha: 1)
    }
    static var tint: Color { Color(nsColor: accent) }
    static var selection: NSColor { accent.withAlphaComponent(0.17) }
}
#endif

struct TimelineBadge: View {
    let kind: TimelineKind
    @Environment(\.colorScheme) private var scheme
    private var ink: Color {
        #if os(macOS)
        return .secondary
        #else
        if kind == .pending {
            return scheme == .dark ? Color(red: 1, green: 0.81, blue: 0.55) : Color(red: 0.49, green: 0.26, blue: 0.05)
        }
        return scheme == .dark ? Color(red: 0.57, green: 0.92, blue: 0.86) : Color(red: 0.03, green: 0.36, blue: 0.32)
        #endif
    }
    var body: some View {
        HStack(spacing: 4) {
            if kind == .pending { Image(systemName: "circle.dotted") }
            Text(kind.label)
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(ink)
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(ink.opacity(0.09), in: RoundedRectangle(cornerRadius: 6))
    }
}

struct TimelineInspector: View {
    let record: LocalRecord
    let store: LocalStore
    let open: (TimelineLink) -> Void
    @State private var fact: TimelineFact?
    @State private var state = TimelineState()
    @State private var nearby = [TimelineLink]()
    @State private var undo: UndoEdit?
    @State private var issue = ""
    @State private var conflict: TimelineReply?
    @State private var submitting = false
    @State private var refreshing = false
    @State private var showMore = false
    #if os(macOS)
    @State private var detailsOpen = false
    #endif
    @State private var paired = false

    private enum UndoEdit {
        case category(TimelineKind?)
        case link(TimelineLink, String?)
    }

    #if os(macOS)
    var body: some View {
        HStack(spacing: 16) {
            if let fact {
                categoryMenu(fact)
                    .help(state.manual == nil ? fact.reason : jxText("Chosen by you"))
                let count = state.resolved(nearby).count
                let problem = !issue.isEmpty || conflict != nil
                if count > 0 || problem || (paired && state.dirty) {
                    Button {
                        detailsOpen.toggle()
                    } label: {
                        Label(problem ? jxText("Review") : count == 0 ? jxText("Sync") : jxText("Links (%1$@)", count),
                              systemImage: problem ? "exclamationmark.circle" : count == 0 ? "arrow.triangle.2.circlepath" : "link")
                            .foregroundStyle(problem ? Color.red : ReaderTheme.tint)
                    }.buttonStyle(.plain)
                    .popover(isPresented: $detailsOpen) {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 12) {
                                relatedAndSync
                            }.padding(16)
                        }.frame(width: 360, height: min(360, 136 + CGFloat(count) * 65))
                    }
                }
                Button {
                    var edit = state
                    edit.starred.toggle()
                    persist(edit)
                } label: {
                    Image(systemName: state.starred ? "star.fill" : "star")
                        .foregroundStyle(state.starred ? Color.orange : Color.secondary)
                        .font(.system(size: 17)).frame(width: 24, height: 26)
                }.buttonStyle(.plain).disabled(submitting)
                    .accessibilityLabel(state.starred ? jxText("Unstar on this device") : jxText("Star on this device"))
                    .help(state.starred ? jxText("Unstar") : jxText("Star"))
            } else if !issue.isEmpty {
                Text(issue).font(.caption).lineLimit(1).help(issue)
            }
        }
        .tint(ReaderTheme.tint)
        .frame(maxWidth: .infinity, alignment: .trailing)
        .task(id: record.id) { await load() }
    }
    #else
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let fact {
                summary(fact)
                categoryMenu(fact)
            }
            relatedAndSync
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .tint(.teal)
        .task(id: record.id) { await load() }
    }

    private func summary(_ fact: TimelineFact) -> some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 5) {
                Text(state.synced?.summary ?? fact.summary).font(.title3.weight(.semibold)).lineLimit(2)
                Label(state.manual == nil ? (state.categoryChanged ? fact.reason : state.synced?.reason ?? fact.reason) : jxText("Chosen by you"), systemImage: state.manual == nil ? "sparkles" : "checkmark")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer()
            Button {
                var edit = state
                edit.starred.toggle()
                persist(edit)
            } label: {
                Image(systemName: state.starred ? "star.fill" : "star")
                    .foregroundStyle(state.starred ? Color.orange : Color.secondary)
                    .font(.title3)
            }.buttonStyle(.plain).disabled(submitting)
                .accessibilityLabel(state.starred ? jxText("Unstar on this device") : jxText("Star on this device"))
        }
    }

    #endif

    @ViewBuilder private var relatedAndSync: some View {
        if fact != nil {
            let links = state.resolved(nearby)
            if !links.isEmpty {
                Divider()
                ForEach(Array(links.prefix(showMore ? links.count : 3)), id: \.key) { item in
                    relatedRow(item)
                }
                if links.count > 3 {
                    Button(showMore ? jxText("Show less") : jxText("Show all %1$@", links.count)) { showMore.toggle() }
                        .buttonStyle(.plain).foregroundStyle(relatedTint)
                }
            }
        }
        if !issue.isEmpty { Text(issue).font(.caption).foregroundStyle(.secondary) }
        if let conflict {
            Text(jxText("Library changes · ") + conflict.category.label).font(.callout)
            HStack {
                Button(jxText("Use library version")) { resolve(with: conflict, overwrite: false) }
                Button(jxText("Keep my changes")) { resolve(with: conflict, overwrite: true) }
            }.disabled(submitting)
        } else if paired && state.dirty && !submitting && !refreshing {
            Button(jxText("Sync my changes")) { Task { await reconcile() } }
                .font(.caption)
        }
    }

    private func categoryMenu(_ fact: TimelineFact) -> some View {
        HStack(spacing: 12) {
            Menu {
                ForEach(TimelineKind.allCases.filter { $0 != .pending }, id: \.rawValue) { kind in
                    Button(kind.label) { changeCategory(kind) }
                }
                if state.manual != nil {
                    Divider()
                    Button(jxText("Restore automatic sorting")) { changeCategory(nil) }
                }
            } label: {
                #if os(macOS)
                Text(state.category(fact).label).font(.system(size: 13, weight: .medium))
                #else
                HStack(spacing: 5) {
                    TimelineBadge(kind: state.category(fact))
                    Image(systemName: "chevron.down").font(.caption2)
                }
                #endif
            }
            #if os(macOS)
            .menuStyle(.borderlessButton).foregroundStyle(ReaderTheme.tint)
            .accessibilityLabel(jxText("Category, ") + state.category(fact).label)
            #endif
            .fixedSize().accessibilityIdentifier("timeline-category")
            if undo != nil { Button(jxText("Undo")) { restore() }.buttonStyle(.borderless) }
            if submitting { ProgressView().controlSize(.small) }
        }.disabled(submitting || conflict != nil)
    }

    private var relatedTint: Color {
        #if os(macOS)
        ReaderTheme.tint
        #else
        .teal
        #endif
    }

    private func relatedRow(_ link: TimelineLink) -> some View {
        HStack(spacing: 12) {
            Button { open(link) } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Label(reason(link), systemImage: link.relation == "suggested" ? "questionmark.circle" : "link")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    Text(link.title).font(.callout).foregroundStyle(relatedTint).lineLimit(2)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.buttonStyle(.plain)
            if link.relation == "suggested" {
                Button(jxText("Link")) { changeLink(link, "link") }.fixedSize().disabled(submitting || conflict != nil)
            }
            Button(link.relation == "suggested" ? jxText("Dismiss") : jxText("Unlink")) { changeLink(link, "hide") }
                .fixedSize().disabled(submitting || conflict != nil)
        }.buttonStyle(.borderless)
    }

    private func reason(_ link: TimelineLink) -> String {
        if link.relation == "confirmed" { return jxText("Linked by you") }
        if link.relation == "suggested" { return jxText("Suggested · ") + link.reason }
        return jxText("Automatically linked · ") + link.reason
    }

    private func changeCategory(_ value: TimelineKind?, undoing: Bool = false) {
        var edit = state
        edit.assign(value)
        let last = state.manual
        guard persist(edit) else { return }
        undo = undoing ? nil : .category(last)
        if paired { Task { await reconcile() } }
    }

    private func changeLink(_ link: TimelineLink, _ action: String?, undoing: Bool = false) {
        var edit = state
        edit.assign(link, action)
        let last = state.links[link.key] ?? (link.relation == "confirmed" ? "link" : nil)
        guard persist(edit) else { return }
        undo = undoing ? nil : .link(link,last)
        if paired { Task { await reconcile() } }
    }
    private func restore() {
        switch undo {
        case .category(let last): changeCategory(last, undoing: true)
        case .link(let link, let action): changeLink(link, action, undoing: true)
        case nil: break
        }
    }
    @discardableResult private func persist(_ value: TimelineState) -> Bool {
        var next = value
        do {
            try next.save(store,record.id)
            state = next
            issue = ""
            NotificationCenter.default.post(name: Notification.Name("JXTimelineRefresh"),object:nil)
            return true
        } catch {
            issue = error.localizedDescription
            return false
        }
    }
    private func load() async {
        do {
            let current = try TimelineState.read(store,record.id)
            state = current
            let source = TimelineFact(record, store: store)
            fact = source
            paired = record.kind == "item" && NativeLibrary.matchesScope(store, .current)
            let task = Task.detached(priority: .utility) { [store,record] in
                try TimelineState.nearby(store,record.id,source,current)
            }
            nearby = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            if paired && !Task.isCancelled && (!store.pending(record) || state.dirty) { await reconcile() }
        } catch {
            if !Task.isCancelled { issue = error.localizedDescription }
        }
    }
    private func resolve(with reply: TimelineReply, overwrite: Bool) {
        var updated = state
        if !overwrite {
            updated.categoryChanged = false
            updated.changedLinks.removeAll()
            updated.links.removeAll()
            undo = nil
        }
        updated.synced = reply
        if !updated.categoryChanged { updated.manual = reply.manual ? reply.category : nil }
        guard persist(updated) else { return }
        conflict = nil
        if overwrite { Task { await reconcile() } }
    }

    private func reconcile() async {
        guard !refreshing, conflict == nil else { return }
        refreshing = true
        defer { refreshing = false; submitting = false }
        let connection = Connection.current
        do {
            var server = try await NativeLibrary.readTimeline(record,store:store,connection:connection)
            if state.conflicts(with: server) {
                conflict = server
                return
            }
            if !state.dirty && state.synced == server { return }
            submitting = state.dirty
            if let old = state.synced, old.revision != server.revision { undo = nil }
            var updated = state
            repeat {
                let key = updated.changedLinks.sorted().first
                if updated.dirty {
                    let changes = try updated.requestChanges(revision: server.revision)
                    server = try await NativeLibrary.editTimeline(record, store: store, connection: connection, changes: changes)
                    updated.categoryChanged = false
                    if let key { updated.changedLinks.remove(key) }
                }
                updated.manual = server.manual ? server.category : nil
                updated.synced = server
                guard persist(updated) else { return }
                updated = state
            } while updated.dirty
        } catch {
            if !Task.isCancelled {
                if let failure = error as? SyncHTTP, failure.status == 409,
                   let latest = try? await NativeLibrary.readTimeline(record,store:store,connection:connection) {
                    conflict = latest
                    return
                }
                issue = state.dirty ? jxText("Saved on this device. Sync pending.") + error.localizedDescription : jxText("Using changes on this device")
            }
        }
    }
}
