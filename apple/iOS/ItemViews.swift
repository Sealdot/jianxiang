import SwiftUI
import QuickLook
#if canImport(UIKit)
import UIKit
#endif

// Routes a record to the right detail surface: composite items get the
// parts-aware detail; legacy single-kind records keep the shared receipt.
struct LocalRecordDetail: View {
    let store: LocalStore
    let record: LocalRecord
    let sync: () -> Void
    var highlightPartID: String? = nil
    var body: some View {
        if record.kind == "item" {
            ItemDetailView(store: store, record: record, sync: sync, highlightPartID: highlightPartID)
        } else {
            VStack(spacing: 0) {
                ScrollView { RelatedInspector(store: store,record: record,sync: sync).padding(20) }
                    .frame(maxHeight: 246)
                Divider()
                ReceiptView(store: store, record: record, shared: false, sync: sync)
            }
        }
    }
}

private struct RelatedInspector: View {
    let store: LocalStore
    let record: LocalRecord
    let sync: () -> Void
    @State private var related: NativeRemoteHit?
    @State private var local: LocalRecord?
    @State private var issue = ""

    var body: some View {
        TimelineInspector(record: record, store: store) { link in
            guard link.valid else { return }
            if link.kind == "items", let match = try? store.records().first(where: { $0.id == link.id }) {
                local = match
            } else if NativeLibrary.matchesScope(store, .current) {
                related = NativeRemoteHit(id: link.id, title: link.title, evidence: link.reason,
                                          partID: nil, capturedAt: "", kind: link.kind)
            } else {
                issue = "Connect to this record’s library to download the original."
            }
        }
        .sheet(item: $local) { row in
            NavigationStack {
                LocalRecordDetail(store: store, record: row, sync: sync)
                    .navigationTitle("Related record").navigationBarTitleDisplayMode(.inline)
                    .toolbar { Button("Done") { local = nil } }
            }
        }
        .sheet(item: $related) { hit in
            if hit.kind == "items" {
                NavigationStack {
                    RemoteFetchView(hit: hit,store: store,synced: sync)
                        .toolbar { Button("Done") { related = nil } }
                }
            } else {
                VStack {
                    Button("Done") { related = nil }.frame(maxWidth: .infinity,alignment: .trailing).padding()
                    NativeLegacyView(hit: hit,connection: .current,store: store)
                }
            }
        }
        if !issue.isEmpty { Text(issue).font(.caption).foregroundStyle(.secondary) }
    }
}

// Detail for one composite record: every part with its original bytes or
// verbatim text, the capture basis (source, time, digests), local OCR hints and
// the normal entry to its Web archive once synced.
struct ItemDetailView: View {
    let store: LocalStore
    let record: LocalRecord
    let sync: () -> Void
    var highlightPartID: String? = nil
    @State private var manifest: [ItemPart] = []
    @State private var commit: ItemCommit?
    @State private var ocr: Recognition?
    @State private var ocrTexts: [String: String] = [:]
    @State private var candidates: [String: String] = [:]
    @State private var title = ""
    @State private var confirmed: String?
    @State private var clue = ""
    @State private var previewFile: URL?
    @State private var previewDirectory: URL?
    @State private var problem = ""

    private var hasImage: Bool { manifest.contains { $0.kind == "image" } }

    var body: some View {
        ScrollViewReader { reader in
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                RelatedInspector(store: store, record: record, sync: sync)
                    .id(confirmed ?? record.id)
                Divider()
                Text(store.pending(record) ? "Saved locally · Sync pending" : "Synced to library")
                    .font(.footnote).foregroundStyle(.secondary)
                ForEach(manifest, id: \.id) { part in
                    if part.id == highlightPartID {
                        Label("Search match", systemImage: "magnifyingglass").font(.caption).foregroundStyle(.tint)
                            .id("matched-original")
                    }
                    switch part.kind {
                    case "text":
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Original text").font(.headline)
                            Text(part.text ?? "").textSelection(.enabled)
                        }
                    case "link":
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Original link").font(.headline)
                            Text(part.url ?? "").textSelection(.enabled)
                            if let raw = part.url, let url = URL(string: raw) {
                                Link("Open original link", destination: url)
                            }
                        }
                    case "image":
                        Button { showOriginal(part) } label: {
                            PartThumbnail(file: store.file(record, "parts/" + part.id),
                                          label: part.filename ?? "Original photo")
                        }.accessibilityLabel("View original photo " + (part.filename ?? part.id))
                        if let text = ocrTexts[part.id], !text.isEmpty {
                            DisclosureGroup("Recognized text") {
                                Text(text).textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        if let candidate = candidates[part.id], !candidate.isEmpty {
                            Text("Suggested title · " + candidate)
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    default:
                        Button { showOriginal(part) } label: {
                            Label("View original · " + (part.filename ?? "Attachments"),
                                  systemImage: part.kind == "pdf" ? "doc.richtext" : "doc")
                        }
                    }
                }
                if hasImage { DisclosureGroup("Confirm book title") { confirmSection } }
                if let text = ocr?.text, !text.isEmpty {
                    DisclosureGroup("Recognized text") {
                        Text(text).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                if !clue.isEmpty {
                    Text("Hint · " + clue).font(.callout)
                }
                DisclosureGroup("Source and file details") { basisSection }
                if let issue = try? String(contentsOf: store.file(record, "sync-problem"),
                                           encoding: .utf8) {
                    Text(issue).foregroundStyle(.red)
                    Button("Review and retry sync") {
                        if !FileManager.default.fileExists(
                            atPath: store.file(record, "conflict-id").path) {
                            try? FileManager.default.removeItem(
                                at: store.file(record, "sync-problem"))
                        }
                        sync()
                    }
                }
                ArchiveEntry(store: store, record: record)
                if !problem.isEmpty { Text(problem).foregroundStyle(.red) }
            }.padding(22).frame(maxWidth: 580, alignment: .leading)
        }
        .tint(.teal)
        .quickLookPreview($previewFile)
        .onChange(of: previewFile) { _, changed in
            if changed == nil, let directory = previewDirectory {
                try? FileManager.default.removeItem(at: directory)
                previewDirectory = nil
            }
        }
        .task {
            manifest = (try? store.itemManifest(record)) ?? []
            if highlightPartID != nil {
                await Task.yield()
                reader.scrollTo("matched-original", anchor: .top)
            }
            commit = try? store.itemCommit(record)
            confirmed = store.confirmedTitle(record)
            clue = (try? store.clueOperations(record).last?.changes["clue"]) ?? ""
            await recognize()
            sync()
        }
        }
    }

    private func showOriginal(_ part: ItemPart) {
        let source = store.file(record, "parts/" + part.id)
        Task {
            do {
                let pair = try await OriginalPreview.prepare(store:store, source:source, part:part)
                if let old = previewDirectory { try? FileManager.default.removeItem(at: old) }
                previewDirectory = pair.0
                previewFile = pair.1
            } catch { problem = error.localizedDescription }
        }
    }

    // The basis the display stands on: source, capture time, the persisted
    // operation id and every part's content digest.
    @ViewBuilder private var basisSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Matched in").font(.headline)
            Text("Source · " + record.source).font(.caption).foregroundStyle(.secondary)
            CaptureTimeView(stamp: record.capturedAt)
            ForEach(manifest.filter { $0.digest != nil }, id: \.id) { part in
                Text("Part " + (part.filename ?? part.kind) + " · Checksum "
                     + String((part.digest ?? "").prefix(12)))
                    .font(.caption2).foregroundStyle(.secondary)
            }
            if let commit {
                Text("Operation · " + String(commit.operationId.prefix(8))
                     + " · Base version " + String(commit.baseVersion))
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var confirmSection: some View {
        if let confirmed {
            Label(confirmed, systemImage: "book.closed.fill").font(.title3.bold())
        } else {
            Text("Confirm book title").font(.headline)
            TextField("Enter or edit a book title", text: $title).textFieldStyle(.roundedBorder)
            if ocr == nil { ProgressView("Recognizing text on this device. You can enter the title now.").font(.footnote) }
            else if ocr?.status == "failed" { Text("No text detected. Enter the book title manually.").font(.footnote) }
            else if let candidate = ocr?.candidate {
                Text("Suggested title · " + candidate).font(.footnote).foregroundStyle(.secondary)
            }
            Button("Save title") {
                do { try store.confirm(record, title: title); confirmed = store.confirmedTitle(record); sync() }
                catch { problem = error.localizedDescription }
            }.buttonStyle(.borderedProminent)
            .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    // Per-part indexing runs after the save, on device. indexImages only fills
    // missing sidecars, so reopening is cheap and offline indexing stays
    // idempotent; an interrupted share leaves the app to finish on resume.
    private func readSidecars() {
        var texts: [String: String] = [:]
        var found: [String: String] = [:]
        for part in manifest where part.kind == "image" {
            if let text = try? String(contentsOf: store.file(record, "ocr-" + part.id + ".txt"),
                                      encoding: .utf8), !text.isEmpty {
                texts[part.id] = text
            }
            if let candidate = try? String(
                contentsOf: store.file(record, "candidate-" + part.id + ".txt"),
                encoding: .utf8), !candidate.isEmpty {
                found[part.id] = candidate
            }
        }
        ocrTexts = texts
        candidates = found
        let combined = manifest.filter { $0.kind == "image" }
            .compactMap { texts[$0.id] }.joined(separator: "\n")
        let first = manifest.filter { $0.kind == "image" }
            .compactMap { found[$0.id] }.first
        if !combined.isEmpty || first != nil {
            ocr = Recognition(status: "done", text: combined, candidate: first)
        }
    }

    private func recognize() async {
        guard hasImage else { return }
        readSidecars()
        if ocr == nil {
            await NativeLibrary.indexImages(record, store: store)
            readSidecars()
            if ocr == nil { ocr = .failed }
        }
        if title.isEmpty { title = ocr?.candidate ?? "" }
    }
}


// Quick Look requires an extension. Check the manifest before exposing a
// temporary copy. Legacy one-file records do not have a part manifest.
enum OriginalPreview {
    static func prepare(store: LocalStore, source: URL, part: ItemPart?,
                        fallbackName: String = "Original") async throws -> (URL,URL) {
        try await Task.detached(priority: .userInitiated) { () throws -> (URL, URL) in
            if let part, try store.checksum(source) != part.digest { throw LocalFailure("The local file failed verification.") }
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            do {
                let name = ((part?.filename ?? fallbackName) as NSString).lastPathComponent
                let copy = folder.appendingPathComponent(["",".",".."].contains(name) ? "Original" : name)
                try FileManager.default.copyItem(at: source, to: copy)
                return (folder, copy)
            } catch {
                try? FileManager.default.removeItem(at: folder)
                throw error
            }
        }.value
    }
}
