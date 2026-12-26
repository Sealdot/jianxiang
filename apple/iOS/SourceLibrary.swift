import Foundation

struct LibraryRow: Identifiable {
    let record: LocalRecord
    let parts: [ItemPart]
    let sources: [SourceFile]
    let savedCopy: SourceCopy
    let copy: SourceCopy
    let title: String
    let category: TimelineKind
    let starred: Bool
    let caption: String
    let media: Set<String>
    let captured: Date?
    let collections: [String]
    let note: NoteInput
    let searchFields: [LocalSearchField]
    var id: String { record.id }

    static func category(_ kind: String) -> String {
        switch kind {
        case "thought", "text": return "Text"
        case "link": return "Link"
        case "image": return "Image"
        case "pdf", "file": return "Document"
        default: return "Source"
        }
    }

    static func instant(_ stamp: String) -> Date? {
        (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(stamp))
            ?? (try? Date.ISO8601FormatStyle().parse(stamp))
    }

    private static func basis(for record: LocalRecord, parts: [ItemPart]) -> String {
        if record.kind != "item" {
            if let url = record.url { return url }
            if let text = record.text { return String(text.prefix(80)) }
            return record.filename ?? "Saved item"
        }
        for part in parts where part.kind == "text" {
            if let text = part.text?.trimmingCharacters(in: .whitespacesAndNewlines),
               !text.isEmpty {
                return String(text.prefix(80))
            }
        }
        for part in parts where part.kind == "link" {
            if let url = part.url { return url }
        }
        return parts.first?.filename ?? "Mixed note"
    }

    private static func sidecarText(_ store: LocalStore, _ record: LocalRecord,
                                    _ partID: String, _ prefix: String) -> String? {
        try? String(contentsOf: store.file(record, prefix + partID + ".txt"), encoding: .utf8)
    }

    init(record: LocalRecord, store: LocalStore) {
        self.record = record
        let manifest: [ItemPart] = record.kind == "item"
            ? (try? store.itemManifest(record)) ?? [] : []
        parts = manifest
        var media = Set<String>()
        if manifest.isEmpty {
            media.insert(Self.category(record.kind))
        } else {
            for part in manifest { media.insert(Self.category(part.kind)) }
            if manifest.count > 1 { media.insert("Mixed") }
        }
        sources = SourceFile.files(record,manifest,store)
        if sources.contains(where: { $0.kind=="Link" }) { media.insert("Link") }
        self.media = media
        captured = Self.instant(record.capturedAt)
        collections = NativeLibrary.collections(record, store: store)
        let fact = TimelineFact(record, store: store, parts: manifest)
        let state = (try? TimelineState.read(store,record.id)) ?? TimelineState()
        category = state.category(fact)
        starred = state.starred
        savedCopy = sources.isEmpty ? SourceCopy() : SourceCopy.read(record.id,in:store)
        copy = savedCopy.reconciled(with: sources)
        title = copy.title ?? fact.displayTitle(state.synced?.summary)
        let raw = Self.basis(for: record, parts: manifest)
        caption = raw.contains(title) ? "" : raw
        var fields: [LocalSearchField] = []
        func index(_ label: String, _ value: String?, part: String? = nil) {
            if let value, !value.isEmpty { fields.append(.init(label: label, value: value, partID: part)) }
        }
        // Keep the 4.2 analysis text byte-for-byte identical. Additional OCR
        // sidecars can be searched locally without extending that payload.
        for part in manifest where part.kind == "text" {
            index("Original text", part.text, part: part.id)
        }
        let original = fields.map(\.value).joined(separator:"\n")
        if original.isEmpty { index("Original text", record.text) }
        index("Added text", copy.supplement, part:sources.count == 1 ? sources.first?.id : nil)
        for id in copy.addedIDs { index("Added text", copy.additions?[id], part:id) }
        for id in copy.order {
            guard let page = copy.pages[id] else { continue }
            index(copy.confirmed?.contains(id) == true ? "Confirmed import" : page.kind, page.savedText, part:id)
        }
        for part in manifest {
            index("Recognized text", Self.sidecarText(store, record, part.id, "ocr-"), part: part.id)
        }
        let legacyID = record.kind == "item" ? nil : "legacy"
        index("Recognized text", store.recognized(record)?.text, part:legacyID)
        let content = [original.isEmpty ? (record.text ?? "") : original, copy.text].filter { !$0.isEmpty }.joined(separator:"\n\n")
        note = NoteInput(id:record.id, date:captured, title:title, text:content, fields:fields)
        for part in manifest {
            index("Link", part.url, part:part.id)
            index("File name", part.filename, part:part.id)
            index("Suggested title", Self.sidecarText(store, record, part.id, "candidate-"), part:part.id)
        }
        index("Link", record.url, part:legacyID)
        index("File name", record.filename, part:legacyID)
        index("Title", title)
        index("Category", category.label)
        index("Book title", store.confirmedTitle(record))
        index("Source", record.source)
        index("Clue", try? store.clueOperations(record).last?.changes["clue"])
        collections.forEach { index("Collection", $0) }
        NativeLibrary.annotations(record, store: store).forEach { index("Tags and description", $0) }
        searchFields = fields
    }

    func match(_ query: String) -> LocalSearchField? {
        RecallQuery(query).hit(in: searchFields)
    }

    func originLabel(_ field: LocalSearchField) -> String {
        guard let id = field.partID else { return field.label }
        if let index = sources.firstIndex(where: { $0.id == id }) {
            let file = sources[index]
            let name = file.kind == "Link" ? file.url.host : parts.first { $0.id == id }?.filename ?? record.filename
            let place = sources.count > 1 ? "\(file.kind) \(index+1)" : file.kind
            let type = field.label == "Image text" ? "OCR" : field.label
            return [place,type == file.kind ? nil : type,name].compactMap { $0 }.joined(separator:" · ")
        }
        if let part = parts.firstIndex(where: { $0.id == id }) { return "\(field.label) · Part \(part+1)" }
        return field.label + " · Saved copy"
    }

    func otherMatches(for hit: LocalSearchField) -> [LocalSearchField] {
        guard let term=hit.matched else { return [] }
        var ids=Set([hit.partID])
        return note.passages.compactMap { field in
            guard !ids.contains(field.partID), let range=RecallQuery.locate(term,in:field.value) else { return nil }
            ids.insert(field.partID)
            return field.snippet(range,limit:108)
        }
    }

    // A historical quotation is a snapshot. Never silently retarget it to a
    // different attachment containing the same words.
    func locate(_ evidence: Evidence) -> LocalSearchField? {
        guard evidence.id == id, !evidence.passage.isEmpty else { return nil }
        let matches = note.passages.filter { field in
            if let label = evidence.field, (field.label != label || field.partID != evidence.partID) { return false }
            return field.value.contains(evidence.passage)
        }
        guard matches.count == 1 else { return nil }
        return matches.first
    }
}

extension LibraryRow {
    var originalText:String {
        let text = parts.filter { $0.kind == "text" }.compactMap(\.text).joined(separator:"\n")
        return text.isEmpty ? (record.text ?? "") : text
    }
    func addition(for file: SourceFile) -> String? {
        if let text = copy.additions?[file.id] { return text }
        return sources.count == 1 && !copy.supplement.isEmpty ? copy.supplement : nil
    }
    func hasText(_ file: SourceFile) -> Bool {
        addition(for: file) != nil || copy.pages[file.id] != nil
    }
    func needsReading(_ file: SourceFile) -> Bool {
        !hasText(file) || copy.errors[file.id] != nil
    }
    var unread: Bool {
        copy.loadIssue == nil && sources.contains { !hasText($0) && copy.errors[$0.id] == nil }
    }
    var needsLinkReading: Bool { linkFiles.contains(where: needsReading) }
    var localFiles: [SourceFile] { sources.filter { $0.kind != "Link" } }
    var textOnly: Bool { !sources.isEmpty && copy.text.isEmpty && !originalText.isEmpty }
    private var partial: String? {
        let count = sources.filter(hasText).count
        return count > 0 && count < sources.count ? "Partly read · \(count) of \(sources.count) sources" : nil
    }
    var coverage: String? {
        var hints = [String]()
        if copy.loadIssue != nil { hints.append("Saved source text unavailable") }
        else if textOnly { hints.append("Based on your note only") }
        else if unread && partial == nil { hints.append("Unread sources") }
        if !copy.errors.isEmpty { hints.append("Check failed sources") }
        if sources.count > 1 && !copy.supplement.isEmpty { hints.append("Earlier text is attached to the whole note") }
        else if copy.ordered.isEmpty && !copy.addedText.isEmpty { hints.append("Based on added text") }
        if let partial { hints.append(partial) }
        if copy.ordered.contains(where:{ $0.clipped }) { hints.append("Partial extraction") }
        if note.text.utf8.count > 12000 && note.text.prefix(12001).count > 12000 { hints.append("AI analysis covers only the first 12,000 characters") }
        return hints.isEmpty ? nil : hints.joined(separator:" · ")
    }
    var sourceLabel: String {
        if copy.loadIssue != nil { return "Check saved text" }
        if let partial { return partial }
        if copy.warning != nil {
            if sources.count == 1, let id = sources.first?.id {
                if copy.problems?[id] == .verification { return "Needs verification" }
                if copy.problems?[id] == .unavailable { return "Article unavailable" }
            }
            return copy.text.isEmpty ? "Needs text" : "Review sources"
        }
        if unread { return !linkFiles.isEmpty ? "Link saved · not read" : "Saved · not read" }
        if !copy.addedText.isEmpty { return "Added text" }
        return copy.ordered.first?.kind ?? "Saved"
    }
    var origin:String {
        linkFiles.first?.url.host ?? sources.first?.kind ?? ""
    }
    var linkFiles:[SourceFile] { sources.filter { $0.kind=="Link" } }
    var refreshableLinks:[SourceFile] {
        guard copy.loadIssue == nil else { return [] }
        return linkFiles.filter { file in
            let issue = copy.problems?[file.id]
            return addition(for: file) == nil && issue != .verification && issue != .unavailable && copy.confirmed?.contains(file.id) != true
        }
    }
    var importLinks:[SourceFile] {
        guard copy.loadIssue == nil else { return [] }
        return linkFiles.filter { file in
            addition(for: file) == nil && copy.errors[file.id] != nil && copy.problems?[file.id] != .unavailable &&
            WeChatPage.identity(file.url) != nil
        }
    }
    var hasSavedLink: Bool { linkFiles.contains(where: hasText) }
    var canProcessLinks: Bool {
        !refreshableLinks.isEmpty || (!linkFiles.isEmpty && !needsLinkReading && hasSavedLink && copy.loadIssue == nil)
    }
}
