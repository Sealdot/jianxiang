import SwiftUI

struct AskPane: View {
    @EnvironmentObject var mind: ThinkingSession
    @State private var history = false
    @State private var removing: Inquiry?
    @State private var adding = false
    @FocusState private var typing: Bool
    private func submit() {
        typing = false
        mind.ask(mind.question)
    }
    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment:.leading,spacing:18) {
                    HStack {
                        JournalStyle.title("Ask")
                        Spacer()
                        Button("History") { history = true }
                        Button { mind.start() } label: { Image(systemName:"square.and.pencil").frame(width:36,height:44) }
                            .accessibilityLabel("New question")
                    }
                    if let pair=mind.current?.comparisonIDs {
                        let scopeCount=Set(pair + (mind.current?.included ?? [])).count
                        Menu {
                            Button("Search all notes") { mind.searchAllNotes() }
                        } label: {
                            Label("Comparing \(scopeCount) notes",systemImage:"chevron.down.circle")
                        }.accessibilityIdentifier("comparison-scope")
                    } else if let scope = mind.askScope {
                        let name = mind.index.topics.first(where:{ $0.id == scope })?.name ?? scope
                        Menu {
                            Button("Search all notes") { mind.searchAllNotes() }
                        } label: {
                            Label("Searching in #\(name)",systemImage:"chevron.down.circle")
                        }.accessibilityIdentifier("ask-scope")
                    }
                    if let chat = mind.current, let last = chat.rounds.last {
                        ForEach(chat.rounds.dropLast()) { round in
                            DisclosureGroup {
                                RoundView(round:round,prior:[],editable:false).padding(.vertical,10)
                            } label: {
                                Text(verbatim:round.question).font(.system(.headline,design:.serif)).foregroundStyle(JournalStyle.ink)
                            }
                        }
                        Divider()
                        let seen = chat.rounds.dropLast().flatMap(\.sources)
                        RoundView(round:last,prior:seen,editable:true).id("active-\(last.id)")
                        Divider()
                        JournalStyle.kicker("Go further")
                        if chat.comparisonIDs != nil {
                            Button(chat.comparisonByMeaning == true ? "Find more related ideas" : "Look beyond these notes",systemImage:"magnifyingglass") {
                                mind.searchBeyondComparison()
                            }.accessibilityIdentifier("ask-beyond")
                            if !mind.comparisonNotice.isEmpty { Text(mind.comparisonNotice).font(.footnote).foregroundStyle(.secondary) }
                        }
                        Button("Add evidence",systemImage:"plus") { adding = true }.accessibilityIdentifier("add-evidence")
                        if last.sources.isEmpty && chat.topic == nil && chat.comparisonIDs == nil {
                            Button("Use my five latest text notes") { mind.ask(last.question,recent:true) }
                        }
                        ForEach(chat.suggestions,id:\.self) { question in
                            Button(question) { mind.ask(question) }
                        }
                        if chat.comparisonIDs == nil {
                            Button("Search again for new notes",systemImage:"arrow.clockwise") { mind.ask(last.question) }
                        }
                    } else {
                        Text("What would you like to understand?").font(.system(.title,design:.serif))
                        Text("Each question searches your notes and extracted text on this device. Review the passages before asking AI to synthesize them.")
                            .foregroundStyle(.secondary)
                        if mind.askScope == nil && mind.notes.contains(where:{ !$0.text.isEmpty }) {
                            Button("Reflect on my latest notes",systemImage:"text.magnifyingglass") {
                                mind.ask("What patterns stand out across my latest notes?",recent:true)
                            }.accessibilityIdentifier("ask-recent")
                        }
                        if let scope = mind.askScope {
                            let label = mind.index.topics.first { $0.id == scope }?.name ?? scope
                            Button("What do these notes say about \(label)?") { mind.ask("What do these notes say about \(label)?") }
                        } else if !mind.visible.isEmpty {
                            JournalStyle.kicker("Explore a topic")
                            ForEach(mind.visible.prefix(5)) { topic in
                                Button {
                                    mind.start(topic.id)
                                    mind.ask("What connects my notes on \(topic.name)?")
                                } label: { Label(topic.name,systemImage:"arrow.up.right") }
                            }
                        } else {
                            Button("Write a note",systemImage:"square.and.pencil") { mind.tab = .focus }
                        }
                    }
                }.frame(maxWidth:720,alignment:.leading).padding(.horizontal,20).padding(.bottom,32).frame(maxWidth:.infinity)
            }.scrollDismissesKeyboard(.interactively)
            .onChange(of:mind.current?.rounds.last?.id) { _, value in
                if let value { withAnimation { proxy.scrollTo("active-\(value)",anchor:.top) } }
            }
        }
        .safeAreaInset(edge:.bottom) {
            HStack(alignment:.bottom) {
                TextField(mind.current == nil ? "Ask about your notes…" : "Ask a follow-up…",text:$mind.question,axis:.vertical)
                    .focused($typing).lineLimit(1...5).padding(.horizontal,14).padding(.vertical,12)
                    .background(.background,in:RoundedRectangle(cornerRadius:18)).accessibilityIdentifier("ask-input")
                Button(action:submit) {
                    Image(systemName:"arrow.up").font(.title3.bold()).frame(width:44,height:44)
                        .foregroundStyle(JournalStyle.paper).background(JournalStyle.ink,in:Circle())
                }.accessibilityLabel("Search notes").accessibilityIdentifier("ask-submit")
                    .disabled(mind.question.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty || mind.waiting != nil)
            }.padding(12).background(.bar)
        }.background(JournalStyle.paper)
        .sheet(isPresented:$adding) { EvidencePicker() }
        .sheet(isPresented:$history) {
            NavigationStack {
                List {
                    Button("New question",systemImage:"square.and.pencil") { mind.start(); history = false }
                    ForEach(mind.state.threads) { chat in
                        Button {
                            mind.open(chat); history = false
                        } label: {
                            VStack(alignment:.leading,spacing:5) {
                                Text(verbatim:chat.title).foregroundStyle(.primary)
                                Text("\(chat.rounds.count) rounds").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .swipeActions(allowsFullSwipe:false) {
                            Button("Delete",role:.destructive) { removing = chat }
                        }
                    }
                    Text("Questions, answers and selected excerpts stay in this library on this device.").font(.footnote)
                }.confirmationDialog("Delete this conversation and its saved answers?",isPresented:Binding(
                    get:{ removing != nil },set:{ if !$0 { removing = nil } }),titleVisibility:.visible,presenting:removing) { thread in
                    Button("Delete conversation",role:.destructive) { mind.deleteThread(thread.id) }
                    Button("Cancel",role:.cancel) {}
                } message: { _ in Text("This removes the conversation from History and Knowledge. Original notes stay in your library.") }
                .navigationTitle("History").toolbar { Button("Done") { history = false } }
            }
        }
    }
}

struct RoundView: View {
    @EnvironmentObject var mind: ThinkingSession
    @EnvironmentObject var inbox: Inbox
    let round: Round
    let prior: [Evidence]
    let editable: Bool
    private func samePassage(_ source:Evidence) -> Bool {
        prior.contains { $0.id == source.id && $0.passage == source.passage }
    }
    private func sourceRow(_ source: Evidence) -> some View {
        let cited = round.cited.contains { $0.id == source.id }
        let row = inbox.rows.first { $0.id == source.id }
        let field = row?.locate(source)
        return VStack(alignment:.leading,spacing:5) {
            NavigationLink {
                SourcePassage(source:source,cited:cited)
            } label: {
                HStack(spacing:10) {
                    VStack(alignment:.leading,spacing:4) {
                        Text(row == nil ? "View saved excerpt" : "View source").font(.headline)
                        if let date=source.date { Text(date,style:.date).font(.caption).foregroundStyle(.secondary) }
                    }
                    Spacer(minLength:0)
                    if cited {
                        Image(systemName:"checkmark.seal.fill").foregroundStyle(JournalStyle.accent)
                            .accessibilityLabel("Cited by AI")
                    }
                    Image(systemName:"chevron.forward").font(.caption.weight(.semibold))
                        .accessibilityHidden(true)
                }.frame(minHeight:44).contentShape(Rectangle())
            }.accessibilityIdentifier("ask-view-source")
            if let row, let field {
                Text(verbatim:row.originLabel(field)).font(.caption).foregroundStyle(JournalStyle.accent)
            } else {
                Text(row == nil ? "The note is unavailable." : "Saved excerpt · location unverified")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let row {
                if let warning = row.sourceCoverage { Text(warning).font(.caption).foregroundStyle(.secondary) }
                if let reading = mind.state.readings[row.id], reading.fingerprint != row.note.fingerprint {
                    Text("Previous analysis · source text changed").font(.caption).foregroundStyle(JournalStyle.accent)
                }
            }
            HighlightedQuote(hit:source.quote).font(.callout).foregroundStyle(JournalStyle.ink)
                .lineLimit(6).textSelection(.enabled)
        }
    }
    @State private var review = false
    var body: some View {
        VStack(alignment:.leading,spacing:15) {
            Text(verbatim:round.question).font(.system(.title2,design:.serif,weight:.semibold)).textSelection(.enabled)
            if let answer = round.revision {
                JournalStyle.kicker("AI synthesis · \(round.cited.count) cited")
                Text(verbatim:answer.body).textSelection(.enabled)
                Text(verbatim:answer.change).foregroundStyle(.secondary).textSelection(.enabled)
            }
            if round.sources.isEmpty {
                Text("No matching passage yet. Try words from the original or add evidence below.").foregroundStyle(.secondary)
            } else {
                let old = round.sources.filter { samePassage($0) }
                let fresh = round.sources.filter { !samePassage($0) }
                if !fresh.isEmpty {
                    JournalStyle.kicker(prior.isEmpty ? "On this iPhone · \(fresh.count) \(fresh.count == 1 ? "passage" : "passages")" : "\(fresh.count) new \(fresh.count == 1 ? "passage" : "passages")")
                    ForEach(fresh) { source in sourceRow(source) }
                }
                if !old.isEmpty {
                    DisclosureGroup {
                        ForEach(old) { source in sourceRow(source).padding(.vertical,6) }
                    } label: {
                        Text("\(fresh.isEmpty ? "Same" : "Earlier") \(old.count) \(old.count == 1 ? "passage" : "passages")")
                            .font(.subheadline.weight(.medium))
                    }.accessibilityIdentifier("earlier-passages")
                    if fresh.isEmpty && round.revision == nil {
                        Text(mind.current?.comparisonIDs == nil ? "No new passages. Add evidence or try another question." : "Still comparing the same notes. Look beyond them to find another perspective.").font(.callout).foregroundStyle(.secondary)
                    }
                }
                if editable {
                    if mind.configured {
                        Button {
                            review = true
                        } label: {
                            Label(round.revision == nil ? (mind.current?.comparisonIDs == nil ? "Summarize with AI" : "Compare with AI") : "Refine with AI",systemImage:"sparkles")
                                .frame(maxWidth:.infinity).padding(.vertical,4)
                        }.buttonStyle(.borderedProminent).accessibilityIdentifier("ask-refine")
                    }
                    Button(round.saved ? "Remove from Knowledge" : (round.revision == nil ? "Save passages to Knowledge" : "Save to Knowledge"),systemImage:round.saved ? "bookmark.fill" : "bookmark") {
                        mind.keep(round)
                    }.accessibilityIdentifier("keep-answer")
                    if !mind.configured {
                        Button("Set up AI for a written answer (optional)",systemImage:"sparkles") {
                            mind.showSettings = true
                        }.font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("ask-refine")
                    }
                }
            }
        }.sheet(isPresented:$review) { ReviewAnswer(round:round) }
    }
}

private struct ReviewAnswer: View {
    @EnvironmentObject var mind: ThinkingSession
    @Environment(\.dismiss) private var dismiss
    let round: Round
    @State private var selected: Set<String>
    @State private var prior = false
    @State private var failure = ""
    init(round:Round) {
        self.round = round
        _selected = State(initialValue:Set(round.sources.map(\.id)))
    }
    var body: some View {
        let previous = mind.previous(for:round)
        NavigationStack {
            List {
                Section("Your question") {
                    Text(verbatim:round.question)
                    Text("Only this question and checked text go to \(mind.providerName). API charges may apply.").font(.footnote)
                }
                if !previous.isEmpty {
                    Section {
                        Toggle("Include previous exchange",isOn:$prior)
                        Text(verbatim:previous).font(.callout).foregroundStyle(.secondary)
                    }
                }
                Section("Choose passages") {
                    ForEach(round.sources) { source in
                        Toggle(isOn:Binding(get:{ selected.contains(source.id) },set:{ value in
                            if value { selected.insert(source.id) } else { selected.remove(source.id) }
                        })) { Text(verbatim:source.passage).font(.callout).fixedSize(horizontal:false,vertical:true) }
                    }
                }
            }.disabled(mind.waiting != nil)
            .safeAreaInset(edge:.bottom) {
                VStack {
                    if !failure.isEmpty { Text(failure).foregroundStyle(.red).font(.footnote) }
                    Button {
                        failure = ""
                        Task {
                            do { try await mind.refine(round,selected:selected,includePrevious:prior); dismiss() }
                            catch { failure = error.localizedDescription }
                        }
                    } label: {
                        Text(mind.waiting == nil ? "Send selected text" : "Refining…").frame(maxWidth:.infinity)
                    }.buttonStyle(.borderedProminent).disabled(mind.waiting != nil || selected.isEmpty)
                }.padding().background(.bar)
            }.navigationTitle("Review before sending").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Cancel") { dismiss() }.disabled(mind.waiting != nil) }
            .interactiveDismissDisabled(mind.waiting != nil)
        }
    }
}

private struct EvidencePicker: View {
    @EnvironmentObject var mind: ThinkingSession
    @EnvironmentObject var inbox: Inbox
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var query = ""
    @State private var failure = ""
    @State private var alsoTag = false
    private func add(_ doc: NoteInput) {
        mind.includeEvidence(doc,alsoTag:alsoTag)
        dismiss()
    }
    var body: some View {
        NavigationStack {
            List {
                if let scope = mind.askScope {
                    let title = mind.index.topics.first { $0.id == scope }?.name ?? scope
                    Section {
                        Toggle("Also add to #\(title)",isOn:$alsoTag).accessibilityIdentifier("evidence-tag")
                    } footer: {
                        Text(alsoTag ? "Adds the note to this topic and uses it as evidence." : "Use as evidence only. The note’s topics won’t change.")
                    }
                }
                Section("New evidence") {
                    TextField("Write a note…",text:$text,axis:.vertical).lineLimit(3...8)
                    Button("Save note and search again") {
                        guard let store = inbox.store else { return }
                        do {
                            var draft = PhoneDraft()
                            draft.edit(text)
                            guard draft.webLinks?.first?.address != text else { throw ThinkingError("Add a few words about this link.") }
                            let item = try QuickCapture.save(draft,in:store)
                            inbox.refresh()
                            inbox.kick()
                            if let note = inbox.rows.first(where:{ $0.id == item.record.id }) { add(note.note) }
                        } catch { failure = error.localizedDescription }
                    }.disabled(text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                    if !failure.isEmpty { Text(failure).foregroundStyle(.red) }
                    Text("Saves a note in this library. Nothing goes to AI until you review it.").font(.footnote)
                }
                Section("Choose an existing note") {
                    TextField("Search notes",text:$query)
                    let lookup = RecallQuery(query)
                    ForEach(mind.notes) { note in
                        let hit = lookup.hit(in:note.passages)
                        if !note.passages.isEmpty && (lookup.phrases.isEmpty || hit != nil) {
                            Button { add(note) } label: {
                                if let hit { HighlightedQuote(hit:hit).lineLimit(3) }
                                else { Text(verbatim:note.passages.first?.value ?? "").lineLimit(3) }
                            }
                        }
                    }
                }
            }.navigationTitle("Add evidence").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Cancel") { dismiss() } }
        }
    }
}

// Show the exact cited text before any model interpretation. Retain the
// snapshot warning if the original no longer contains the selected words.
struct SourcePassage: View {
    private let noteID: String
    let source: Evidence
    let cited: Bool
    @EnvironmentObject var inbox: Inbox

    init(row:LibraryRow?=nil,source:Evidence,cited:Bool) {
        noteID = row?.id ?? source.id
        self.source = source
        self.cited = cited
    }

    var body: some View {
        let row = inbox.rows.first { $0.id == noteID }
        return ScrollView {
            VStack(alignment:.leading,spacing:16) {
                JournalStyle.kicker(cited ? "Quoted in this answer" : "Matched passage")
                if let row, let current = row.locate(source) {
                    PassageCard(row:row,hit:source.quote,passage:SavedPassage(row:row,hit:source.quote,located:current))
                } else {
                    Label(row == nil ? "Saved excerpt. The note is unavailable." :
                          "Saved excerpt. The source text may have changed or the location cannot be verified.",
                          systemImage:"exclamationmark.triangle")
                        .font(.footnote)
                    HighlightedQuote(hit:source.quote).textSelection(.enabled)
                        .accessibilityIdentifier("source-passage")
                }
                if let row {
                    if let coverage=row.sourceCoverage { Text(coverage).font(.footnote).foregroundStyle(.secondary) }
                    if let limit=row.noteAnalysisLimit { Text(limit).font(.footnote).foregroundStyle(.secondary) }
                    NavigationLink {
                        NoteInspector(row:row,evidence:source)
                    } label: { Label("View note",systemImage:"note.text") }
                }
                if let date = source.date { Text(date,style:.date).font(.caption).foregroundStyle(.secondary) }
            }.frame(maxWidth:720,alignment:.leading).padding(20)
        }.background(JournalStyle.paper)
            .navigationTitle("Source").navigationBarTitleDisplayMode(.inline)
    }
}

private extension Evidence {
    var quote: LocalSearchField {
        LocalSearchField(label:field ?? "Saved passage",value:passage,partID:partID,matched:matched)
    }
}
