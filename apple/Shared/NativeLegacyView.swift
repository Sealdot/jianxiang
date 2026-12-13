import SwiftUI
import QuickLook

struct NativeLegacyView: View {
    let hit: NativeRemoteHit
    let connection: Connection
    let store: LocalStore

    var body: some View {
        NavigationStack {
            NativeLegacyPage(hit: hit, connection: connection, store: store)
                .navigationDestination(for: NativeRemoteHit.self) { next in
                    NativeLegacyPage(hit: next, connection: connection, store: store)
                }
        }
    }
}

private struct NativeLegacyPage: View {
    let hit: NativeRemoteHit
    let connection: Connection
    let store: LocalStore
    @State private var record: NativeLegacyRecord?
    @State private var problem = ""
    @State private var preview: URL?

    private func related(_ row: NativeLegacyRecord, kind: String) -> NativeRemoteHit {
        NativeRemoteHit(id: row.id, title: row.displayName, evidence: "", partID: nil,
                        capturedAt: row.captured_at ?? row.created_at ?? "", kind: kind, version: row.version)
    }
    private func original(_ row: NativeLegacyRecord) {
        Task {
            do {
                preview = try await NativeLibrary.legacyOriginal(row, connection: connection, store: store)
                problem = ""
            } catch { problem = error.localizedDescription }
        }
    }

    @ViewBuilder private func text(_ title: String, _ value: String?) -> some View {
        if let value, !value.isEmpty { Section(title) { Text(value).textSelection(.enabled) } }
    }
    @ViewBuilder private func material(_ row: NativeLegacyRecord) -> some View {
        if let value = row.text, !value.isEmpty { Text(value).textSelection(.enabled) }
        if row.digest != nil {
            Button { original(row) } label: { Label(row.filename ?? "View original", systemImage: "doc") }
        }
    }

    var body: some View {
        List {
            if !hit.evidence.isEmpty { text("Matched in", hit.evidence) }
            if let record {
                if let id = hit.materialID, let matched = record.materials?.first(where: { $0.id == id }) {
                    Section("Matching material") { material(matched) }
                }
                text("Title", record.title ?? record.caption)
                text("Original text", record.text)
                text("Original text", record.original_text)
                text("Revised text", record.edited_text)
                text("OCR", record.ocr_text)
                text("Book title hint", record.candidate)
                text("Personal hint", record.clue)
                if let link = record.url.flatMap(URL.init(string:)), ["http", "https"].contains(link.scheme?.lowercased() ?? "") {
                    Section("Original URL") { Link(link.absoluteString, destination: link) }
                }
                if record.digest != nil { Section("Original") { material(record) } }
                ForEach(record.materials ?? []) { row in
                    if row.id != hit.materialID { Section("Additional material") { material(row) } }
                }
                if let card = record.card_id, UUID(uuidString: card) != nil {
                    NavigationLink(record.card_title ?? "Related book", value: NativeRemoteHit(id: card, title: record.card_title ?? "Book",
                                   evidence: "", partID: nil, capturedAt: "", kind: "cards"))
                }
                if let capture = record.capture_id, UUID(uuidString: capture) != nil {
                    NavigationLink("Related file", value: NativeRemoteHit(id: capture, title: "Related file", evidence: "", partID: nil,
                                                                   capturedAt: "", kind: "captures"))
                }
                ForEach(record.captures ?? []) { row in NavigationLink(row.displayName, value: related(row, kind: "captures")) }
                ForEach(record.thoughts ?? []) { row in NavigationLink(row.displayName, value: related(row, kind: "thoughts")) }
                text("Source", record.source)
                text("Captured", record.captured_at ?? record.created_at)
            } else if problem.isEmpty {
                ProgressView("Loading record…")
            }
            if !problem.isEmpty { Text(problem).foregroundStyle(.secondary) }
        }
        .navigationTitle(hit.title)
        .quickLookPreview($preview)
        .task(id: hit) {
            record = nil
            problem = ""
            do { record = try await NativeLibrary.legacyDocument(hit, connection: connection, store: store) }
            catch { problem = error.localizedDescription }
        }
    }
}
