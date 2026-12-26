import SwiftUI
import PhotosUI
import UIKit
import UniformTypeIdentifiers
import ImageIO

// Home quick capture: multi-line verbatim text, a link, multiple photos, one
// camera shot and multiple files may all land as parts of a single record.
// Nothing is required; everything already picked is kept as original bytes
// in this library's hidden draft until 收下 commits.
struct CaptureBar: View {
    let store: LocalStore
    let focusInitially: Bool
    let saved: (String) -> Void
    let refresh: () -> Void
    let isShown: (String) -> Bool
    let sync: () -> Void
    @Environment(\.scenePhase) private var scenePhase
    @FocusState private var focused: Bool
    @State private var draft = PhoneDraft()
    @State private var loaded = false
    @State private var blocked = false
    @State private var confirmDiscard = false
    @State private var storageIssue = ""
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var camera = false
    @State private var importing = false
    @State private var busy = false
    @State private var importingParts = false
    @State private var problem = ""

    private func restore() {
        guard !loaded else { return }
        do {
            if let previous = try PhoneDraft.read(from: store) {
                draft = previous
            }
        } catch {
            blocked = true
            storageIssue = "Unable to open this draft. The original is still here. Retry or discard it."
        }
        hasReturned = FileManager.default.fileExists(atPath: QuickCapture.returned(store).path)
        loaded = true
    }

    @discardableResult private func persist() -> Bool {
        guard loaded, !busy, !blocked, !importingParts else { return false }
        do {
            try draft.persist(in: store)
            storageIssue = ""
            return true
        } catch {
            storageIssue = "Draft not saved. Stay here and check available storage."
            return false
        }
    }

    private func discard() {
        do {
            try PhoneDraft.clear(in: store)
            draft = PhoneDraft()
            problem = ""; storageIssue = ""; blocked = false; duplicate = false
        } catch { storageIssue = "Could not remove the draft. Try again." }
    }

    private func remove(_ part: ItemPart) {
        let previous = draft
        draft.parts.removeAll { $0.id == part.id }
        guard persist() else { draft = previous; return }
        try? FileManager.default.removeItem(at: PhoneDraft.directory(store).appendingPathComponent(part.id))
        if !draft.unfinishedImport { problem = "" }
    }

    private func stagingDir() throws -> URL {
        let dir = PhoneDraft.directory(store)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Environment(\.isSearching) private var searching
    @Environment(\.verticalSizeClass) private var verticalSize
    @AppStorage("focusCaptureOnLaunch") private var focusOnLaunch = true
    @StateObject private var editor = EditorHandle()
    @State private var editing = false
    @State private var expanded = false
    @State private var pickPhotos = false
    @State private var showingLink = true
    @State private var duplicate = false
    @State private var hasReturned = false
    @State private var firstAppearance = true
    @State private var pastedAt: Date = .distantPast
    @State private var undoItem: LocalRecord?
    @State private var undoDraft: PhoneDraft?
    @State private var undoUntil: Date?
    @State private var viewing: LocalRecord?

    private var text: Binding<String> {
        Binding(get: { draft.text }, set: { value in
            draft.edit(value)
            showingLink = true
            duplicate = false
            if !draft.unfinishedImport { problem = "" }
        })
    }
    private var locked: Bool { !loaded || busy || blocked || importingParts }
    private var links: [PhoneDraft.WebLink] { draft.webLinks ?? [] }

    private func useReturned() {
        guard persist() else { return }
        do {
            draft = try QuickCapture.switchDraft(in: store)
            hasReturned = FileManager.default.fileExists(atPath: QuickCapture.returned(store).path)
            duplicate = false
            problem = ""
        } catch { problem = error.localizedDescription }
    }

    private func undo() {
        guard let record = undoItem, let original = undoDraft, persist() else { return }
        let library = store
        busy = true
        Task {
            do {
                try await Task.detached(priority: .userInitiated) {
                    try QuickCapture.undo(record, draft: original, in: library)
                }.value
                busy = false
                undoItem = nil
                undoDraft = nil
                hasReturned = true
                refresh()
                if !draft.hasContent { useReturned() }
            } catch { busy = false; problem = error.localizedDescription }
        }
    }

    private var attachments: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack {
                ForEach(draft.parts, id: \.id) { part in
                    Button { remove(part) } label: {
                        HStack {
                            Image(systemName: part.kind == "image" ? "photo" : "doc")
                            Text(part.filename ?? "Attachment").lineLimit(1).frame(maxWidth: 128)
                            Image(systemName: "xmark.circle.fill")
                        }.font(.caption).padding(.horizontal, 9).frame(minHeight: 44)
                            .background(JournalStyle.accent.opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
                    }.accessibilityLabel("Remove" + (part.filename ?? "Attachment"))
                }
            }
        }.fixedSize(horizontal: false, vertical: true)
    }

    private var addButton: some View {
        Menu {
            Button("Choose photos", systemImage: "photo.on.rectangle") { pickPhotos = true }
                .accessibilityIdentifier("capture-photos")
            Button("Take photo", systemImage: "camera") {
                if UIImagePickerController.isSourceTypeAvailable(.camera) { camera = true }
                else { problem = "Camera unavailable. Choose photos or files instead." }
            }.accessibilityIdentifier("capture-camera")
            Button("Choose files", systemImage: "doc") { importing = true }
                .accessibilityIdentifier("capture-files")
            if draft.hasContent {
                Button("Discard draft", systemImage: "trash", role: .destructive) { confirmDiscard = true }
                    .accessibilityIdentifier("capture-discard")
            }
        } label: {
            Image(systemName: "plus").font(.title2).frame(width: 44, height: 46)
        }.accessibilityLabel("Add attachments or manage draft").accessibilityIdentifier("capture-add")
    }

    private var saveButton: some View {
        Button { save() } label: {
            Group {
                if busy { ProgressView().tint(.white) } else { Text("Save").fontWeight(.semibold) }
            }.frame(minWidth: 44, minHeight: 46).padding(.horizontal, 7)
                .foregroundStyle(JournalStyle.paper).background(JournalStyle.ink,
                                                       in: RoundedRectangle(cornerRadius: 15))
        }.disabled(!draft.canCommit || locked).opacity(draft.canCommit ? 1 : 0.55)
            .accessibilityIdentifier("capture-save")
    }

    @ViewBuilder private var notices: some View {
        if !storageIssue.isEmpty {
            Text(storageIssue).font(.footnote).foregroundStyle(.red)
            if blocked {
                HStack {
                    Button("Retry") { loaded = false; blocked = false; storageIssue = ""; restore() }
                    Button("Discard draft", role: .destructive) { confirmDiscard = true }
                }
            }
        }
        if !problem.isEmpty || draft.unfinishedImport {
            Text(problem.isEmpty ? "Some attachments weren’t imported last time. Add them again." : problem)
                .font(.footnote).foregroundStyle(.red)
            if draft.unfinishedImport {
                Button("Skip missing attachments") { draft.unfinishedImport = false; problem = "" }
            }
        }
        if importingParts { ProgressView("Reading attachments…") }
        if hasReturned {
            HStack {
                Text("Another draft is available").font(.footnote)
                Spacer()
                Button("Switch drafts", action: useReturned).disabled(locked)
            }
        }
        if duplicate {
            HStack {
                Text("Already saved").font(.footnote)
                Spacer()
                Button("Save again") { save(force: true) }.disabled(locked)
                    .accessibilityIdentifier("capture-duplicate")
            }
        } else if let receipt = undoItem {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Label("Saved", systemImage: "checkmark.circle.fill").font(.footnote)
                    if !isShown(receipt.id) {
                        Text("Hidden by filters").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                Button("View") { viewing = receipt }
                    .accessibilityIdentifier("timeline-latest")
                if !hasReturned {
                    Button("Undo", action: undo).disabled(locked).accessibilityIdentifier("capture-undo")
                }
            }.buttonStyle(.bordered).frame(minHeight: 44)
        }
    }

    private var toolRow: some View {
        HStack(spacing: 2) {
            Button {
                editor.hide()
                expanded = true
            } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right").frame(width: 44, height: 40)
            }.accessibilityLabel("Expand note").accessibilityIdentifier("capture-expand")
            if draft.hasContent {
                Text(links.isEmpty ? "Draft" : "\(links.count) links")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if draft.hasContent {
                InlinePaste(handle: editor, compact: true).frame(width: 46, height: 40)
            }
            if editing {
                Button { editor.hide() } label: {
                    Image(systemName: "keyboard.chevron.compact.down").frame(width: 44, height: 40)
                }.accessibilityLabel("Dismiss keyboard").accessibilityIdentifier("capture-collapse")
            }
        }
    }

    @ViewBuilder private var linkRow: some View {
        if !draft.link.isEmpty {
            // Keep a separate 3.2 link editable until the person submits it.
            HStack {
                Image(systemName: "link")
                TextField("Saved link", text: $draft.link).keyboardType(.URL)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .accessibilityIdentifier("capture-link")
                Button("Remove") { draft.link = "" }
            }.font(.subheadline)
        }
        if showingLink, let first = links.first, let host = URL(string: first.address)?.host {
            HStack {
                Image(systemName: "link")
                Text(host).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                if links.count == 1, draft.text.trimmingCharacters(in: .whitespacesAndNewlines) == first.address {
                    Button("Add note") { editor.startNote() }.accessibilityIdentifier("capture-note")
                }
                Button { showingLink = false } label: {
                    Image(systemName: "minus").frame(width: 42, height: 40)
                }.accessibilityLabel("Hide link preview")
            }.font(.subheadline).padding(.leading, 10)
                .background(JournalStyle.accent.opacity(0.09), in: RoundedRectangle(cornerRadius: 12))
        }
    }

    private var entry: some View {
        HStack(alignment: .bottom, spacing: 5) {
            addButton
            InlineEditor(text: text, editing: $editing, handle: editor, onPaste: { pastedAt = Date() }, enabled: !locked)
                .frame(minHeight: 46, maxHeight: verticalSize == .compact ? 62 : 150)
                .fixedSize(horizontal: false, vertical: true)
                .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16))
                .overlay(RoundedRectangle(cornerRadius: 16)
                    .stroke(editing ? JournalStyle.accent : Color.secondary.opacity(0.2), lineWidth: 1))
            if draft.hasContent || busy { saveButton }
            else { InlinePaste(handle: editor, compact: false).frame(width: 70, height: 46) }
        }
    }

    private var longForm: some View {
        NavigationStack {
            VStack(alignment: .leading) {
                notices
                TextEditor(text: text).focused($focused)
                    .accessibilityIdentifier("capture-expanded-text")
                if !draft.parts.isEmpty { attachments }
            }.padding(.horizontal).disabled(locked)
            .navigationTitle("Note").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Collapse") { focused = false; expanded = false }.disabled(busy)
                }
                ToolbarItem(placement: .confirmationAction) { saveButton }
            }.interactiveDismissDisabled(busy)
            .onAppear { focused = true }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if !searching {
                notices
                if !blocked {
                    Group {
                        if verticalSize != .compact { RelatedNote(text:draft.text) }
                        if editing || draft.hasContent { toolRow }
                        if !draft.parts.isEmpty { attachments }
                        if verticalSize != .compact || !editing { linkRow }
                        entry
                    }.disabled(locked)
                }
            }
        }
        .padding(.horizontal, 10).padding(.vertical, searching ? 0 : 7)
        .background(.bar)
        .overlay(alignment: .top) { if !searching { Divider() } }
        .confirmationDialog("Discard this draft?", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("Discard draft", role: .destructive) { discard() }
            Button("Keep editing", role: .cancel) {}
        } message: { Text("This removes the text, links and attachment copies in this draft.") }
        .onAppear { restore() }
        .task(id: scenePhase) {
            guard firstAppearance, scenePhase == .active else { return }
            firstAppearance = false
            guard focusInitially, focusOnLaunch, !blocked else { return }
            try? await Task.sleep(for: .milliseconds(180))
            if !Task.isCancelled && !editing && !searching && !expanded && !locked {
                editor.focus()
            }
        }
        .onChange(of: draft) { _, _ in
            duplicate = false
            _ = persist()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { _ = persist() }
            if let undoUntil, undoUntil <= Date() { undoItem = nil; undoDraft = nil }
        }
        .onChange(of: photoItems) { _, items in
            guard !items.isEmpty else { return }
            importingParts = true
            Task { await stagePhotos(items) }
        }
        .photosPicker(isPresented: $pickPhotos, selection: $photoItems, maxSelectionCount: 10, matching: .images,
                      preferredItemEncoding: .current)
        .fileImporter(isPresented: $importing, allowedContentTypes: [.pdf, .image, .plainText, .data, .content],
                      allowsMultipleSelection: true) { result in
            importingParts = true
            Task { await stageFiles(result) }
        }
        .sheet(item: $viewing, onDismiss: refresh) { record in
            NavigationStack {
                NoteInspector(row:LibraryRow(record:record,store:store))
                    .toolbar { Button("Done") { viewing = nil } }
            }
        }
        .sheet(isPresented: $camera) {
            CameraPicker { file in
                do { try stageCamera(file) } catch { reportImportError(error) }
            } cancelled: { camera = false } failed: { reportImportError($0) }
        }
        .fullScreenCover(isPresented: $expanded) { longForm }
        .onDisappear { _ = persist() }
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
        defer { importingParts = false; photoItems = []; _ = persist() }
        var ready: [ItemPartDraft] = []
        do {
            try checkCapacity(items.count)
            let dir = try stagingDir()
            for item in items {
                if let received = try? await item.loadTransferable(type: ReceivedPhoto.self) {
                    defer { try? FileManager.default.removeItem(at: received.file.deletingLastPathComponent()) }
                    let partID = ShareImport.newPartID()
                    let original = received.file.lastPathComponent
                    let file = dir.appendingPathComponent(partID)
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
                    let name = "Photo-" + String(draft.parts.count + ready.count + 1) + "." + ext
                    let file = dir.appendingPathComponent(partID)
                    try data.write(to: file, options: .atomic)
                    ready.append(ItemPartDraft(
                        part: ItemPart(id: partID,
                                       kind: type.conforms(to: .image) ? "image" : "file",
                                       position: 0, filename: name,
                                       mime: type.preferredMIMEType ?? "image/jpeg"),
                        file: file))
                } else { throw LocalFailure("Download the original in Photos, then try again.") }
            }
            ready.forEach(append)
            draft.unfinishedImport = false; problem = ""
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
        defer { importingParts = false; _ = persist() }
        var ready: [ItemPartDraft] = []
        do {
            let urls = try result.get()
            try checkCapacity(urls.count)
            let dir = try stagingDir()
            for url in urls {
                let partID = ShareImport.newPartID()
                let name = url.lastPathComponent
                let file = dir.appendingPathComponent(partID)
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
            draft.unfinishedImport = false; problem = ""
        } catch {
            ready.compactMap(\.file).forEach { try? FileManager.default.removeItem(at: $0) }
            if (error as NSError).code != NSUserCancelledError { reportImportError(error) }
        }
    }

    private func checkCapacity(_ count: Int) throws {
        guard draft.parts.count + count <= 40 else { throw LocalFailure("Up to 40 parts per note. Choose fewer attachments.") }
    }

    private func reportImportError(_ error: Error) {
        draft.unfinishedImport = true
        problem = error.localizedDescription
    }

    // Camera delivers either the untouched capture file or the taken image;
    // both land as an image part without any recompression step we control.
    private func stageCamera(_ file: URL) throws {
        try checkCapacity(1)
        let dir = try stagingDir()
        let partID = ShareImport.newPartID()
        let name = file.lastPathComponent
        let staged = dir.appendingPathComponent(partID)
        try FileManager.default.copyItem(at: file, to: staged)
        append(ItemPartDraft(
            part: ItemPart(id: partID, kind: "image", position: 0,
                           filename: name, mime: mimeOf(name)),
            file: staged))
    }

    private func mimeOf(_ name: String) -> String {
        UTType(filenameExtension: (name as NSString).pathExtension)?.preferredMIMEType ?? "image/jpeg"
    }

    private func append(_ incoming: ItemPartDraft) {
        var part = incoming.part
        part.position = draft.parts.count
        draft.parts.append(part)
    }

    private func save(force: Bool = false) {
        guard Date().timeIntervalSince(pastedAt) >= 0.25,
              !locked, editor.view?.markedTextRange == nil, draft.canCommit, persist() else { return }
        busy = true
        let snapshot = draft
        let library = store
        Task {
            do {
                let receipt = try await Task.detached(priority: .userInitiated) {
                    try QuickCapture.save(snapshot, in: library, allowDuplicate: force)
                }.value
                if receipt.duplicate { busy = false; duplicate = true; return }
                let record = receipt.record
                // Publication is durable. A cleanup failure must never invite a second save.
                do { try PhoneDraft.clear(in: library) }
                catch {
                    blocked = true
                    storageIssue = "Note saved. The old draft could not be removed. Try clearing it again."
                }
                editor.hide()
                focused = false
                expanded = false
                draft = PhoneDraft()
                duplicate = false
                showingLink = true
                problem = ""
                undoItem = record
                undoDraft = snapshot
                undoUntil = library.undoDeadline(record)
                saved(record.id)
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                let delay = max(0, undoUntil?.timeIntervalSinceNow ?? 0)
                busy = false
                try? await Task.sleep(for: .seconds(delay))
                if undoItem?.id == record.id { undoItem = nil; undoDraft = nil }
            } catch { busy = false; problem = error.localizedDescription }
        }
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
            } else { parent.failed(LocalFailure("The image was unreadable. Please take it again.")) }
        }
        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            parent.cancelled()
        }
    }
}
