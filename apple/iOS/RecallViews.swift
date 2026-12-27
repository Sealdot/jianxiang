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

struct LivePageLink: View {
    let url: URL
    var body: some View {
        Link(destination:url) {
            VStack(alignment:.leading,spacing:4) {
                Label("Open live webpage",systemImage:"arrow.up.right.square")
                Text("The page may have changed since you saved it.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .accessibilityLabel(Text(verbatim:"Open live webpage, \(url.absoluteString)"))
        .accessibilityHint("The page may have changed since you saved it.")
    }
}

struct PassageCard: View {
    @EnvironmentObject var inbox: Inbox
    let row: LibraryRow
    let hit: LocalSearchField
    let passage: SavedPassage?
    @State private var preview: URL?
    @State private var directory: URL?
    @State private var issue = ""
    @State private var preparing = false

    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            Text(verbatim:passage.map { row.originLabel($0.field) } ?? hit.label).font(.subheadline.weight(.medium))
                .foregroundStyle(JournalStyle.accent)
            Group {
                if passage?.repeated == true { Text(verbatim:hit.value) }
                else { HighlightedQuote(hit:hit) }
            }.font(.system(.body,design:.serif))
                .lineSpacing(4).textSelection(.enabled)
                .frame(maxWidth:.infinity,alignment:.leading)
                .accessibilityIdentifier("source-passage")
            if let passage {
                let saved = passage.field
                if passage.repeated {
                    Text("This excerpt repeats, so we can’t pinpoint one match. Read the saved text from the beginning.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if passage.range != nil || passage.repeated {
                    NavigationLink {
                        PassageReader(text:saved.value,match:passage.range)
                            .navigationTitle(saved.label == "Original text" ? "My note" : "Saved text")
                            .navigationBarTitleDisplayMode(.inline)
                    } label: {
                        Label(saved.label == "Original text" ? "Read saved note text" : "Read saved text",
                              systemImage:passage.repeated ? "doc.plaintext" : "text.magnifyingglass")
                    }
                    .accessibilityIdentifier("read-in-context")
                }
                if let file = passage.file {
                    if row.hasText(file), row.copy.errors[file.id] != nil, saved.label != "Link" {
                        Text("Showing the last saved text.").font(.footnote).foregroundStyle(.secondary)
                    }
                    if !passage.repeated, let url = file.livePageURL {
                        LivePageLink(url:url)
                        Text(verbatim:url.absoluteString).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    } else if file.url.isFileURL, file.kind == "Image" || file.kind == "PDF" {
                        Button(file.kind == "PDF" ? "Open original PDF" : "Open original image",
                               systemImage:file.kind == "PDF" ? "doc" : "photo") { open(file) }
                            .disabled(preparing)
                    }
                }
            } else if hit.label != "AI analysis" && hit.label != "Topic" {
                Text("Saved excerpt. Its location could not be verified.").font(.footnote).foregroundStyle(.secondary)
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

struct PassageReader: UIViewRepresentable {
    let text: String
    let match: NSRange?

    final class TextView: UITextView {
        var initialMatch: NSRange?

        override func layoutSubviews() {
            super.layoutSubviews()
            guard let match = initialMatch, bounds.width > 0, bounds.height > 0 else { return }
            initialMatch = nil
            layoutManager.ensureLayout(for:textContainer)
            let glyphs = layoutManager.glyphRange(forCharacterRange:match,actualCharacterRange:nil)
            let target = layoutManager.boundingRect(forGlyphRange:glyphs,in:textContainer)
            let top = -adjustedContentInset.top
            let bottom = max(top,contentSize.height - bounds.height + adjustedContentInset.bottom)
            let offset = target.minY + textContainerInset.top - bounds.height * 0.25
            setContentOffset(CGPoint(x:contentOffset.x,y:min(max(offset,top),bottom)),animated:false)
        }
    }

    func makeUIView(context: Context) -> TextView {
        let view=TextView(usingTextLayoutManager:false)
        view.isEditable=false
        view.textContainerInset=UIEdgeInsets(top:22,left:16,bottom:36,right:16)
        view.adjustsFontForContentSizeCategory=true
        view.accessibilityIdentifier="saved-passage-reader"
        return view
    }

    func updateUIView(_ view:TextView, context:Context) {
        let font = UIFont.preferredFont(forTextStyle:.body,compatibleWith:view.traitCollection)
        let color = UIColor.systemYellow.withAlphaComponent(0.4)
        let content = NSMutableAttributedString(string:text, attributes:[
            .font:font, .foregroundColor:UIColor.label])
        if let match {
            content.addAttributes([.backgroundColor:color,.underlineStyle:NSUnderlineStyle.single.rawValue],range:match)
        }
        guard view.attributedText != content else { return }
        view.initialMatch=match
        view.attributedText=content
        view.setNeedsLayout()
    }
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
