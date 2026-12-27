import Foundation

enum MediaFilter: String, CaseIterable, Identifiable {
    case all = "All", text = "Text", link = "Link", image = "Image", document = "Document", mixed = "Mixed"
    var id: String { rawValue }
}

enum DateFilter: String, CaseIterable, Identifiable {
    case all = "Any time", today = "Today", week = "Last 7 days", month = "Last 30 days"
    var id: String { rawValue }
    var since: Date? {
        switch self {
        case .all: return nil
        case .today: return Calendar.current.startOfDay(for: Date())
        case .week: return Date().addingTimeInterval(-7 * 86400)
        case .month: return Date().addingTimeInterval(-30 * 86400)
        }
    }
}

struct LibrarySelection {
    var query = ""
    var knowledge = false
    var starsOnly = false
    var pendingOnly = false
    var media: MediaFilter = .all
    var date: DateFilter = .all
    var collection = "all"
    var classification = ""

    var activeQuery: String { query.trimmingCharacters(in:.whitespacesAndNewlines) }
    var hasFilters: Bool {
        starsOnly || pendingOnly || media != .all || date != .all || collection != "all" || !classification.isEmpty
    }

    func noMatches(resultCount: Int) -> Bool { resultCount == 0 && !activeQuery.isEmpty }

    mutating func clearSearch() { query = "" }
    mutating func clearFilters() { self = LibrarySelection(query:query,knowledge:knowledge) }

    func includes(_ row: LibraryRow, category: String?, since: Date?) -> Bool {
        (classification.isEmpty || classification == category)
            && (!starsOnly || row.starred)
            && (!pendingOnly || row.category == .pending)
            && (media == .all || row.media.contains(media.rawValue))
            && (since.map { (row.captured ?? .distantPast) >= $0 } ?? true)
            && (collection == "all" || row.collections.contains(collection))
    }
}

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
    private var isSearchResult = false

    func forSearchResult() -> Self {
        var result = self
        result.isSearchResult = true
        return result
    }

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

    fileprivate func fields(containing hit: LocalSearchField) -> [LocalSearchField] {
        guard !hit.value.isEmpty else { return [] }
        return searchFields.filter {
            $0.label == hit.label && $0.partID == hit.partID && $0.value.contains(hit.value)
        }
    }

    func locate(_ hit: LocalSearchField) -> LocalSearchField? {
        uniqueField(containing:hit.value,among:fields(containing:hit))
    }

    func sourceFile(for field: LocalSearchField) -> SourceFile? {
        guard let id = field.partID, !id.isEmpty else { return nil }
        let files = sources.filter { $0.id == id }
        guard files.count == 1, let file = files.first else { return nil }
        if file.url.isFileURL {
            guard record.kind != "item" || parts.filter({ $0.id == id }).count == 1,
                  let info = try? file.url.resourceValues(forKeys:[.isRegularFileKey,.isReadableKey,.isSymbolicLinkKey]),
                  info.isRegularFile == true, info.isReadable == true, info.isSymbolicLink != true else { return nil }
        }
        return file
    }

    // A historical quotation is a snapshot. Never silently retarget it to a
    // different attachment or jump to the first of multiple occurrences.
    func locate(_ evidence: Evidence) -> LocalSearchField? {
        guard evidence.id == id, !evidence.passage.isEmpty else { return nil }
        let matches = note.passages.filter { field in
            if let label = evidence.field, field.label != label { return false }
            if evidence.field != nil || evidence.partID != nil {
                guard field.partID == evidence.partID else { return false }
            }
            return field.value.contains(evidence.passage)
        }
        return uniqueField(containing:evidence.passage,among:matches)
    }

    fileprivate func uniqueField(containing excerpt: String, among matches: [LocalSearchField]) -> LocalSearchField? {
        guard matches.count == 1, let field = matches.first, field.uniqueRange(of:excerpt) != nil else { return nil }
        return field
    }
}

struct SavedPassage {
    let field: LocalSearchField
    let file: SourceFile?
    let range: NSRange?
    let repeated: Bool

    init(row: LibraryRow, hit: LocalSearchField, located: LocalSearchField) {
        field = located
        file = row.sourceFile(for:located)
        range = located.contextRange(for:hit)
        repeated = false
    }

    fileprivate init(repeated field: LocalSearchField, file: SourceFile) {
        self.field = field
        self.file = file
        range = nil
        repeated = true
    }
}

// Resolve navigation from the current library. A repeated excerpt can establish
// that the hit still exists without establishing a position within its source.
struct NoteInspection {
    struct OtherMatch {
        let hit: LocalSearchField
        let passage: SavedPassage
    }

    let row: LibraryRow
    let passage: SavedPassage?
    let others: [OtherMatch]
    let detailPart: String?

    init?(noteID: String, in rows: [LibraryRow], part: String? = nil,
          hit: LocalSearchField? = nil, evidence: Evidence? = nil) {
        guard let current = rows.first(where:{ $0.id == noteID }) else { return nil }
        row = current
        guard let hit, evidence == nil else {
            passage = nil
            others = []
            if let evidence { detailPart = current.locate(evidence)?.partID }
            else { detailPart = part }
            return
        }
        let matches = part == nil || part == hit.partID ? current.fields(containing:hit) : []
        let located = current.uniqueField(containing:hit.value,among:matches)
        detailPart = located?.partID
        // A current Library hit can identify one saved source even when its
        // words repeat. Never apply this fallback to metadata or Ask history.
        if let located {
            passage = SavedPassage(row:current,hit:hit,located:located)
        } else if matches.count == 1, let field = matches.first,
           let term = hit.matched, !term.isEmpty, hit.value.contains(term),
           current.note.passages.contains(field), let file = current.sourceFile(for:field) {
            passage = SavedPassage(repeated:field,file:file)
        } else {
            passage = nil
        }
        guard !matches.isEmpty, let term = hit.matched, !term.isEmpty else {
            others = []
            return
        }

        var seen = Set([hit.partID])
        others = current.note.passages.compactMap { field in
            guard !seen.contains(field.partID),
                  let range = RecallQuery.locate(term,in:field.value) else { return nil }
            let other = field.snippet(range,limit:108)
            guard let saved = current.locate(other) else { return nil }
            seen.insert(field.partID)
            return OtherMatch(hit:other,passage:SavedPassage(row:current,hit:other,located:saved))
        }
    }
}

extension LocalSearchField {
    func uniqueRange(of excerpt: String) -> Range<String.Index>? {
        uniqueRange(of:excerpt,within:value.startIndex..<value.endIndex)
    }

    private func uniqueRange(of excerpt: String, within scope: Range<String.Index>) -> Range<String.Index>? {
        guard !excerpt.isEmpty, let first = value.range(of:excerpt,range:scope) else { return nil }
        // Advance from the start so overlapping copies also count.
        let next = value.unicodeScalars.index(after:first.lowerBound)
        if next >= scope.upperBound { return first }
        guard value.range(of:excerpt,range:next..<scope.upperBound) == nil else { return nil }
        return first
    }

    func contextRange(for hit: LocalSearchField) -> NSRange? {
        guard value != hit.value, let quote = uniqueRange(of:hit.value) else { return nil }
        let match = hit.matched.flatMap { uniqueRange(of:$0,within:quote) } ?? quote
        return NSRange(match,in:value)
    }
}

extension SourceFile {
    var livePageURL: URL? {
        guard kind == "Link", url.host != nil, ["http","https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        return url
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
    var sourceCoverage: String? {
        var hints = [String]()
        if copy.loadIssue != nil { hints.append("Saved source text unavailable") }
        else if textOnly { hints.append("Based on your note only") }
        else if unread && partial == nil { hints.append("Unread sources") }
        if !copy.errors.isEmpty { hints.append("Check failed sources") }
        if sources.count > 1 && !copy.supplement.isEmpty { hints.append("Earlier text is attached to the whole note") }
        else if copy.ordered.isEmpty && !copy.addedText.isEmpty { hints.append("Based on added text") }
        if let partial { hints.append(partial) }
        if copy.ordered.contains(where:{ $0.clipped }) { hints.append("Partial extraction") }
        return hints.isEmpty ? nil : hints.joined(separator:" · ")
    }
    var noteAnalysisLimit: String? {
        guard note.text.utf8.count > 12000, note.text.prefix(12001).count > 12000 else { return nil }
        return "AI note analysis uses the first 12,000 characters. Local search can find later saved text."
    }
    var coverage: String? {
        if isSearchResult { return sourceCoverage }
        let details = [sourceCoverage, noteAnalysisLimit].compactMap { $0 }
        return details.isEmpty ? nil : details.joined(separator:"\n")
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
