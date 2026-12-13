import SwiftUI
import PhotosUI
import UIKit
import UniformTypeIdentifiers
import ImageIO

// Home quick capture: multi-line verbatim text, a link, multiple photos, one
// camera shot and multiple files may all land as parts of a single record.
// Nothing is required; everything already picked is kept as original bytes
// staged under the store's hidden ".staging-*" sibling until Save commits.
struct CaptureSheet: View {
    let store: LocalStore
    let saved: (LocalRecord) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var link = ""
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var picked: [ItemPartDraft] = []
    @State private var staging: URL?
    @State private var camera = false
    @State private var importing = false
    @State private var busy = false
    @State private var importingParts = false
    @State private var attachmentFailure = false
    @State private var problem = ""
    // Stable for this sheet's lifetime so a retried save republishes the
    // identical record and text/link parts instead of duplicating.
    @State private var recordID = UUID().uuidString.lowercased()
    @State private var textPartID = ShareImport.newPartID()
    @State private var linkPartID = ShareImport.newPartID()

    private var canSave: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !picked.isEmpty
    }

    private func stagingDir() throws -> URL {
        if let staging { return staging }
        let dir = store.root.appendingPathComponent(
            ".staging-capture-" + UUID().uuidString.lowercased(), isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        staging = dir
        return dir
    }

    private func cleanup() {
        if let staging { try? FileManager.default.removeItem(at: staging) }
        staging = nil
        picked = []
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Note (optional)") {
                    TextEditor(text: $text)
                        .frame(minHeight: 90)
                        .accessibilityIdentifier("capture-text")
                }
                Section("Link (optional)") {
                    TextField("https://", text: $link)
                        .keyboardType(.URL).textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("capture-link")
                }
                Section("Files") {
                    PhotosPicker(selection: $photoItems, maxSelectionCount: 10,
                                 matching: .images, preferredItemEncoding: .current) {
                        Label(picked.isEmpty ? "Choose photos" : "\(picked.count) selected · Add more",
                              systemImage: "photo.on.rectangle")
                    }.accessibilityIdentifier("capture-photos")
                    Button {
                        if UIImagePickerController.isSourceTypeAvailable(.camera) {
                            camera = true
                        } else {
                            problem = "This device has no available camera. Choose photos or files instead."
                        }
                    } label: {
                        Label("Take photo", systemImage: "camera")
                    }.accessibilityIdentifier("capture-camera")
                    Button { importing = true } label: {
                        Label("Choose files or PDFs", systemImage: "doc")
                    }.accessibilityIdentifier("capture-files")
                    ForEach(picked, id: \.part.id) { draft in
                        HStack {
                            Label(draft.part.filename ?? draft.part.kind,
                                  systemImage: draft.part.kind == "image" ? "photo" : "doc")
                                .lineLimit(1)
                            Spacer()
                            Button("Remove") {
                                if let file = draft.file { try? FileManager.default.removeItem(at: file) }
                                picked.removeAll { $0.part.id == draft.part.id }
                            }.font(.caption)
                        }
                    }
                }
                if !problem.isEmpty {
                    Section {
                        Text(problem).foregroundStyle(.red)
                        if attachmentFailure {
                            Button("Discard unimported files") { attachmentFailure = false; problem = "" }
                        }
                    }
                }
                if importingParts { ProgressView("Reading selected files…") }
            }
            .disabled(importingParts)
            .navigationTitle("Quick Capture").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { cleanup(); dismiss() }.accessibilityIdentifier("capture-cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(busy ? "Saving…" : "Save") { save() }
                        .disabled(!canSave || busy || importingParts || attachmentFailure)
                        .accessibilityIdentifier("capture-save")
                }
            }
            .onChange(of: photoItems) { _, items in
                guard !items.isEmpty else { return }
                importingParts = true
                Task { await stagePhotos(items) }
            }
            .fileImporter(isPresented: $importing,
                          allowedContentTypes: [.pdf, .image, .plainText, .data, .content],
                          allowsMultipleSelection: true) { result in
                importingParts = true
                Task { await stageFiles(result) }
            }
            .sheet(isPresented: $camera) {
                CameraPicker { file in
                    do { try stageCamera(file) } catch { reportImportError(error) }
                } cancelled: { camera = false } failed: { reportImportError($0) }
            }
            .onDisappear { cleanup() }
        }
    }

    // The picker hands over a file representation of the chosen asset; its URL
    // lapses when the callback returns, so the original bytes are copied inside
    // it. loadTransferable(Data.self) stays only as a last-resort fallback.
    private struct ReceivedPhoto: Transferable {
        let file: URL
        static var transferRepresentation: some TransferRepresentation {
            FileRepresentation(importedContentType: .image) { received in
                let dir = FileManager.default.temporaryDirectory
                    .appendingPathComponent("jx-photo-" + UUID().uuidString.lowercased(),
                                            isDirectory: true)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let copy = dir.appendingPathComponent(received.file.lastPathComponent)
                try FileManager.default.copyItem(at: received.file, to: copy)
                return ReceivedPhoto(file: copy)
            }
        }
    }

    private func stagePhotos(_ items: [PhotosPickerItem]) async {
        defer { importingParts = false; photoItems = [] }
        var ready: [ItemPartDraft] = []
        do {
            try checkCapacity(items.count)
            let dir = try stagingDir()
            for item in items {
                if let received = try? await item.loadTransferable(type: ReceivedPhoto.self) {
                    defer { try? FileManager.default.removeItem(at: received.file.deletingLastPathComponent()) }
                    let partID = ShareImport.newPartID()
                    let original = received.file.lastPathComponent
                    let file = dir.appendingPathComponent(partID + "-" + original)
                    try FileManager.default.copyItem(at: received.file, to: file)
                    let mime = detectedMime(file)
                        ?? item.supportedContentTypes.first?.preferredMIMEType
                        ?? "image/jpeg"
                    ready.append(ItemPartDraft(
                        part: ItemPart(id: partID, kind: "image", position: 0,
                                       filename: original, mime: mime),
                        file: file))
                } else if let data = try? await item.loadTransferable(type: Data.self) {
                    let partID = ShareImport.newPartID()
                    let type = item.supportedContentTypes.first ?? .jpeg
                    let ext = type.preferredFilenameExtension ?? "jpg"
                    let name = "Photo-" + String(picked.count + ready.count + 1) + "." + ext
                    let file = dir.appendingPathComponent(partID + "-" + name)
                    try data.write(to: file, options: .atomic)
                    ready.append(ItemPartDraft(
                        part: ItemPart(id: partID,
                                       kind: type.conforms(to: .image) ? "image" : "file",
                                       position: 0, filename: name,
                                       mime: type.preferredMIMEType ?? "image/jpeg"),
                        file: file))
                } else { throw LocalFailure("The original photo is unavailable. Download it in Photos and try again.") }
            }
            ready.forEach(append)
            attachmentFailure = false; problem = ""
        } catch {
            ready.compactMap(\.file).forEach { try? FileManager.default.removeItem(at: $0) }
            reportImportError(error)
        }
    }

    private func detectedMime(_ file: URL) -> String? {
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
              let cfType = CGImageSourceGetType(source),
              let mime = UTType(cfType as String)?.preferredMIMEType else { return nil }
        return mime
    }

    private func stageFiles(_ result: Result<[URL], Error>) async {
        defer { importingParts = false }
        var ready: [ItemPartDraft] = []
        do {
            let urls = try result.get()
            try checkCapacity(urls.count)
            let dir = try stagingDir()
            for url in urls {
                let partID = ShareImport.newPartID()
                let name = url.lastPathComponent
                let file = dir.appendingPathComponent(partID + "-" + name)
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                try FileManager.default.copyItem(at: url, to: file)
                let type = UTType(filenameExtension: url.pathExtension)
                let kind = type?.conforms(to: .pdf) == true ? "pdf"
                    : type?.conforms(to: .image) == true ? "image" : "file"
                ready.append(ItemPartDraft(
                    part: ItemPart(id: partID, kind: kind, position: 0, filename: name,
                                   mime: type?.preferredMIMEType ?? "application/octet-stream"),
                    file: file))
            }
            ready.forEach(append)
            attachmentFailure = false; problem = ""
        } catch {
            ready.compactMap(\.file).forEach { try? FileManager.default.removeItem(at: $0) }
            if (error as NSError).code != NSUserCancelledError { reportImportError(error) }
        }
    }

    private func checkCapacity(_ count: Int) throws {
        guard picked.count + count <= 40 else { throw LocalFailure("A record can contain up to 40 parts. Select fewer files.") }
    }

    private func reportImportError(_ error: Error) {
        attachmentFailure = true
        problem = error.localizedDescription
    }

    // Camera delivers either the untouched capture file or the taken image;
    // both land as an image part without any recompression step we control.
    private func stageCamera(_ file: URL) throws {
        try checkCapacity(1)
        let dir = try stagingDir()
        let partID = ShareImport.newPartID()
        let name = file.lastPathComponent
        let staged = dir.appendingPathComponent(partID + "-" + name)
        try FileManager.default.copyItem(at: file, to: staged)
        append(ItemPartDraft(
            part: ItemPart(id: partID, kind: "image", position: 0,
                           filename: name, mime: mimeOf(name)),
            file: staged))
    }

    private func mimeOf(_ name: String) -> String {
        UTType(filenameExtension: (name as NSString).pathExtension)?.preferredMIMEType ?? "image/jpeg"
    }

    private func append(_ draft: ItemPartDraft) {
        var draft = draft
        draft.part.position = picked.count
        picked.append(draft)
    }

    private func save() {
        guard canSave, !busy, !importingParts, !attachmentFailure else { return }
        busy = true
        defer { busy = false }
        let drafts = picked
        let note = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let address = link.trimmingCharacters(in: .whitespacesAndNewlines)
        var parts: [ItemPartDraft] = []
        if !note.isEmpty {
            parts.append(ItemPartDraft(
                part: ItemPart(id: textPartID, kind: "text", position: 0, text: text),
                file: nil))
        }
        if !address.isEmpty {
            guard let url = ShareImport.bareLink(address) else {
                problem = "Links must begin with http:// or https://."
                return
            }
            parts.append(ItemPartDraft(
                part: ItemPart(id: linkPartID, kind: "link", position: 0,
                               url: url.absoluteString), file: nil))
        }
        parts += drafts
        do {
            // Every home capture — even a lone sentence or one photo — is one
            // unified item under the sheet's stable record id.
            let record = try ShareImport.save(parts, note: "", recordID: recordID,
                                              source: "iPhone Quick Capture", store: store)
            cleanup()
            Task.detached { await NativeLibrary.indexImages(record, store: store) }
            saved(record)
            dismiss()
        } catch { problem = error.localizedDescription }
    }
}

// UIKit bridge for the camera. The original capture file is preferred; when the
// system only hands back the image object it is written out as lossless PNG.
private struct CameraPicker: UIViewControllerRepresentable {
    let staged: (URL) -> Void
    let cancelled: () -> Void
    let failed: (Error) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.allowsEditing = false
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let parent: CameraPicker
        init(_ parent: CameraPicker) { self.parent = parent }
        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            defer { parent.cancelled() }
            let stamp = ISO8601DateFormatter().string(from: Date())
                .replacingOccurrences(of: ":", with: "-")
            if let url = info[.imageURL] as? URL {
                do {
                    let out = FileManager.default.temporaryDirectory
                        .appendingPathComponent("Camera-" + stamp + "." + url.pathExtension)
                    try FileManager.default.copyItem(at: url, to: out)
                    defer { try? FileManager.default.removeItem(at: out) }
                    parent.staged(out)
                } catch { parent.failed(error) }
            } else if let image = info[.originalImage] as? UIImage,
                      let data = image.pngData() {
                do {
                    let out = FileManager.default.temporaryDirectory
                        .appendingPathComponent("Camera-" + stamp + ".png")
                    try data.write(to: out, options: .atomic)
                    defer { try? FileManager.default.removeItem(at: out) }
                    parent.staged(out)
                } catch { parent.failed(error) }
            } else { parent.failed(LocalFailure("Could not read the new photo. Take it again.")) }
        }
        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            parent.cancelled()
        }
    }
}
