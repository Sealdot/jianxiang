import SwiftUI
import QuickLook

// Retain the matching field and original part when searching the offline library.
struct LocalSearchField {
    let label: String
    let value: String
    let partID: String?
}

struct LibraryRow: Identifiable {
    let record: LocalRecord
    let parts: [ItemPart]
    let title: String
    let category: TimelineKind
    let starred: Bool
    let caption: String
    let media: Set<String>
    let captured: Date?
    let collections: [String]
    let searchFields: [LocalSearchField]
    var id: String { record.id }

    static func category(_ kind: String) -> String {
        switch kind {
        case "thought", "text": return "Text"
        case "link": return "Link"
        case "image": return "Image"
        case "pdf", "file": return "Document"
        default: return "Record"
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
            return record.filename ?? "Bookmark"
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
        return parts.first?.filename ?? "Multiple parts"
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
        self.media = media
        captured = Self.instant(record.capturedAt)
        collections = NativeLibrary.collections(record, store: store)
        let fact = TimelineFact(record, store: store, parts: manifest)
        let state = (try? TimelineState.read(store,record.id)) ?? TimelineState()
        category = state.category(fact)
        starred = state.starred
        title = state.synced?.summary ?? fact.summary
        let raw = Self.basis(for: record, parts: manifest)
        caption = raw.contains(title) ? "" : raw
        var fields: [LocalSearchField] = []
        func index(_ label: String, _ value: String?, part: String? = nil) {
            if let value, !value.isEmpty { fields.append(.init(label: label, value: value, partID: part)) }
        }
        for part in manifest {
            index("Original text", part.text, part: part.id)
            index("Link", part.url, part: part.id)
            index("Original filename", part.filename, part: part.id)
            index("Recognized text", Self.sidecarText(store, record, part.id, "ocr-"), part: part.id)
            index("Suggested title", Self.sidecarText(store, record, part.id, "candidate-"), part: part.id)
        }
        index("Original text", record.text)
        index("Link", record.url)
        index("Original filename", record.filename)
        index("Recognized text", store.recognized(record)?.text)
        index("Title", title)
        index("Category", category.label)
        index("Confirm book title", store.confirmedTitle(record))
        index("Source", record.source)
        index("Personal hint", try? store.clueOperations(record).last?.changes["clue"])
        collections.forEach { index("Collection", $0) }
        NativeLibrary.annotations(record, store: store).forEach { index("Tags and description", $0) }
        searchFields = fields
    }

    func match(_ query: String) -> LocalSearchField? {
        guard !query.isEmpty else { return nil }
        for field in searchFields {
            guard let range = field.value.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) else { continue }
            let prefix = field.value[..<range.lowerBound].suffix(18)
            let rest = field.value[range.lowerBound...].prefix(max(60, query.count))
            return .init(label: field.label, value: String(prefix) + String(rest), partID: field.partID)
        }
        return nil
    }
}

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

struct FilterBar: View {
    @Binding var media: MediaFilter
    @Binding var date: DateFilter
    var collections: [String] = []
    var collection: Binding<String>? = nil
    var body: some View {
        HStack(spacing: 14) {
            Menu {
                Picker("Type", selection: $media) {
                    ForEach(MediaFilter.allCases) { Text($0.rawValue).tag($0) }
                }
            } label: {
                Label("Type · " + media.rawValue, systemImage: "line.3.horizontal.decrease.circle")
            }.accessibilityIdentifier("filter-media")
            Menu {
                Picker("Date", selection: $date) {
                    ForEach(DateFilter.allCases) { Text($0.rawValue).tag($0) }
                }
            } label: {
                Label("Date · " + date.rawValue, systemImage: "calendar")
            }.accessibilityIdentifier("filter-date")
            if let collection, !collections.isEmpty {
                Menu {
                    Picker("Collection", selection: collection) {
                        Text("All").tag("all")
                        ForEach(collections, id: \.self) { Text($0).tag($0) }
                    }
                } label: {
                    Label("Collection · " + (collection.wrappedValue == "all" ? "All" : collection.wrappedValue),
                          systemImage: "tray.full")
                }.accessibilityIdentifier("filter-collection")
            }
            Spacer()
        }.font(.subheadline)
    }
}

struct NamedStore: Identifiable {
    let name: String
    let store: LocalStore
    var id: String { name }
}

@MainActor
final class Inbox: ObservableObject {
    @Published var rows: [LibraryRow] = []
    @Published var message = ""
    @Published var paired = false
    @Published var mergeSources: [NamedStore] = []
    var store: LocalStore?
    private var auto: AutoSync?
    private var recognizing = false
    init() { reconnect() }
    func reconnect() {
        auto?.stop()
        do { store = try LocalStore.open() }
        catch { store = nil; message = error.localizedDescription }
        paired = Connection.current.identity != nil
        guard let store else { mergeSources = []; rows = []; return }
        mergeSources = others(current: store)
        auto = AutoSync(store: store, didFinish: { [weak self] error in
            self?.message = error ?? ""
            self?.refresh()
        })
        auto?.start()
        refresh()
    }
    // Every queue stays readable: the standalone store plus each bound library,
    // minus whichever one is currently open.
    private func others(current: LocalStore) -> [NamedStore] {
        let root = current.root.standardizedFileURL
        var list: [NamedStore] = []
        if let local = try? LocalStore.standalone(), local.root.standardizedFileURL != root {
            list.append(NamedStore(name: "Standalone library", store: local))
        }
        for (scope, store) in (try? LocalStore.boundLibraries()) ?? []
        where store.root.standardizedFileURL != root {
            list.append(NamedStore(name: "Library · " + scope, store: store))
        }
        return list
    }
    func refresh() {
        guard let store else { return }
        do {
            rows = try store.records().map { LibraryRow(record: $0, store: store) }
                .sorted { ($0.captured ?? .distantPast) > ($1.captured ?? .distantPast) }
        }
        catch { message = error.localizedDescription }
    }
    func resume() {
        refresh()
        kick()
        guard let store, !recognizing else { return }
        // Unified items only fill the per-part sidecars that are still missing;
        // legacy image records keep their own recognition path.
        let waiting = rows.map(\.record).filter {
            $0.kind == "item" || ($0.kind == "image" && store.recognized($0) == nil)
        }
        guard !waiting.isEmpty else { return }
        recognizing = true
        Task {
            await Task.detached(priority: .utility) {
                for record in waiting {
                    if record.kind == "item" {
                        await NativeLibrary.indexImages(record, store: store)
                    } else {
                        _ = try? store.recognizeIfNeeded(record)
                    }
                }
            }.value
            recognizing = false
            refresh()
            kick()
        }
    }
    func kick() { auto?.kick() }
}

@main
struct JianxiangApp: App {
    @StateObject private var inbox = Inbox()
    @Environment(\.scenePhase) private var scenePhase
    @State private var settings = false
    @State private var capture = false
    @State private var starsOnly = false
    @State private var pendingOnly = false
    @State private var showFilters = false
    @State private var remote = false
    @State private var merge = false
    @State private var query = ""
    @State private var media: MediaFilter = .all
    @State private var date: DateFilter = .all
    @State private var collection = "all"

    private var allCollections: [String] {
        Array(Set(inbox.rows.flatMap(\.collections))).sorted()
    }

    private var filtered: [LibraryRow] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return inbox.rows.filter { row in
            if starsOnly && !row.starred { return false }
            if pendingOnly && row.category != .pending { return false }
            if media != .all && !row.media.contains(media.rawValue) { return false }
            if let since = date.since, (row.captured ?? .distantPast) < since { return false }
            if collection != "all" && !row.collections.contains(collection) { return false }
            return needle.isEmpty || row.match(needle) != nil
        }
    }

    private func rowLabel(_ row: LibraryRow, hit: LocalSearchField?) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                if let captured = row.captured {
                    Text(captured, format: .dateTime.month().day().hour().minute())
                        .font(.caption.monospacedDigit())
                }
                if row.starred { Image(systemName: "star.fill").foregroundStyle(.orange).accessibilityLabel("Starred") }
                Spacer()
                TimelineBadge(kind: row.category)
            }.foregroundStyle(.secondary)
            Text(row.title).font(.headline).lineLimit(2)
            if let hit {
                Text(hit.label + " · " + hit.value).font(.callout).foregroundStyle(.secondary).lineLimit(2)
            } else if !row.caption.isEmpty {
                Text(row.caption).font(.callout).foregroundStyle(.secondary).lineLimit(2)
            }
        }.padding(.vertical, 6)
    }

    private var filters: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Toggle(isOn: $starsOnly) { Label("Stars", systemImage: starsOnly ? "star.fill" : "star") }
                    .accessibilityIdentifier("timeline-stars")
                Toggle(isOn: $pendingOnly) { Label("To sort", systemImage: "circle.dotted") }
                    .accessibilityIdentifier("timeline-pending")
                Spacer()
                Button { showFilters.toggle() } label: {
                    Image(systemName: media != .all || date != .all || collection != "all"
                          ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                        .font(.title3)
                }.buttonStyle(.borderless).accessibilityLabel("Filter")
            }.toggleStyle(.button).font(.subheadline)
            if showFilters {
                ScrollView(.horizontal, showsIndicators: false) {
                    FilterBar(media: $media, date: $date, collections: allCollections, collection: $collection)
                }
            }
            if !inbox.message.isEmpty {
                Text(inbox.message).font(.footnote).foregroundStyle(.secondary)
            }
        }.padding(.vertical, 4)
    }

    private var timeline: some View {
        let rows = filtered
        return List {
            filters.listRowSeparator(.hidden)
            if rows.isEmpty {
                if inbox.rows.isEmpty {
                    ContentUnavailableView("Capture your first thought", systemImage: "square.and.pencil",
                        description: Text("Tap + in the upper right or share something to Jianxiang from another app."))
                        .listRowSeparator(.hidden)
                } else {
                    ContentUnavailableView("No matching records", systemImage: "magnifyingglass",
                        description: Text("Try different keywords or clear the filters."))
                        .listRowSeparator(.hidden)
                    Button("Clear search and filters") {
                        query = ""; media = .all; date = .all; collection = "all"
                        starsOnly = false; pendingOnly = false
                    }
                }
            }
            if let store = inbox.store {
                ForEach(rows) { row in
                    let hit = row.match(query.trimmingCharacters(in: .whitespacesAndNewlines))
                    NavigationLink {
                        LocalRecordDetail(store: store, record: row.record, sync: inbox.kick, highlightPartID: hit?.partID)
                            .navigationTitle("Record").navigationBarTitleDisplayMode(.inline)
                            .onDisappear { inbox.refresh() }
                    } label: { rowLabel(row, hit: hit) }
                        .accessibilityIdentifier("capture-" + row.id)
                }
            }
        }.listStyle(.plain)
    }

    private var libraryMenu: some View {
        Menu {
            if inbox.paired {
                Button("Synced and earlier records", systemImage: "books.vertical") { remote = true }
                    .accessibilityIdentifier("remote-library")
            }
            if !inbox.mergeSources.isEmpty {
                Button("Merge local libraries", systemImage: "arrow.triangle.merge") { merge = true }
                    .accessibilityIdentifier("merge-entry")
            }
            Button(inbox.paired ? "Manage library" : "Connect", systemImage: "network") { settings = true }
                .accessibilityIdentifier("connect-entry")
        } label: { Label("Library", systemImage: "ellipsis.circle") }
    }

    var body: some Scene {
        WindowGroup {
            NavigationStack {
                timeline
                    .navigationTitle("Jianxiang")
                    .searchable(text: $query, prompt: "Notes, books, categories, files")
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) { libraryMenu }
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("Quick Capture", systemImage: "plus") { capture = true }
                                .disabled(inbox.store == nil).accessibilityIdentifier("quick-capture")
                        }
                    }
                    .navigationDestination(isPresented: $remote) {
                        if let store = inbox.store {
                            RemoteLibraryView(store: store, synced: { inbox.refresh(); inbox.kick() })
                        }
                    }
                    .navigationDestination(isPresented: $merge) {
                        if let store = inbox.store {
                            MergeView(current: store, sources: inbox.mergeSources,
                                      merged: { inbox.refresh(); inbox.kick() })
                        }
                    }
                    .sheet(isPresented: $capture) {
                        if let store = inbox.store {
                            CaptureSheet(store: store) { _ in
                                inbox.resume()
                            }
                        }
                    }
                    .sheet(isPresented: $settings) {
                        ConnectionForm {
                            query = ""; media = .all; collection = "all"; date = .all
                            starsOnly = false; pendingOnly = false
                            inbox.reconnect(); inbox.resume()
                        }
                    }
                    .onAppear { inbox.resume() }
                    .onChange(of: scenePhase) { _, phase in if phase == .active { inbox.resume() } }
            }.tint(.teal)
        }
    }
}

// Disconnect clears the published pointer and legacy preferences; published
// keychain accounts stay recoverable and every bound queue stays on disk.
enum PairingRemoval {
    static func disconnect() throws { try Connection.disconnect() }
}

struct ConnectionForm: View {
    @Environment(\.dismiss) private var dismiss
    @State private var address = Connection.current.address
    @State private var key = ""
    @State private var needSwitch = false
    @State private var switchApproved = false
    @State private var problem = ""
    @State private var checking = false
    @State private var confirmDisconnect = false
    let saved: () -> Void
    private var identity: LibraryIdentity? { Connection.current.identity }
    var body: some View {
        NavigationStack {
            Form {
                if let identity {
                    Section("Connected library") {
                        LabeledContent("Library", value: identity.profile ?? identity.libraryId)
                        LabeledContent("Server", value: String(identity.serverInstanceId.prefix(8)))
                        Button("Disconnect", role: .destructive) { confirmDisconnect = true }
                            .accessibilityIdentifier("disconnect")
                    }
                }
                Section("Jianxiang server on your Mac") {
                    TextField("https://hub.example.com", text: $address).keyboardType(.URL)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .accessibilityIdentifier("connect-address")
                    SecureField("Pairing code", text: $key)
                        .textContentType(.oneTimeCode).textInputAutocapitalization(.never)
                        .autocorrectionDisabled().accessibilityIdentifier("connect-code")
                }
                Text("Enter the HTTPS address and pairing code. You decide when to connect. Unpaired records stay on this device.")
                #if DEBUG
                Text("For local development, enter your Mac’s local address and port, such as http://192.168.1.10:8765.")
                #endif
                if needSwitch { Toggle("Confirm library switch", isOn: $switchApproved) }
                if !problem.isEmpty { Text(problem).foregroundStyle(.red) }
                Button(checking ? "Connecting…" : "Connect") {
                    let config = Connection(address: address.trimmingCharacters(in: .whitespacesAndNewlines),
                                            key: key.trimmingCharacters(in: .whitespacesAndNewlines))
                    checking = true
                    Task {
                        defer { checking = false }
                        do {
                            let paired = try await config.pair(name: "iPhone")
                            if let old = Connection.current.identity, old != paired.identity, !switchApproved {
                                problem = "The library or server changed. Your existing records and queue will stay intact. Confirm and reconnect."
                                needSwitch = true
                                return
                            }
                            try paired.save(); saved(); dismiss()
                        } catch { problem = error.localizedDescription }
                    }
                }.disabled(checking).accessibilityIdentifier("connect-save")
            }
            .navigationTitle("Connect")
            .toolbar { Button("Close") { dismiss() } }
            .confirmationDialog("Disconnect", isPresented: $confirmDisconnect, titleVisibility: .visible) {
                Button("Disconnect", role: .destructive) {
                    do { try PairingRemoval.disconnect(); saved(); dismiss() }
                    catch { problem = error.localizedDescription }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This iPhone will return to its standalone library. Your synced records and queue stay on this device. Reconnect or merge them later.")
            }
        }
    }
}

// Explicit, user-driven merge: pick records from another on-device library and
// copy them — ids and original bytes intact — into the currently open store.
struct MergeView: View {
    let current: LocalStore
    let sources: [NamedStore]
    let merged: () -> Void
    var body: some View {
        List {
            Text("Choose records to copy into the current library. The originals and IDs stay intact. Duplicate IDs are skipped.")
                .font(.footnote).foregroundStyle(.secondary)
            ForEach(sources) { named in
                NavigationLink(named.name) {
                    MergeSourceView(target: current, source: named.store,
                                    label: named.name, merged: merged)
                }
            }
        }.navigationTitle("Merge local libraries")
    }
}

struct MergeSourceView: View {
    let target: LocalStore
    let source: LocalStore
    let label: String
    let merged: () -> Void
    @State private var rows: [LibraryRow] = []
    @State private var selected: Set<String> = []
    @State private var message = ""
    var body: some View {
        List {
            if !message.isEmpty { Text(message).foregroundStyle(.secondary) }
            ForEach(rows) { row in
                Button {
                    if selected.contains(row.id) { selected.remove(row.id) }
                    else { selected.insert(row.id) }
                } label: {
                    HStack {
                        Image(systemName: selected.contains(row.id) ? "checkmark.circle.fill" : "circle")
                        VStack(alignment: .leading, spacing: 4) {
                            Text(row.title).lineLimit(2)
                            Text(row.record.source).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .navigationTitle(label)
        .toolbar {
            Button(selected.isEmpty ? "Merge selection" : "Merge selected (\(selected.count))") {
                do {
                    let done = try target.merge(Array(selected), from: source)
                    message = "Merged \(done.count) records. Existing records with the same IDs stayed intact."
                    selected.subtract(done)
                    merged()
                } catch { message = error.localizedDescription }
            }.disabled(selected.isEmpty).accessibilityIdentifier("merge-apply")
        }
        .task { rows = (try? source.records().map { LibraryRow(record: $0, store: source) }) ?? [] }
    }
}
