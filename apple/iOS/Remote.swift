import SwiftUI
import QuickLook
#if canImport(UIKit)
import UIKit
#endif

// Unified items are reached exclusively through NativeLibrary (lookup/fetch),
// which carries auth, library isolation and digest checks. The endpoints below
// remain only for the legacy-record surface and the collections menu.
enum RemoteLibrary {
    static func request(_ path: String, query: [URLQueryItem] = []) throws -> URLRequest {
        let config = Connection.current
        let base = try config.endpoint()
        guard !config.key.isEmpty, let target = config.identity,
              var parts = URLComponents(url: base.appendingPathComponent(path),
                                        resolvingAgainstBaseURL: false)
        else { throw LocalFailure("Pair this device first.") }
        if !query.isEmpty {
            parts.queryItems = query
            parts.percentEncodedQuery = parts.percentEncodedQuery?
                .replacingOccurrences(of: "+", with: "%2B")
        }
        guard let url = parts.url else { throw LocalFailure("Invalid server address.") }
        var req = URLRequest(url: url, timeoutInterval: 12)
        req.setValue("Bearer " + config.key, forHTTPHeaderField: "Authorization")
        req.setValue(target.libraryId, forHTTPHeaderField: "X-JX-Library")
        req.setValue(target.serverInstanceId, forHTTPHeaderField: "X-JX-Instance")
        return req
    }
    static func read<T: Decodable>(_ path: String, query: [URLQueryItem] = []) async throws -> T {
        let (bytes, response) = try await PairedEndpoint.session.data(for: request(path, query: query))
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw LocalFailure("Cannot load records. Check your connection and device authorization.")
        }
        return try JSONDecoder().decode(T.self, from: bytes)
    }
}

struct RemoteTopic: Decodable, Identifiable {
    let id: String
    let name: String
    var members: [Member]?
    struct Member: Decodable { let kind: String; let id: String }
}

struct RemoteLibraryView: View {
    let store: LocalStore
    let synced: () -> Void
    @State private var query = ""
    @State private var hits: [NativeRemoteHit] = []
    @State private var hasMore = false
    @State private var loadingNext = false
    @State private var topics: [RemoteTopic] = []
    @State private var issue = ""
    @State private var media: MediaFilter = .all
    @State private var date: DateFilter = .all
    @State private var topic = "all"
    @State private var legacy: NativeRemoteHit?

    private var searchKey: String {
        query + "|" + media.rawValue + "|" + date.rawValue + "|" + topic
    }
    private var typeParam: String {
        switch media {
        case .text: return "text"
        case .link: return "link"
        case .image: return "image"
        case .document: return "file"
        case .mixed: return "mixed"
        case .all: return ""
        }
    }
    private var sinceParam: String {
        date.since.map { String(ISO8601DateFormatter().string(from: $0).prefix(10)) } ?? ""
    }
    private var collectionParam: String { topic == "all" ? "" : topic }

    var body: some View {
        List {
            Section {
                FilterBar(media: $media, date: $date)
                if !topics.isEmpty {
                    Menu {
                        Picker("Collection", selection: $topic) {
                            Text("All").tag("all")
                            ForEach(topics) { Text($0.name).tag($0.id) }
                        }
                    } label: {
                        Label("Collection · " + (topics.first { $0.id == topic }?.name ?? "All"), systemImage: "tray.full")
                    }.accessibilityIdentifier("filter-topic")
                }
            }
            if !issue.isEmpty { Text(issue).foregroundStyle(.red) }
            Section("Records") {
                if hits.isEmpty {
                    Text("No matching records").font(.footnote).foregroundStyle(.secondary)
                }
                ForEach(hits, id: \.self) { hit in
                    if hit.kind == "items" {
                        NavigationLink { RemoteFetchView(hit: hit, store: store, synced: synced) } label: {
                            hitLabel(hit)
                        }
                    } else {
                        // Legacy records carry their own single NavigationStack;
                        // pushing that inside a NavigationLink nests two stacks
                        // and breaks the path from a thought to its original file and book. A sheet keeps the whole
                        // chain navigable and returnable instead.
                        Button { legacy = hit } label: { hitLabel(hit) }
                    }
                }
            }
            if hasMore {
                Button("Show more") { Task { await search(next: true) } }
                    .disabled(loadingNext)
            }
        }
        .navigationTitle("Synced library")
        .searchable(text: $query, prompt: "Search hints, notes or titles")
        .task(id: searchKey) { await search() }
        .task { await loadTopics() }
        .sheet(item: $legacy) { hit in
            LegacyRemoteSheet(hit: hit, store: store)
        }
    }

    private func hitLabel(_ hit: NativeRemoteHit) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(hit.title).lineLimit(2)
            Text(hit.evidence).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            HStack(spacing: 10) {
                if let partID = hit.partID {
                    Text("Part " + String(partID.prefix(8)))
                        .font(.caption2).foregroundStyle(.secondary)
                }
                if !hit.capturedAt.isEmpty {
                    Text(String(hit.capturedAt.prefix(10)))
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func loadTopics() async {
        topics = (try? await RemoteLibrary.read("api/topics")) ?? []
    }

    private func search(next: Bool = false) async {
        let key = searchKey
        if !next { hits = []; hasMore = false }
        else if loadingNext { return }
        loadingNext = true
        defer { if key == searchKey { loadingNext = false } }
        do {
            if !next { try await Task.sleep(for: .milliseconds(200)) }
            let page = try await NativeLibrary.lookup(query, connection: .current, offset: next ? hits.count : 0,
                                                      type: typeParam, since: sinceParam, collectionID: collectionParam)
            try Task.checkCancellation()
            guard key == searchKey else { return }
            if next { hits.append(contentsOf: page) } else { hits = page }
            hasMore = page.count == 100
            issue = ""
        } catch { if !Task.isCancelled && key == searchKey { issue = error.localizedDescription } }
    }
}

// Legacy records open in their own sheet so NativeLegacyView's NavigationStack
// is the only one in its hierarchy. Linked records support normal back navigation.
// Closing the sheet from its root leaves the drill-down path intact.
private struct LegacyRemoteSheet: View {
    let hit: NativeRemoteHit
    let store: LocalStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                Button("Close") { dismiss() }
                    .padding(.trailing, 4)
                    .accessibilityIdentifier("legacy-close")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            Divider()
            NativeLegacyView(hit: hit, connection: .current, store: store)
        }
    }
}

// Opening a remote item pulls the full record — same id, digest-verified
// originals, current library scope — into the local store, then shows the
// normal record detail. From then on it reads offline like any other record.
struct RemoteFetchView: View {
    let hit: NativeRemoteHit
    let store: LocalStore
    let synced: () -> Void
    @State private var record: LocalRecord?
    @State private var issue = ""
    @State private var loading = false

    var body: some View {
        Group {
            if let record {
                LocalRecordDetail(store: store, record: record, sync: synced, highlightPartID: hit.partID)
            } else {
                VStack(spacing: 16) {
                    if loading { ProgressView("Retrieving files and manifest…") }
                    if !issue.isEmpty {
                        Text(issue).foregroundStyle(.red)
                        Button("Retry") { Task { await load() } }
                    }
                }.padding(24)
            }
        }
        .navigationTitle(hit.title.isEmpty ? "Record" : hit.title)
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            let fetched = try await NativeLibrary.fetch(hit.id, connection: .current, store: store, match: hit)
            record = fetched
            synced()
        } catch { issue = error.localizedDescription }
    }
}
