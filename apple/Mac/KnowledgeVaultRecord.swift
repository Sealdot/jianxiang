import Foundation

struct VaultMaterial {
    enum Content { case words(String), link(String), file(URL, expectedDigest: String?) }
    let id: String
    let label: String
    let content: Content
    var initiallySelected = true

    var preview: String {
        switch content {
        case .words(let value), .link(let value):
            return label + " · " + value.components(separatedBy: .newlines).joined(separator: " ").prefix(100)
        case .file(let url, _):
            let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
            return bytes.map { label + " · " + ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) } ?? label
        }
    }
}

struct VaultRecordSelection {
    let record: LocalRecord
    let parts: [VaultMaterial]

    init(id: String, store: LocalStore) throws {
        guard UUID(uuidString: id) != nil else { throw LocalFailure("Invalid record ID.") }
        let url = store.root.appendingPathComponent(id).appendingPathComponent("record.json")
        let value = try JSONDecoder().decode(LocalRecord.self, from: Data(contentsOf: url))
        guard value.id == id else { throw LocalFailure("The selection does not match the local record.") }
        record = value
        var parts: [VaultMaterial] = []
        if value.kind == "item" {
            let manifest = try store.itemManifest(value)
            for p in manifest.sorted(by: { $0.position < $1.position }) {
                guard UUID(uuidString: p.id) != nil else { throw LocalFailure("Invalid part ID.") }
                switch p.kind {
                case "text":
                    guard let text = p.text else { throw LocalFailure("Missing original text.") }
                    parts.append(.init(id: p.id, label: "Original text", content: .words(text)))
                case "link":
                    guard let url = p.url else { throw LocalFailure("This link has no address.") }
                    parts.append(.init(id: p.id, label: "URL", content: .link(url)))
                case "image", "pdf", "file":
                    guard let digest = p.digest else { throw LocalFailure("Missing file checksum.") }
                    parts.append(.init(id: p.id, label: p.filename ?? "Original",
                                       content: .file(store.file(value, "parts/" + p.id), expectedDigest: digest)))
                default:
                    throw LocalFailure("This part cannot be archived yet.")
                }
            }
        } else {
            if let words = value.text { parts.append(.init(id: "words", label: "Original text", content: .words(words))) }
            if let link = value.url { parts.append(.init(id: "link", label: "URL", content: .link(link))) }
            let original = store.file(value, "original")
            let expectsOriginal = value.mime != nil || value.filename != nil || value.kind == "image"
            if expectsOriginal || FileManager.default.fileExists(atPath: original.path) {
                parts.append(.init(id: "original", label: value.filename ?? "Original", content: .file(original, expectedDigest: nil)))
            }
        }
        if let ocr = store.recognized(value), !ocr.text.isEmpty {
            parts.append(.init(id: "ocr", label: "Recognized text", content: .words(ocr.text), initiallySelected: false))
        }
        if let clue = try store.clueOperations(value).last?.changes["clue"], !clue.isEmpty {
            parts.append(.init(id: "clue", label: "Personal hint", content: .words(clue), initiallySelected: false))
        }
        self.parts = parts
    }

    struct Package {
        let operation: String
        let noteName: String
        let markdown: String
        let files: [VaultOriginal]
    }

    func package(ids: Set<String>, vault: String, library: String) throws -> Package {
        let chosen = parts.filter { ids.contains($0.id) }
        guard !chosen.isEmpty else { throw LocalFailure("Select content from this record to archive.") }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
        func quoted(_ text: String) throws -> String { String(decoding: try encoder.encode(text), as: UTF8.self) }
        var body: [String] = [], originals: [VaultOriginal] = []
        var fingerprint: [[String]] = [
            [library, vault, record.kind, record.id, record.capturedAt, record.source]
        ]
        var title: String?
        for (index, part) in chosen.enumerated() {
            switch part.content {
            case .words(let value):
                if title == nil { title = value.components(separatedBy: .newlines).first }
                body += ["## " + part.label, "", value, ""]
                fingerprint.append([part.id, part.label, KnowledgeVaultWriter.hash(Data(value.utf8))])
            case .link(let value):
                body += ["## URL", "", value, ""]
                fingerprint.append([part.id, part.label, value])
                if title == nil { title = URL(string: value)?.host }
            case .file(let original, let expectedDigest):
                let actual = try KnowledgeVaultWriter.hashFile(original)
                if let expectedDigest, actual != expectedDigest { throw LocalFailure("The selected file has changed since you saved it.") }
                let size = try original.resourceValues(forKeys: [.fileSizeKey]).fileSize
                let path = "attachments/\(index + 1)-" + KnowledgeVaultWriter.safeLeaf(part.label)
                originals.append(.init(path: path, digest: actual, size: size, source: original))
                body += ["## Attachments", "", KnowledgeVaultWriter.markdownLink(label: part.label, path: path), ""]
                fingerprint.append([part.id, part.label, actual])
                if title == nil { title = part.label }
            }
        }
        let digest = KnowledgeVaultWriter.hash(try encoder.encode(fingerprint))
        let hex = Array(digest.prefix(32))
        let segments = [String(hex[0..<8]), String(hex[8..<12]), String(hex[12..<16]), String(hex[16..<20]), String(hex[20..<32])]
        let operation = segments.joined(separator: "-")
        let name = KnowledgeVaultWriter.safeLeaf(title ?? "Jianxiang note")
        let front = try ["---", "jianxiang_record: " + quoted(record.kind + ":" + record.id),
                         "jianxiang_version: " + quoted(digest), "captured: " + quoted(record.capturedAt),
                         "source: " + quoted(record.source), "---", "", "# " + name, ""]
        return .init(operation: operation, noteName: name + ".md", markdown: (front + body).joined(separator: "\n"), files: originals)
    }
}
