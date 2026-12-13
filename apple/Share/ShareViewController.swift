import SwiftUI
import UIKit
import UniformTypeIdentifiers

// Readable preview for one staged payload before the person decides to save.
private struct DraftPreview: View {
    let draft: ItemPartDraft
    @State private var thumbnail: UIImage?
    var body: some View {
        switch draft.part.kind {
        case "text":
            VStack(alignment: .leading, spacing: 4) {
                Label("Original text", systemImage: "text.quote").font(.caption).foregroundStyle(.secondary)
                Text(draft.part.text ?? "").lineLimit(6).textSelection(.enabled)
            }
        case "link":
            VStack(alignment: .leading, spacing: 4) {
                Label("Link", systemImage: "link").font(.caption).foregroundStyle(.secondary)
                Text(draft.part.url ?? "").lineLimit(3).textSelection(.enabled)
            }
        case "image":
            VStack(alignment: .leading, spacing: 4) {
                Label(draft.part.filename ?? "Image", systemImage: "photo")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                if let thumbnail {
                    Image(uiImage: thumbnail).resizable().scaledToFit()
                        .frame(maxWidth: .infinity, maxHeight: 180)
                }
            }.task {
                if let file = draft.file,
                   let cg = await Task.detached(operation: { BookOCR.thumbnail(file, maxPixels: 520) }).value {
                    thumbnail = UIImage(cgImage: cg)
                }
            }
        default:
            Label(draft.part.filename ?? "File", systemImage: draft.part.kind == "pdf" ? "doc.richtext" : "doc")
        }
    }
}

// The note lives in a session model owned by the controller, not in view
// state: every sheet rebuild — a retry after a failed save included — reads
// and edits the same string, whitespace and line breaks intact.
final class ShareNoteSession: ObservableObject {
    @Published var text = ""
}

// A real UITextView gives the extension genuine first-responder behaviour:
// tapping inside it focuses the system keyboard (synthetic taps on the
// SwiftUI TextField did not), IME marked text is never rewritten mid
// composition, and every character flows straight into the session model.
private struct NoteEditor: UIViewRepresentable {
    @ObservedObject var session: ShareNoteSession
    var editable: Bool
    var focusRequest: Int

    func makeCoordinator() -> Coordinator { Coordinator(session: session) }

    func makeUIView(context: Context) -> UITextView {
        let textView = UITextView()
        textView.delegate = context.coordinator
        textView.font = .preferredFont(forTextStyle: .body)
        textView.adjustsFontForContentSizeCategory = true
        textView.isScrollEnabled = false
        textView.backgroundColor = .secondarySystemBackground
        textView.layer.cornerRadius = 8
        textView.textContainerInset = UIEdgeInsets(top: 10, left: 8, bottom: 10, right: 8)
        textView.accessibilityLabel = "Add a note (optional)"
        textView.accessibilityHint = "Enter a note to save with this item"
        textView.accessibilityIdentifier = "share-note"
        return textView
    }

    func updateUIView(_ textView: UITextView, context: Context) {
        textView.isEditable = editable
        // Rewriting text while a marked range is active would corrupt IME
        // composition; an identical value must not move the caret.
        if textView.markedTextRange == nil, textView.text != session.text {
            textView.text = session.text
        }
        context.coordinator.applyFocusRequest(focusRequest, to: textView)
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        let session: ShareNoteSession
        private var handledFocusRequest = 0
        init(session: ShareNoteSession) { self.session = session }
        func textViewDidChange(_ textView: UITextView) { session.text = textView.text }

        // The Add a note button increments a counter. A new
        // request focuses the editor on the next runloop pass, after the
        // current layout cycle; an already-handled or stale value can never
        // steal focus back once the user resigned it, and the initial 0
        // leaves the keyboard untouched at launch.
        func applyFocusRequest(_ request: Int, to textView: UITextView) {
            guard request > handledFocusRequest else { return }
            handledFocusRequest = request
            DispatchQueue.main.async {
                guard textView.isEditable else { return }
                textView.becomeFirstResponder()
            }
        }
    }
}

// The sheet always shows what was actually offered, never a success state.
// Save once after the user taps Save.
private struct ShareDraftSheet: View {
    @ObservedObject var session: ShareNoteSession
    let drafts: [ItemPartDraft]
    let saving: Bool
    let save: () -> Void
    let cancel: () -> Void
    @State private var noteFocusRequest = 0
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(drafts, id: \.part.id) { DraftPreview(draft: $0) }
                    VStack(alignment: .leading, spacing: 6) {
                        // An explicit, always-visible trigger: some hosts do not
                        // deliver first-responder status on a plain area tap, so
                        // the button asks the mounted UITextView to focus.
                        Button { noteFocusRequest += 1 } label: {
                            Label("Add a note (optional)", systemImage: "square.and.pencil")
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                        .accessibilityLabel("Edit note")
                        .accessibilityIdentifier("share-note-edit")
                        .disabled(saving)
                        ZStack(alignment: .topLeading) {
                            NoteEditor(session: session, editable: !saving,
                                       focusRequest: noteFocusRequest)
                                .frame(minHeight: 96)
                            if session.text.isEmpty {
                                Text("Add a note…")
                                    .font(.body).foregroundStyle(.tertiary)
                                    .padding(.top, 10).padding(.leading, 14)
                                    .allowsHitTesting(false)
                            }
                        }
                    }
                    if saving { ProgressView("Saving files…") }
                }.padding(22).frame(maxWidth: 580, alignment: .leading)
            }
            .navigationTitle("Save to Jianxiang").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    // Cancelling while a save is in flight would race its
                    // completion callback; the button is disabled and the
                    // controller guards as well, so the two can never run.
                    Button("Cancel", action: cancel).disabled(saving)
                        .accessibilityIdentifier("share-cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(saving ? "Saving…" : "Save", action: save)
                        .disabled(saving).accessibilityIdentifier("share-save")
                }
            }
        }
    }
}

final class ShareViewController: UIViewController {
    private let engine = SyncEngine()
    private let session = ShareNoteSession()
    private var started = false
    private var stage: ShareImport.Stage?
    private var store: LocalStore?
    private var saving = false

    private func draftSheet(saving: Bool) -> ShareDraftSheet {
        ShareDraftSheet(session: session, drafts: stage?.drafts ?? [], saving: saving,
                        save: { [weak self] in self?.saveNote() },
                        cancel: { [weak self] in self?.cancel() })
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        show(AnyView(ProgressView("Reading shared content…")))
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !started else { return }
        started = true
        let items = (extensionContext?.inputItems as? [NSExtensionItem]) ?? []
        Task { [weak self] in
            guard let self else { return }
            do {
                let store = try LocalStore.open()
                self.store = store
                let staged = try await ShareImport.stage(items, store: store)
                self.stage = staged
                show(AnyView(draftSheet(saving: false)))
            } catch {
                show(AnyView(failure(error.localizedDescription, retryable: true)))
            }
        }
    }

    private func saveNote() {
        guard !saving, let stage, let store else { return }
        // Snapshot the note when the user taps Save. The session keeps
        // the identical string for any edit or retry after a failure.
        let note = session.text
        saving = true
        show(AnyView(draftSheet(saving: true)))
        Task { [weak self] in
            guard let self else { return }
            do {
                let record = try ShareImport.save(stage.drafts, note: note,
                                                  notePartID: stage.notePartID,
                                                  recordID: stage.recordID, store: store)
                stage.cleanup()
                self.stage = nil
                // The receipt shows and the extension may return at once; image
                // indexing continues detached. If the system ends the session
                // first, the app indexes the missing sidecars on next resume.
                Task.detached { await NativeLibrary.indexImages(record, store: store) }
                let sync = { [engine, store] in Task { _ = await engine.flush(store, connection: .current) } }
                show(AnyView(ReceiptView(store: store, record: record, shared: true,
                                         sync: { _ = sync() }, finish: { [weak self] in self?.finish() })))
                _ = sync()
            } catch {
                self.saving = false
                show(AnyView(failure(error.localizedDescription, retryable: false)))
            }
        }
    }

    private func failure(_ message: String, retryable: Bool) -> some View {
        VStack(spacing: 20) {
            Text("Could not save").font(.headline)
            Text(message).multilineTextAlignment(.center)
            if retryable {
                Button("Read again") { self.started = false; self.viewDidAppear(false) }
            } else {
                Button("Back to editing") { [weak self] in self?.backToDraft() }
            }
            Button("Close") { self.finish() }
        }.padding()
    }

    // The drafts and the note stay in session state, so a failed save returns
    // to an editable sheet showing exactly what was submitted.
    private func backToDraft() {
        guard stage != nil else { finish(); return }
        show(AnyView(draftSheet(saving: false)))
    }

    private func cancel() {
        guard !saving else { return }
        stage?.cleanup()
        stage = nil
        let error = NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError)
        extensionContext?.cancelRequest(withError: error)
    }

    private func finish() {
        stage?.cleanup()
        stage = nil
        extensionContext?.completeRequest(returningItems: nil)
    }

    private func show(_ content: AnyView) {
        for child in children {
            child.willMove(toParent: nil); child.view.removeFromSuperview(); child.removeFromParent()
        }
        let host = UIHostingController(rootView: content)
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)
    }
}
