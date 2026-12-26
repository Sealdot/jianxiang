import SwiftUI
import QuickLook

struct HighlightedQuote: View {
    let hit: LocalSearchField
    private var text: AttributedString {
        var result = AttributedString(hit.value)
        if let match = hit.matched, let range = result.range(of:match) {
            result[range].foregroundColor = JournalStyle.accent
            result[range].backgroundColor = JournalStyle.accent.opacity(0.1)
            result[range].inlinePresentationIntent = .stronglyEmphasized
        }
        return result
    }
    var body: some View { Text(text) }
}

struct PassageCard: View {
    @EnvironmentObject var inbox: Inbox
    let row: LibraryRow
    let hit: LocalSearchField
    var field: LocalSearchField? = nil
    @State private var preview: URL?
    @State private var directory: URL?
    @State private var issue = ""
    @State private var preparing = false

    private var current: LocalSearchField? {
        field ?? row.searchFields.first {
            $0.label == hit.label && $0.partID == hit.partID && $0.value.contains(hit.value)
        }
    }

    var body: some View {
        let saved = current
        return VStack(alignment:.leading,spacing:12) {
            Text(verbatim:row.originLabel(saved ?? hit)).font(.subheadline.weight(.medium))
                .foregroundStyle(JournalStyle.accent)
            HighlightedQuote(hit:hit).font(.system(.body,design:.serif))
                .lineSpacing(4).textSelection(.enabled)
                .frame(maxWidth:.infinity,alignment:.leading)
                .accessibilityIdentifier("source-passage")
            if let saved {
                if let file = row.sources.first(where:{ $0.id == saved.partID }) {
                    if file.kind == "Link", ["http","https"].contains(file.url.scheme?.lowercased() ?? "") {
                        Link(destination:file.url) { Label("Open original link",systemImage:"arrow.up.right.square") }
                        Text(verbatim:file.url.absoluteString).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    } else if file.url.isFileURL, file.kind == "Image" || file.kind == "PDF" {
                        Button(file.kind == "PDF" ? "Open original PDF" : "Open original image",
                               systemImage:file.kind == "PDF" ? "doc" : "photo") { open(file) }
                            .disabled(preparing)
                    }
                    if row.copy.errors[file.id] != nil { Text("Showing the last saved copy.").font(.footnote) }
                }
                if saved.value != hit.value {
                    NavigationLink {
                        PassageReader(text:saved.value, hit:hit)
                            .navigationTitle(saved.label).navigationBarTitleDisplayMode(.inline)
                    } label: { Label("Read in context",systemImage:"text.magnifyingglass") }
                        .accessibilityIdentifier("read-in-context")
                }
            } else if hit.label != "AI analysis" && hit.label != "Topic" {
                Text("Saved excerpt. Search again to see the current text.").font(.footnote)
            }
            if !issue.isEmpty { Text(issue).font(.footnote).foregroundStyle(.secondary) }
        }
        .padding(16).background(JournalStyle.accent.opacity(0.065),in:RoundedRectangle(cornerRadius:12))
        .quickLookPreview($preview)
        .onChange(of:preview) { _, newValue in
            if newValue == nil, let directory {
                try? FileManager.default.removeItem(at:directory)
                self.directory = nil
            }
        }
    }

    private func open(_ file: SourceFile) {
        guard let store=inbox.store, !preparing else { return }
        let part = row.parts.first { $0.id == file.id }
        guard row.record.kind != "item" || part != nil else { issue="Original unavailable."; return }
        preparing=true
        issue=""
        Task {
            defer { preparing=false }
            do {
                let result = try await OriginalPreview.prepare(store:store,source:file.url,part:part,
                    fallbackName:row.record.filename ?? (file.kind == "PDF" ? "Original.pdf" : "Original.png"))
                directory=result.0
                preview=result.1
            } catch { issue=error.localizedDescription }
        }
    }
}

// Locate the exact snapshot first, then the matched words within that snapshot.
// TextKit uses UTF-16 offsets, including for emoji and composed characters.
struct PassageReader: UIViewRepresentable {
    let text: String
    let hit: LocalSearchField
    func makeUIView(context: Context) -> UITextView {
        let view=UITextView()
        view.isEditable=false
        view.textContainerInset=UIEdgeInsets(top:22,left:16,bottom:36,right:16)
        view.adjustsFontForContentSizeCategory=true
        let content = NSMutableAttributedString(string:text, attributes:[
            .font:UIFont.preferredFont(forTextStyle:.body), .foregroundColor:UIColor.label])
        guard let quote = text.range(of:hit.value) else { view.attributedText=content; return view }
        let match = hit.matched.flatMap { text.range(of:$0, range:quote) } ?? quote
        let range = NSRange(match,in:text)
        content.addAttributes([.backgroundColor:UIColor.systemYellow.withAlphaComponent(0.4),
                               .underlineStyle:NSUnderlineStyle.single.rawValue], range:range)
        view.attributedText=content
        DispatchQueue.main.async { view.scrollRangeToVisible(range) }
        return view
    }
    func updateUIView(_ view:UITextView, context:Context) {}
}

struct RelatedNote: View {
    @EnvironmentObject private var mind: ThinkingSession
    @EnvironmentObject private var inbox: Inbox
    let text: String
    var excluding: String? = nil
    @State private var result: RelatedPassage?
    @State private var dismissed = false

    private struct Search: Equatable {
        let text: String
        let count: Int
        let id: String?
    }

    var body: some View {
        let request = Search(text:String(text.suffix(1200)),count:mind.index.documents.count,id:excluding)
        VStack(spacing:0) {
            if !dismissed, let result, let row=inbox.rows.first(where:{ $0.id == result.id }) {
                HStack(spacing:12) {
                    NavigationLink {
                        NoteInspector(row:row,part:result.hit.partID,hit:result.hit)
                    } label: {
                        VStack(alignment:.leading,spacing:4) {
                            Text("Related · \(result.term)").font(.caption.weight(.semibold))
                                .foregroundStyle(JournalStyle.accent).lineLimit(1)
                            HighlightedQuote(hit:result.hit).font(.subheadline).lineLimit(2)
                                .foregroundStyle(JournalStyle.ink)
                        }.frame(maxWidth:.infinity,alignment:.leading)
                    }.accessibilityIdentifier("related-note")
                    Button { dismissed=true } label: {
                        Image(systemName:"xmark").frame(width:36,height:36)
                    }.foregroundStyle(.secondary).accessibilityLabel("Dismiss related note")
                }.padding(10).background(JournalStyle.paper,in:RoundedRectangle(cornerRadius:12))
            }
        }
        .task(id:request) {
            result=nil
            if request.text.isEmpty { dismissed=false; return }
            guard !dismissed, request.count > 0 else { return }
            do { try await Task.sleep(for:.milliseconds(420)) } catch { return }
            let notes=mind.index.documents
            let hidden=Set(mind.state.rules.compactMap { $0.value.hidden ? $0.key : nil })
            let pairs=mind.state.hiddenComparisons ?? []
            let work=Task.detached(priority:.utility) {
                RelatedPassage.find(for:request.text,excluding:request.id,notes:notes,hidden:hidden,hiddenPairs:pairs)
            }
            let found=await withTaskCancellationHandler(operation:{ await work.value },onCancel:{ work.cancel() })
            if !Task.isCancelled { result=found }
        }
    }
}
