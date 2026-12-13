import SwiftUI
import QuickLook
#if canImport(UIKit)
import UIKit
#endif

struct CaptureTimeView: View {
    let stamp: String
    @Environment(\.locale) private var locale
    @Environment(\.calendar) private var calendar
    @Environment(\.timeZone) private var timeZone

    var body: some View {
        let instant = (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(stamp))
            ?? (try? Date.ISO8601FormatStyle().parse(stamp))
        if let instant {
            let format = Date.FormatStyle(date: .abbreviated, time: .shortened, locale: locale,
                                          calendar: calendar, timeZone: timeZone)
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: timeZone.identifier)
                    Text(verbatim: stamp).textSelection(.enabled)
                }
            } label: {
                Text("Captured · " + instant.formatted(format))
            }
            .font(.caption).foregroundStyle(.secondary)
        } else {
            Text("Captured · " + stamp).font(.caption).textSelection(.enabled)
        }
    }
}

// The normal entry to the paired library's Web archive for one record. A link is
// offered only after the record itself has landed: commit for unified items, the
// capture/thought row for older kinds. Everything else gets an honest hint.
func webArchiveURL(_ record: LocalRecord, store: LocalStore,
                   connection: Connection = .current) -> URL? {
    guard connection.identity != nil,
          var parts = URLComponents(string: connection.address),
          ["http", "https"].contains(parts.scheme?.lowercased() ?? ""), parts.host != nil
    else { return nil }
    let fragment: String
    switch record.kind {
    case "item":
        guard store.acknowledged(record, "commit") else { return nil }
        fragment = "item/" + record.id
    case "thought":
        guard store.acknowledged(record, "record") else { return nil }
        fragment = "thought/" + record.id
    case "image", "text", "link":
        guard store.acknowledged(record, "record") else { return nil }
        fragment = "capture/" + record.id
    default:
        return nil
    }
    parts.path = "/"
    parts.fragment = fragment
    return parts.url
}

struct ArchiveEntry: View {
    let store: LocalStore
    let record: LocalRecord
    var body: some View {
        if let url = webArchiveURL(record, store: store) {
            Link(destination: url) {
                Label("View archive on the web", systemImage: "safari")
            }.accessibilityIdentifier("archive-open")
        } else {
            Text(Connection.current.identity == nil
                 ? "This record is local. Connect and sync to open its archive on the web."
                 : "This record is waiting to sync. You can open its web archive after sync.")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }
}

struct ReceiptView: View {
    let store: LocalStore
    let record: LocalRecord
    let shared: Bool
    let sync: () -> Void
    var finish: (() -> Void)? = nil
    @State private var manifest: [ItemPart] = []
    @State private var ocr: Recognition?
    @State private var title = ""
    @State private var confirmed: String?
    @State private var clue = ""
    @State private var clueSaved = false
    @State private var problem = ""
    #if canImport(UIKit)
    @State private var preview: UIImage?
    #endif
    @State private var previewFile: URL?
    @State private var viewingOriginal = false

    private var isItem: Bool { record.kind == "item" }
    private var hasImage: Bool {
        record.kind == "image" || manifest.contains { $0.kind == "image" }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if shared {
                    Label("Saved on this device", systemImage: "checkmark.circle.fill").font(.largeTitle.bold()).foregroundStyle(.teal)
                    Text("This iPhone has a local copy.").foregroundStyle(.secondary)
                }
                if isItem {
                    itemParts
                } else if let url = record.url {
                    Text("Original link").font(.headline)
                    Text(url).textSelection(.enabled)
                } else if record.kind == "text" || record.kind == "thought" {
                    Text("Original text").font(.headline)
                    Text(record.text ?? "").textSelection(.enabled)
                } else {
                    imageSection
                }
                if !isItem {
                    TextField("Optional hint to find this later",text:$clue).textFieldStyle(.roundedBorder)
                        .onChange(of:clue) { _,_ in clueSaved=false }
                    Button(clueSaved ? "Hint saved locally" : "Save hint") {
                        do { try store.saveClue(record,text:clue);clueSaved=true;sync() }
                        catch {problem=error.localizedDescription}
                    }.disabled(clue.isEmpty || clueSaved)
                }
                if let issue=try? String(contentsOf:store.file(record,"sync-problem"),encoding:.utf8) {
                    Text(issue).foregroundStyle(.red)
                    Button("Review and retry sync") {
                        if !FileManager.default.fileExists(atPath:store.file(record,"conflict-id").path) {
                            try? FileManager.default.removeItem(at:store.file(record,"sync-problem"))
                        }
                        sync()
                    }
                }
                CaptureTimeView(stamp: record.capturedAt)
                if !shared { ArchiveEntry(store: store, record: record) }
                if !problem.isEmpty { Text(problem).foregroundStyle(.red) }
                if let finish { Button("Done", action: finish).buttonStyle(.bordered) }
            }.padding(22).frame(maxWidth: 580, alignment: .leading)
        }.tint(.teal)
        .quickLookPreview($previewFile)
        .sheet(isPresented: $viewingOriginal) {
            NavigationStack {
                #if canImport(UIKit)
                if let image = UIImage(contentsOfFile: store.file(record, "original").path) {
                    ScrollView([.horizontal, .vertical]) {
                        Image(uiImage: image).fixedSize()
                    }.navigationTitle("Original image").navigationBarTitleDisplayMode(.inline)
                     .toolbar { Button("Close") { viewingOriginal = false } }
                }
                #endif
            }
        }
        .task {
            clue = (try? store.clueOperations(record).last?.changes["clue"]) ?? ""
            confirmed = store.confirmedTitle(record)
            if isItem { manifest = (try? store.itemManifest(record)) ?? [] }
            let store = self.store, record = self.record
            #if canImport(UIKit)
            if record.kind == "image" {
                let image = await Task.detached { BookOCR.thumbnail(store.file(record, "original"), maxPixels: 850) }.value
                if let image { preview = UIImage(cgImage: image) }
            }
            #endif
            await recognize()
            sync()
        }
    }

    @ViewBuilder private var itemParts: some View {
        ForEach(manifest, id: \.id) { part in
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
                }
            case "image":
                Button { previewFile = store.file(record, "parts/" + part.id) } label: {
                    PartThumbnail(file: store.file(record, "parts/" + part.id),
                                  label: part.filename ?? "Original photo")
                }.accessibilityLabel("View original photo " + (part.filename ?? part.id))
            default:
                Button { previewFile = store.file(record, "parts/" + part.id) } label: {
                    Label("View original · " + (part.filename ?? "Attachments"),
                          systemImage: part.kind == "pdf" ? "doc.richtext" : "doc")
                }
            }
        }
        if hasImage { bookConfirm }
        if let text = ocr?.text, !text.isEmpty {
            DisclosureGroup("Recognized text") { Text(text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
        }
    }

    @ViewBuilder private var imageSection: some View {
        #if canImport(UIKit)
        if let preview {
            Button { viewingOriginal = true } label: {
                Image(uiImage: preview).resizable().scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: 270)
            }.accessibilityLabel("View saved image")
        }
        #endif
        bookConfirm
        if let text = ocr?.text, !text.isEmpty {
            DisclosureGroup("Recognized text") { Text(text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
        }
    }

    @ViewBuilder private var bookConfirm: some View {
        if let confirmed { Label(confirmed, systemImage: "book.closed.fill").font(.title3.bold()) }
        else {
            Text("Confirm book title").font(.headline)
            TextField("Enter or edit a book title", text: $title).textFieldStyle(.roundedBorder)
            if ocr == nil { ProgressView("Recognizing text on this device. You can enter the title now.").font(.footnote) }
            else if ocr?.status == "failed" { Text("No text detected. Enter the book title manually.").font(.footnote) }
            else if let candidate = ocr?.candidate { Text("Suggested title · " + candidate).font(.footnote).foregroundStyle(.secondary) }
            Button("Save title") {
                do { try store.confirm(record, title: title); confirmed = store.confirmedTitle(record); sync() }
                catch { problem = error.localizedDescription }
            }.buttonStyle(.borderedProminent).disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    // Recognition happens after the save, on this device only. For composite
    // items the suggestion is kept next to the record as local basis; the
    // library derives its own per-part OCR once the commit lands.
    private func recognize() async {
        guard hasImage else { return }
        let store = self.store, record = self.record
        do {
            if record.kind == "image" {
                let result = try await Task.detached { try store.recognizeIfNeeded(record) }.value
                ocr = result
                if title.isEmpty { title = result.candidate ?? "" }
            } else {
                // Image parts are indexed per part by indexImages; it only fills
                // missing sidecars, so repeated opens stay cheap and a share
                // session cut short leaves the app to finish on next resume.
                await NativeLibrary.indexImages(record, store: store)
                var texts: [String] = []
                var first: String? = nil
                for part in manifest where part.kind == "image" {
                    if let text = try? String(contentsOf: store.file(record, "ocr-" + part.id + ".txt"),
                                              encoding: .utf8), !text.isEmpty {
                        texts.append(text)
                    }
                    if first == nil,
                       let candidate = try? String(
                           contentsOf: store.file(record, "candidate-" + part.id + ".txt"),
                           encoding: .utf8), !candidate.isEmpty {
                        first = candidate
                    }
                }
                let found = !texts.isEmpty || first != nil
                ocr = Recognition(status: found ? "done" : "failed",
                                  text: texts.joined(separator: "\n"), candidate: first)
                if title.isEmpty { title = first ?? "" }
            }
        } catch { problem = error.localizedDescription }
    }
}

#if canImport(UIKit)
struct PartThumbnail: View {
    let file: URL
    let label: String
    @State private var image: UIImage?
    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: 220)
            } else {
                Label(label, systemImage: "photo")
            }
        }.task {
            let file = self.file
            if let cg = await Task.detached(operation: { BookOCR.thumbnail(file, maxPixels: 700) }).value {
                image = UIImage(cgImage: cg)
            }
        }
    }
}
#else
struct PartThumbnail: View {
    let file: URL
    let label: String
    var body: some View { Label(label, systemImage: "photo") }
}
#endif
