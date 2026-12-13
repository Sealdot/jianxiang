import Foundation
import UniformTypeIdentifiers
import ImageIO
#if canImport(UIKit)
import UIKit
#endif

// Shared between the share extension, the in-app pickers and the controlled
// payload probes. Every real provider contributes exactly one part at the
// representation closest to its source; nothing is silently dropped or merged.
enum ShareImport {
    // Payloads collected before the person confirms the save. Original bytes
    // are copied inside the provider callback into `directory` (a hidden
    // ".staging-*" sibling of the records) so an interrupted share leaves no
    // half-visible record and the store's sweeper can reclaim leftovers.
    struct Stage {
        let directory: URL
        // Both ids are fixed when the preview appears, so a retried save
        // republishes the identical record and note part instead of duplicating.
        let recordID: String
        let notePartID: String
        var drafts: [ItemPartDraft]
        func cleanup() { try? FileManager.default.removeItem(at: directory) }
    }

    private static let opaqueTypes: Set<String> = [
        UTType.item.identifier, UTType.content.identifier, UTType.data.identifier,
    ]

    static func newPartID() -> String { UUID().uuidString.lowercased() }

    // Per provider pick a single registered type, ranked by fidelity to the
    // source: concrete file bytes, original image bytes, a web URL, a file
    // reference, real text, any other declared type, then an opaque blob.
    static func chosenType(_ provider: NSItemProvider) -> String? {
        let ids = provider.registeredTypeIdentifiers
        func first(_ ok: (UTType) -> Bool) -> String? { ids.first { UTType($0).map(ok) ?? false } }
        if let id = first({ $0.conforms(to: .pdf) }) { return id }
        if let id = first({ $0.conforms(to: .image) }) { return id }
        if ids.contains(UTType.url.identifier) { return UTType.url.identifier }
        if ids.contains("public.file-url") { return "public.file-url" }
        if let id = first({ $0.conforms(to: .data) && !$0.conforms(to: .text)
                              && !opaqueTypes.contains($0.identifier) }) { return id }
        if let id = first({ $0.conforms(to: .text) }) { return id }
        if let id = ids.first(where: { !opaqueTypes.contains($0) }) { return id }
        if let id = first({ _ in true }) { return id }
        // Providers without a declared type list still get a chance by capability.
        for type in [UTType.pdf, .image, .url, .plainText, .data]
        where provider.hasItemConformingToTypeIdentifier(type.identifier) {
            return type.identifier
        }
        return nil
    }

    static func stage(_ items: [NSExtensionItem], store: LocalStore) async throws -> Stage {
        let directory = store.root.appendingPathComponent(
            ".staging-share-" + UUID().uuidString.lowercased(), isDirectory: true)
        do {
            return Stage(directory: directory, recordID: newPartID(), notePartID: newPartID(),
                         drafts: try await collect(items, staging: directory))
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    // One part per provider across every extension item, then the item's own
    // attributedContentText when it is not a repeat of a representation the same
    // item already gave. Dedupe never crosses item boundaries: identical text or
    // links offered by a different extension item are real separate content.
    static func collect(_ items: [NSExtensionItem], staging: URL) async throws -> [ItemPartDraft] {
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        var drafts: [ItemPartDraft] = []
        func append(_ part: ItemPart, file: URL?) {
            var draft = ItemPartDraft(part: part, file: file)
            draft.part.position = drafts.count
            drafts.append(draft)
        }
        for item in items {
            var itemText = Set<String>()
            var itemLinks = Set<String>()
            for provider in item.attachments ?? [] {
                guard let identifier = chosenType(provider),
                      let loaded = try await load(provider, identifier: identifier, staging: staging)
                else { throw LocalFailure("Cannot read a shared item. Return to the source app and select it again.") }
                switch loaded.part.kind {
                case "text":
                    if let text = loaded.part.text { itemText.insert(text) }
                case "link":
                    if let url = loaded.part.url { itemLinks.insert(url) }
                default: break
                }
                append(loaded.part, file: loaded.file)
            }
            if let text = item.attributedContentText?.string,
               !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if let url = bareLink(text) {
                    if itemLinks.insert(url.absoluteString).inserted {
                        append(ItemPart(id: newPartID(), kind: "link", position: 0, url: url.absoluteString), file: nil)
                    }
                } else if itemText.insert(text).inserted {
                    append(ItemPart(id: newPartID(), kind: "text", position: 0, text: text), file: nil)
                }
            }
        }
        guard !drafts.isEmpty else { throw LocalFailure("Nothing to save.") }
        guard drafts.count <= 40 else { throw LocalFailure("Share up to 40 items at a time.") }
        return drafts
    }

    static func bareLink(_ text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.contains(where: { $0.isWhitespace }),
              let url = URL(string: trimmed),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host != nil, url.user == nil, url.password == nil else { return nil }
        return url
    }

    private static func sanitizedName(_ proposed: String, fallback: String) -> String {
        let last = (proposed as NSString).lastPathComponent
        let cleaned = last.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !["", ".", ".."].contains(cleaned) else { return fallback }
        return String(cleaned.prefix(120))
    }

    // Public single-provider entry used by the in-app pickers (PhotosPickerItem
    // exposes its backing provider so the same closest-type rules apply).
    static func draft(_ provider: NSItemProvider, staging: URL) async throws -> ItemPartDraft? {
        guard let identifier = chosenType(provider) else { return nil }
        return try await load(provider, identifier: identifier, staging: staging)
    }

    private static func load(_ provider: NSItemProvider, identifier: String,
                             staging: URL) async throws -> ItemPartDraft? {
        let type = UTType(identifier)
        if identifier == UTType.url.identifier || identifier == "public.file-url" {
            return try await loadLink(provider, identifier: identifier, staging: staging)
        }
        if let type, type.conforms(to: .text) {
            return try await loadText(provider, identifier: identifier, staging: staging)
        }
        return try await loadFile(provider, identifier: identifier, type: type, staging: staging)
    }

    // loadFileRepresentation must be consumed inside the callback: the provider's
    // URL is revoked as soon as it returns, so the bytes are staged immediately.
    private static func copyInsideCallback(_ provider: NSItemProvider, identifier: String,
                                           staging: URL, partID: String,
                                           suggested: String?) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            provider.loadFileRepresentation(forTypeIdentifier: identifier) { url, error in
                do {
                    guard let url else { throw error ?? LocalFailure("The source app did not provide a readable file.") }
                    let name = sanitizedName(suggested ?? url.lastPathComponent, fallback: partID)
                    let staged = staging.appendingPathComponent(partID + "-" + name)
                    try FileManager.default.copyItem(at: url, to: staged)
                    continuation.resume(returning: staged)
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    private static func copyToStaging(_ url: URL, staging: URL, partID: String,
                                      suggested: String?) throws -> URL {
        let name = sanitizedName(suggested ?? url.lastPathComponent, fallback: partID)
        let staged = staging.appendingPathComponent(partID + "-" + name)
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        try FileManager.default.copyItem(at: url, to: staged)
        return staged
    }

    private static func filePart(_ partID: String, kind: String, file: URL,
                                 filename: String, mime: String?) -> ItemPartDraft {
        ItemPartDraft(part: ItemPart(id: partID, kind: kind, position: 0,
                                   filename: filename, mime: mime), file: file)
    }

    private static func loadFile(_ provider: NSItemProvider, identifier: String,
                                 type: UTType?, staging: URL) async throws -> ItemPartDraft? {
        let partID = newPartID()
        let suggested = provider.suggestedName
        var staged: URL
        do {
            staged = try await copyInsideCallback(provider, identifier: identifier,
                                                  staging: staging, partID: partID,
                                                  suggested: suggested)
        } catch {
            // Some sources only materialize image/data items through loadItem.
            guard let item = try await loadItem(provider, identifier: identifier, staging: staging) else { throw error }
            if let url = item as? URL, url.isFileURL {
                staged = try copyToStaging(url, staging: staging, partID: partID, suggested: suggested)
            } else if let data = item as? Data {
                let name = sanitizedName(suggested ?? (partID + ".bin"), fallback: partID + ".bin")
                staged = staging.appendingPathComponent(partID + "-" + name)
                try data.write(to: staged, options: .atomic)
            } else if let rendered = try stagePixelCopy(item, staging: staging, partID: partID,
                                                        suggested: suggested) {
                staged = rendered
            } else { throw error }
        }
        let filename = String(staged.lastPathComponent.dropFirst(partID.count + 1))
        if let type, type.conforms(to: .image) {
            var real = type
            if let source = CGImageSourceCreateWithURL(staged as CFURL, nil),
               let cfType = CGImageSourceGetType(source),
               let detected = UTType(cfType as String) {
                real = detected
            }
            guard let mime = real.preferredMIMEType else { throw LocalFailure("Unknown image format.") }
            return filePart(partID, kind: "image", file: staged, filename: filename, mime: mime)
        }
        let kind = type?.conforms(to: .pdf) == true ? "pdf" : "file"
        let mime = type?.preferredMIMEType
            ?? UTType(filenameExtension: (filename as NSString).pathExtension)?.preferredMIMEType
            ?? "application/octet-stream"
        return filePart(partID, kind: kind, file: staged, filename: filename, mime: mime)
    }

    // Only a host-rendered UIImage may be materialized this way. Its filename is
    // marked as a pixel copy, so nothing ever mistakes it for the original bytes.
    private static func stagePixelCopy(_ item: Any, staging: URL, partID: String,
                                       suggested: String?) throws -> URL? {
        #if canImport(UIKit)
        guard let image = item as? UIImage, let data = image.pngData() else { return nil }
        let base = sanitizedName(suggested ?? partID, fallback: partID)
        let stem = base.hasSuffix(".png") ? String(base.dropLast(4)) : base
        let staged = staging.appendingPathComponent(partID + "-" + stem + "-source.png")
        try data.write(to: staged, options: .atomic)
        return staged
        #else
        return nil
        #endif
    }

    private static func loadItem(_ provider: NSItemProvider, identifier: String, staging: URL) async throws -> Any? {
        try await withCheckedThrowingContinuation { continuation in
            provider.loadItem(forTypeIdentifier: identifier) { value, error in
                if let error { continuation.resume(throwing: error); return }
                let url: URL?
                if identifier == UTType.url.identifier || identifier == "public.file-url" {
                    url = urlFrom(value)
                } else { url = value as? URL }
                guard let url, url.isFileURL else { continuation.resume(returning: value); return }
                do {
                    let directory = staging.appendingPathComponent(".provider-" + newPartID(), isDirectory: true)
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
                    let name = sanitizedName(url.lastPathComponent, fallback: "Original")
                    let copy = directory.appendingPathComponent(name)
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    try FileManager.default.copyItem(at: url, to: copy)
                    continuation.resume(returning: copy)
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    // Text keeps its whitespace and line breaks byte for byte; a string that is
    // exactly one web address still lands as a link part.
    private static func loadText(_ provider: NSItemProvider, identifier: String,
                                 staging: URL) async throws -> ItemPartDraft? {
        var value: Any?
        do { value = try await loadItem(provider, identifier: identifier, staging: staging) }
        catch {
            // A text type that exists only as a file keeps its bytes and name.
            let partID = newPartID()
            let staged = try await copyInsideCallback(provider, identifier: identifier,
                                                    staging: staging, partID: partID,
                                                    suggested: provider.suggestedName)
            return filePart(partID, kind: "file", file: staged,
                            filename: String(staged.lastPathComponent.dropFirst(partID.count + 1)),
                            mime: "text/plain")
        }
        var text: String?
        switch value {
        case let string as String: text = string
        case let string as NSString: text = string as String
        case let attributed as NSAttributedString: text = attributed.string
        case let data as Data: text = String(data: data, encoding: .utf8)
        case let url as URL:
            if url.isFileURL {
                let partID = newPartID()
                let staged = try copyToStaging(url, staging: staging, partID: partID,
                                               suggested: provider.suggestedName)
                return filePart(partID, kind: "file", file: staged,
                                filename: staged.lastPathComponent
                                    .replacingOccurrences(of: partID + "-", with: ""),
                                mime: "text/plain")
            }
            if let link = linkURL(url) {
                return ItemPartDraft(part: ItemPart(id: newPartID(), kind: "link", position: 0,
                                                    url: link.absoluteString), file: nil)
            }
            return nil
        default: text = nil
        }
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        if let link = bareLink(text) {
            return ItemPartDraft(part: ItemPart(id: newPartID(), kind: "link", position: 0,
                                                url: link.absoluteString), file: nil)
        }
        return ItemPartDraft(part: ItemPart(id: newPartID(), kind: "text", position: 0,
                                            text: text), file: nil)
    }

    private static func linkURL(_ url: URL) -> URL? {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host != nil, url.user == nil, url.password == nil else { return nil }
        return url
    }

    // A URL may arrive as a structured object or as a small file (.webloc or a
    // plain text address). The file variant is copied inside the provider
    // callback and parsed; unparseable bytes stay with the record as a file part.
    private static func loadLink(_ provider: NSItemProvider, identifier: String,
                                 staging: URL) async throws -> ItemPartDraft? {
        let partID = newPartID()
        if identifier == UTType.url.identifier, provider.canLoadObject(ofClass: NSURL.self) {
            let raw: URL? = await withCheckedContinuation { continuation in
                _ = provider.loadObject(ofClass: NSURL.self) { object, _ in
                    continuation.resume(returning: (object as? NSURL).flatMap { linkURL($0 as URL) })
                }
            }
            if let raw {
                return ItemPartDraft(part: ItemPart(id: partID, kind: "link", position: 0,
                                                    url: raw.absoluteString), file: nil)
            }
        }
        if let value = try? await loadItem(provider, identifier: identifier, staging: staging), let url = urlFrom(value) {
            if let link = linkURL(url) {
                return ItemPartDraft(part: ItemPart(id: partID, kind: "link", position: 0,
                                                    url: link.absoluteString), file: nil)
            }
            if url.isFileURL {
                let staged = try copyToStaging(url, staging: staging, partID: partID,
                                               suggested: provider.suggestedName)
                if let link = parseURLFile(staged) {
                    return ItemPartDraft(part: ItemPart(id: partID, kind: "link", position: 0,
                                                        url: link.absoluteString), file: nil)
                }
                return filePart(partID, kind: "file", file: staged,
                                filename: String(staged.lastPathComponent.dropFirst(partID.count + 1)),
                                mime: mimeOf(staged))
            }
        }
        guard identifier != "public.file-url" else { return nil }
        let staged = try await copyInsideCallback(provider, identifier: identifier,
                                                  staging: staging, partID: partID,
                                                  suggested: provider.suggestedName)
        if let link = parseURLFile(staged) {
            return ItemPartDraft(part: ItemPart(id: partID, kind: "link", position: 0,
                                                url: link.absoluteString), file: nil)
        }
        return filePart(partID, kind: "file", file: staged,
                        filename: String(staged.lastPathComponent.dropFirst(partID.count + 1)),
                        mime: mimeOf(staged))
    }

    private static func urlFrom(_ value: Any?) -> URL? {
        switch value {
        case let url as URL: return url
        case let url as NSURL: return url as URL
        case let text as String: return URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines))
        case let data as Data:
            return String(data: data, encoding: .utf8)
                .flatMap { URL(string: $0.trimmingCharacters(in: .whitespacesAndNewlines)) }
                ?? URL(dataRepresentation: data, relativeTo: nil)
        default: return nil
        }
    }

    private static func parseURLFile(_ file: URL) -> URL? {
        guard let data = try? Data(contentsOf: file, options: .mappedIfSafe), data.count <= 1_000_000 else { return nil }
        if let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) {
            let raw = (plist as? [String: Any])?["URL"] as? String ?? (plist as? [Any])?.first as? String
            if let raw, let url = URL(string: raw).flatMap(linkURL) { return url }
        }
        return String(data: data, encoding: .utf8).flatMap(bareLink)
    }

    private static func mimeOf(_ file: URL) -> String {
        UTType(filenameExtension: file.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
    }

    // The real product path: every payload — a single photo, one sentence or a
    // mixed share — becomes one unified item under a stable record id. Passing
    // the preview's ids makes a retried save republish identical content; the
    // store validates the resubmission instead of duplicating. A failure throws:
    // callers must never show a success state for a save that did not complete.
    static func save(_ drafts: [ItemPartDraft], note: String,
                     notePartID: String = newPartID(),
                     recordID: String = newPartID(),
                     source: String = "iPhone Share", store: LocalStore) throws -> LocalRecord {
        var all = drafts
        if !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            all.append(ItemPartDraft(
                part: ItemPart(id: notePartID, kind: "text", position: 0, text: note), file: nil))
        }
        for index in all.indices { all[index].part.position = index }
        return try store.item(all, source: source, id: recordID)
    }

    // Historical adapter kept only for the controlled probes. It preserves the
    // R2 record shape a lone payload always produced; no product entry calls it.
    static func receive(_ providers: [NSItemProvider], store: LocalStore) async throws -> LocalRecord {
        let item = NSExtensionItem()
        item.attachments = providers
        let staged = try await stage([item], store: store)
        defer { staged.cleanup() }
        return try saveLegacy(staged.drafts, store: store)
    }

    private static func saveLegacy(_ drafts: [ItemPartDraft], store: LocalStore) throws -> LocalRecord {
        var all = drafts
        for index in all.indices { all[index].part.position = index }
        if all.count == 1, let only = all.first {
            switch only.part.kind {
            case "image" where only.file != nil:
                return try store.image(from: only.file!, mime: only.part.mime ?? "image/jpeg",
                                       name: only.part.filename ?? only.file!.lastPathComponent,
                                       source: "iPhone Share")
            case "link":
                if let url = only.part.url.flatMap({ URL(string: $0) }) {
                    return try store.link(url, source: "iPhone Share")
                }
            case "text":
                if let text = only.part.text {
                    return try store.externalText(text, source: "iPhone Share")
                }
            default: break
            }
        }
        return try store.item(all, source: "iPhone Share")
    }
}
