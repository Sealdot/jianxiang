import SwiftUI
import QuickLook

struct FilterBar: View {
    @Binding var media: MediaFilter
    @Binding var date: DateFilter
    var collections: [String] = []
    var collection: Binding<String>? = nil
    var body: some View {
        HStack(spacing: 14) {
            Menu {
                Picker("Media", selection: $media) {
                    ForEach(MediaFilter.allCases) { Text($0.rawValue).tag($0) }
                }
            } label: {
                Label("Media · " + media.rawValue, systemImage: "line.3.horizontal.decrease.circle")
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
                    Label("Collection ·" + (collection.wrappedValue == "all" ? "All" : collection.wrappedValue),
                          systemImage: "tray.full")
                }.accessibilityIdentifier("filter-collection")
            }
            Spacer()
        }.font(.subheadline)
    }
}

struct NoSearchMatches: View {
    var body: some View {
        ContentUnavailableView("No matches",systemImage:"magnifyingglass",
            description:Text("Try different words or clear your search."))
    }
}

private struct LibrarySearchStatus: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    let query: String
    let clear: () -> Void

    var body: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment:.leading,spacing:0))
            : AnyLayout(HStackLayout(spacing:12))
        layout {
            Text("Results for “\(query)”")
                .font(.subheadline.weight(.medium))
                .lineLimit(2)
                .truncationMode(.middle)
                .frame(maxWidth:.infinity,alignment:.leading)
                .accessibilityLabel("Current search")
                .accessibilityValue(Text(verbatim:query))
                .accessibilityIdentifier("library-active-search")
            Button(action:clear) {
                Text("Clear search")
                    .font(.subheadline.weight(.semibold))
                    .frame(minWidth:44,minHeight:44)
                    .contentShape(Rectangle())
            }.accessibilityIdentifier("library-clear-search")
        }
        .padding(.horizontal,20)
        .padding(.vertical,4)
        .background(.bar)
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
    private var deferredSync: Task<Void, Never>?
    private var scheduledDeadline: Date?
    init() { reconnect() }
    func reconnect() {
        auto?.stop()
        deferredSync?.cancel()
        scheduledDeadline = nil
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
            list.append(NamedStore(name: "On this iPhone", store: local))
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
        // Also reschedule holds found after a relaunch, including when the
        // original composer has gone away. Only inspect just-created rows.
        let now = Date()
        let deadline = rows.prefix { ($0.captured ?? .distantPast) > now.addingTimeInterval(-60) }
            .compactMap { store.undoDeadline($0.record) }.filter { $0 > now }.min()
        if scheduledDeadline != deadline {
            deferredSync?.cancel()
            scheduledDeadline = deadline
            if let deadline {
                deferredSync = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow) + 0.1))
                    guard !Task.isCancelled else { return }
                    self?.scheduledDeadline = nil
                    self?.kick()
                }
            }
        }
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
    var body: some Scene {
        WindowGroup {
            if let store = inbox.store {
                Notebook(inbox:inbox,store:store)
                    .id(store.root)
            } else {
                ContentUnavailableView {
                    Label("Library unavailable",systemImage:"lock")
                } description: {
                    Text(inbox.message)
                } actions: {
                    Button("Retry") { inbox.reconnect() }
                }
            }
        }
    }
}

@MainActor private struct Notebook: View {
    @ObservedObject var inbox: Inbox
    @StateObject private var mind: ThinkingSession
    let store: LocalStore
    @Environment(\.scenePhase) private var scenePhase
    @State private var selection = LibrarySelection()
    init(inbox:Inbox,store:LocalStore) {
        self.inbox = inbox
        self.store = store
        _mind = StateObject(wrappedValue:ThinkingSession(root:store.root))
    }
    @State private var settings = false
    @State private var showShortcutHelp = false
    @State private var firstLibrary = true
    @State private var showFilters = false
    @State private var remote = false
    @State private var merge = false

    private var allCollections: [String] {
        Array(Set(inbox.rows.flatMap(\.collections))).sorted()
    }

    private struct LibraryResult: Identifiable {
        let row: LibraryRow
        let hit: LocalSearchField?
        var id: String { row.id }
    }
    private var filtered: [LibraryResult] {
        let lookup = RecallQuery(selection.query)
        let scope = mind.libraryTopic.map { Set($0.members) }
        let since = selection.date.since
        let topics = lookup.phrases.isEmpty ? [] : mind.index.topics.filter {
            let name = $0.name
            return lookup.phrases.contains { name.localizedCaseInsensitiveContains($0) }
        }
        return inbox.rows.compactMap { row in
            if let scope, !scope.contains(row.id) { return nil }
            let thought = mind.state.readings[row.id]?.thought
            guard selection.includes(row,category:thought?.category,since:since) else { return nil }
            if lookup.phrases.isEmpty { return LibraryResult(row:row, hit:nil) }
            if let hit = lookup.hit(in:row.searchFields) { return LibraryResult(row:row, hit:hit) }
            let extra = [thought?.takeaway, thought?.title, thought?.category].compactMap { $0 }
                .map { LocalSearchField(label:"AI analysis",value:$0,partID:nil) }
            let names = topics.filter { $0.members.contains(row.id) }
                .map { LocalSearchField(label:"Topic",value:$0.name,partID:nil) }
            guard let hit = lookup.hit(in:extra + names) else { return nil }
            return LibraryResult(row:row, hit:hit)
        }
    }

    private var filters: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Toggle(isOn: $selection.starsOnly) { Label("Starred", systemImage: selection.starsOnly ? "star.fill" : "star") }
                    .accessibilityIdentifier("timeline-stars")
                Toggle(isOn: $selection.pendingOnly) { Label("Unsorted", systemImage: "circle.dotted") }
                    .accessibilityIdentifier("timeline-pending")
                Spacer()
                Button { showFilters.toggle() } label: {
                    Image(systemName: selection.media != .all || selection.date != .all || selection.collection != "all"
                          ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                        .font(.title3)
                }.buttonStyle(.borderless).accessibilityLabel("Filters").accessibilityIdentifier("timeline-filters")
            }.toggleStyle(.button).font(.subheadline)
            if showFilters {
                Picker("AI category",selection:$selection.classification) {
                    Text("All categories").tag("")
                    ForEach(Thought.categories,id:\.self) { Text($0).tag($0) }
                }.pickerStyle(.menu)
                ScrollView(.horizontal, showsIndicators: false) {
                    FilterBar(media: $selection.media, date: $selection.date, collections: allCollections, collection: $selection.collection)
                }
            }
            if !inbox.message.isEmpty {
                Text(inbox.message).font(.footnote).foregroundStyle(.secondary)
            }
        }.padding(.vertical, 4)
    }

    private var library: some View {
        let results = filtered
        let rows = results.map(\.row)
        let noMatches = selection.noMatches(resultCount:rows.count)
        return List {
            Group {
            JournalStyle.title("Library").listRowSeparator(.hidden)
            if selection.activeQuery.isEmpty {
                TopicStrip().listRowSeparator(.hidden)
            } else if !selection.knowledge && !noMatches {
                Text(results.count == 1 ? "1 matching note" : "\(results.count) matching notes")
                    .font(.subheadline).foregroundStyle(.secondary).listRowSeparator(.hidden)
            }
            Picker("View",selection:$selection.knowledge) {
                Text("Notes").tag(false)
                Text("Knowledge").tag(true)
            }.pickerStyle(.segmented).listRowSeparator(.hidden)
            if selection.knowledge {
                KnowledgeList(query:selection.activeQuery)
            } else {
                if !noMatches {
                    SourceLauncher(rows:rows).listRowSeparator(.hidden)
                }
                filters.listRowSeparator(.hidden)
                if rows.isEmpty {
                    if noMatches {
                        NoSearchMatches()
                    } else {
                        ContentUnavailableView("No notes here", systemImage:"magnifyingglass",
                            description:Text("Write a note in Focus or adjust your filters."))
                    }
                    if selection.hasFilters || mind.libraryTopic != nil {
                        Button("Clear filters") {
                            selection.clearFilters()
                            mind.topicID = nil
                        }
                    }
                }
                ForEach(results) { result in
                    NoteLink(row:result.hit == nil ? result.row : result.row.forSearchResult(),hit:result.hit)
                }
            }
            }.listRowBackground(JournalStyle.paper)
        }.listStyle(.plain).scrollContentBackground(.hidden).background(JournalStyle.paper)
            .environment(\.defaultMinListRowHeight, 32)
            .scrollDismissesKeyboard(.interactively)
            .safeAreaInset(edge:.top,spacing:0) {
                if !selection.activeQuery.isEmpty {
                    LibrarySearchStatus(query:selection.activeQuery) { selection.clearSearch() }
                }
            }
            .searchable(text:$selection.query,prompt:"Search saved notes and sources")
    }

    private var libraryMenu: some View {
        Menu {
            Button("Settings",systemImage:"gearshape") { mind.showSettings = true }
            Button("Set up Shortcuts", systemImage: "bolt.circle") { showShortcutHelp = true }
                .accessibilityIdentifier("shortcut-setup")
            Divider()
            if inbox.paired {
                Button("Synced library & originals", systemImage: "books.vertical") { remote = true }
                    .accessibilityIdentifier("remote-library")
            }
            if !inbox.mergeSources.isEmpty {
                Button("Merge local libraries", systemImage: "arrow.triangle.merge") { merge = true }
                    .accessibilityIdentifier("merge-entry")
            }
            Button(inbox.paired ? "Manage connection" : "Connect to Mac", systemImage: "network") { settings = true }
                .accessibilityIdentifier("connect-entry")
        } label: { Label("More", systemImage: "ellipsis.circle") }
            .accessibilityIdentifier("library-menu")
    }

    private func refreshIndex(_ rows:[LibraryRow]) {
        guard inbox.store?.root == store.root else { return }
        var holds: [String: Date] = [:]
        for row in rows where (row.captured ?? .distantPast).timeIntervalSinceNow > -60 {
            holds[row.id] = store.undoDeadline(row.record)
        }
        mind.sync(rows.map(\.note),deadlines:holds)
    }
    private var pages: some View {
        TabView(selection:$mind.tab) {
            FocusPane()
                .safeAreaInset(edge:.bottom,spacing:0) {
                    CaptureBar(store:store,focusInitially:firstLibrary,saved:{ id in
                        guard inbox.store?.root == store.root else { return }
                        inbox.resume()
                        refreshIndex(inbox.rows)
                        if let row = inbox.rows.first(where:{ $0.id==id }), !row.sources.isEmpty {
                            mind.captureSources(row,store:store,refresh:{ [inbox] in inbox.refresh() })
                        } else { mind.captured(id) }
                    }, refresh:{
                        if inbox.store?.root == store.root { inbox.refresh() }
                    },isShown:{ id in inbox.rows.contains { $0.id == id } },sync:inbox.kick)
                }
                .tabItem { Label("Focus",systemImage:"circle.circle") }.tag(JournalTab.focus)
            library.tabItem { Label("Library",systemImage:"books.vertical") }.tag(JournalTab.library)
            AskPane().tabItem { Label("Ask",systemImage:"bubble.left") }.tag(JournalTab.ask)
        }
        .onChange(of:mind.tab) { previous, newValue in
            if previous == .focus { firstLibrary = false }
            if newValue == .library, mind.topicID != nil {
                selection = LibrarySelection()
            }
        }
    }

    var body: some View {
        NavigationStack {
            pages
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement:.topBarLeading) { libraryMenu }
                    ToolbarItem(placement:.principal) {
                        Text("Jianxiang").font(.system(.headline,design:.serif)).foregroundStyle(JournalStyle.ink)
                    }
                    ToolbarItemGroup(placement:.topBarTrailing) {
                        Button { showShortcutHelp = true } label: { Image(systemName:"bolt.circle") }
                            .accessibilityLabel("Shortcuts").accessibilityIdentifier("shortcut-help")
                        Button { mind.showSettings = true } label: { Image(systemName:"gearshape") }
                            .accessibilityLabel("Settings").accessibilityIdentifier("ai-settings")
                    }
                }
                .navigationDestination(isPresented:$remote) {
                    RemoteLibraryView(store:store,synced:{ inbox.refresh(); inbox.kick() })
                }
                .navigationDestination(isPresented:$merge) {
                    MergeView(current:store,sources:inbox.mergeSources,merged:{ inbox.refresh(); inbox.kick() })
                }
        }
        .sheet(isPresented:$mind.showSettings) { AISettings() }
        .sheet(isPresented:$showShortcutHelp) { ShortcutHelp() }
        .sheet(isPresented:$settings) {
            ConnectionForm { firstLibrary = false; inbox.reconnect(); inbox.resume() }
        }
        .alert("Jianxiang",isPresented:Binding(get:{ !mind.issue.isEmpty },set:{ if !$0 { mind.issue = "" } })) {
            Button("OK") { mind.issue = "" }
        } message: { Text(mind.issue) }
        .environmentObject(inbox).environmentObject(mind).tint(JournalStyle.accent)
        .onReceive(inbox.$rows) { refreshIndex($0) }
        .onReceive(NotificationCenter.default.publisher(for:QuickCapture.changed)) { _ in inbox.resume() }
        .onAppear { inbox.resume(); mind.resume() }
        .onDisappear { mind.pauseSources(); mind.suspend() }
        .onChange(of:scenePhase) { _, phase in
            if phase == .active { inbox.resume(); mind.resume() }
            else if phase == .background { mind.pauseSources(); mind.pauseBatch(background:true) }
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
                        LabeledContent("Server instance", value: String(identity.serverInstanceId.prefix(8)))
                        Button("Disconnect", role: .destructive) { confirmDisconnect = true }
                            .accessibilityIdentifier("disconnect")
                    }
                }
                Section("Jianxiang on Mac") {
                    TextField("https://hub.example.com", text: $address).keyboardType(.URL)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .accessibilityIdentifier("connect-address")
                    SecureField("Pairing code", text: $key)
                        .textContentType(.oneTimeCode).textInputAutocapitalization(.never)
                        .autocorrectionDisabled().accessibilityIdentifier("connect-code")
                }
                Text("Enter the server’s HTTPS address and pairing code. Unpaired notes stay on this device.")
                #if DEBUG
                Text("On a trusted development network you can use a local address such as http://192.168.1.10:8765.")
                #endif
                if needSwitch { Toggle("Switch to another library", isOn: $switchApproved) }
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
                                problem = "The library or server changed. Existing notes and queues will stay on this device. Confirm the switch to reconnect."
                                needSwitch = true
                                return
                            }
                            try paired.save(); saved(); dismiss()
                        } catch { problem = error.localizedDescription }
                    }
                }.disabled(checking).accessibilityIdentifier("connect-save")
            }
            .navigationTitle("Connect to Mac")
            .toolbar { Button("Close") { dismiss() } }
            .confirmationDialog("Disconnect", isPresented: $confirmDisconnect, titleVisibility: .visible) {
                Button("Disconnect", role: .destructive) {
                    do { try PairingRemoval.disconnect(); saved(); dismiss() }
                    catch { problem = error.localizedDescription }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Return to the standalone library. Your notes and sync queue stay on this device. You can reconnect or merge libraries later.")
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
            Text("Copy selected originals and saved source text to this library. Matching notes can recover missing text. Conflicts stop the merge. Originals may sync if paired. Added text stays local.")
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
            Button(selected.isEmpty ? "Merge selected" : "Merge (\(selected.count))") {
                do {
                    let done = try target.merge(Array(selected), from: source)
                    message = "Added \(done.count) new notes. Checked matching notes for missing text."
                    selected.removeAll()
                    merged()
                } catch { merged(); message = error.localizedDescription }
            }.disabled(selected.isEmpty).accessibilityIdentifier("merge-apply")
        }
        .task {
            do { rows = try source.records().map { LibraryRow(record: $0, store: source) } }
            catch { message = error.localizedDescription }
        }
    }
}
