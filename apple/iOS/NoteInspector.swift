import SwiftUI

struct ActionPlan: View {
    @EnvironmentObject var mind: ThinkingSession
    let row: LibraryRow
    @State private var choosing = false
    @State private var day = Date()
    var body: some View {
        if let r = mind.state.readings[row.id], !r.thought.action.isEmpty {
            VStack(alignment:.leading,spacing:10) {
                HStack {
                    if let date = r.actionDate ?? r.thought.proposedDate {
                        Text(date,format:.dateTime.weekday().month().day().year()).font(.subheadline.weight(.medium))
                    }
                    Text(r.done ? "Done" : r.dismissed ? "Ignored" : r.actionDate == nil ? "Proposed" : "Confirmed")
                        .font(.caption).foregroundStyle(JournalStyle.accent)
                }
                Text(verbatim:r.thought.action).font(.body).strikethrough(r.done)
                HStack {
                    if r.dismissed || r.done {
                        Button("Restore") { mind.update { $0.readings[row.id]?.done = false; $0.readings[row.id]?.dismissed = false } }
                    } else {
                        Button(r.actionDate == nil ? "Review date" : "Edit") {
                            day = r.actionDate ?? r.thought.proposedDate ?? Date()
                            choosing = true
                        }
                        Button("Done") { mind.update { $0.readings[row.id]?.done = true } }
                        Button("Ignore") { mind.update { $0.readings[row.id]?.dismissed = true } }
                    }
                }.buttonStyle(.bordered).font(.subheadline)
            }.sheet(isPresented:$choosing) {
                NavigationStack {
                    Form {
                        Text(verbatim:r.thought.action)
                        DatePicker("Date",selection:$day,displayedComponents:.date).datePickerStyle(.graphical)
                        Text("This plan stays in Focus. No system calendar event or reminder will be created.").font(.footnote)
                    }.navigationTitle("Review date").navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement:.cancellationAction) { Button("Cancel") { choosing = false } }
                        ToolbarItem(placement:.confirmationAction) {
                            Button("Confirm") {
                                if mind.update({ $0.readings[row.id]?.actionDate = Calendar.current.startOfDay(for:day) }) { choosing = false }
                            }
                        }
                    }
                }
            }
        }
    }
}

struct NoteInspector: View {
    @EnvironmentObject var inbox: Inbox
    @EnvironmentObject var mind: ThinkingSession
    private let noteID: String
    private let part: String?
    let hit: LocalSearchField?
    let evidence: Evidence?
    init(row:LibraryRow,part:String?=nil,hit:LocalSearchField?=nil,evidence:Evidence?=nil) {
        noteID = row.id
        self.part = part
        self.hit = hit
        self.evidence = evidence
    }
    @State private var reviewing = false
    @State private var setup = false
    @State private var tagging = false
    @State private var tag = ""
    var body: some View {
        if let inspection = NoteInspection(noteID:noteID,in:inbox.rows,part:part,hit:hit,evidence:evidence) {
            content(inspection)
        } else {
            ScrollView {
                VStack(alignment:.leading,spacing:16) {
                    Label("This note is unavailable.",systemImage:"exclamationmark.triangle")
                    if let excerpt = hit?.value ?? evidence?.passage {
                        JournalStyle.kicker("Saved excerpt")
                        Text(verbatim:excerpt).textSelection(.enabled)
                    }
                }.padding(20)
            }.navigationTitle("Note").navigationBarTitleDisplayMode(.inline)
        }
    }

    private var optionalSetup: some View {
        Button("Set up AI for note analysis (optional)",systemImage:"key") { setup = true }
            .font(.footnote).foregroundStyle(.secondary)
    }

    private func content(_ inspection: NoteInspection) -> some View {
        let row = inspection.row
        return ScrollView {
            VStack(alignment:.leading,spacing:18) {
                if let date = row.captured { Text(date,style:.date).font(.subheadline).foregroundStyle(.secondary) }
                if let hit {
                    PassageCard(row:row,hit:hit,passage:inspection.passage)
                    let others = inspection.others
                    if !others.isEmpty {
                        DisclosureGroup("Also found in this note (\(others.count))") {
                            ForEach(others,id:\.hit.partID) { other in
                                PassageCard(row:row,hit:other.hit,passage:other.passage).padding(.top,8)
                            }
                        }
                    }
                }
                RelatedNote(text:hit?.value ?? row.note.text,excluding:row.id)
                if !row.sources.isEmpty { SourceDetails(row:row) }
                if let coverage=row.sourceCoverage {
                    Text(coverage).font(.footnote).foregroundStyle(JournalStyle.accent)
                }
                if let limit=row.noteAnalysisLimit {
                    Text(limit).font(.footnote).foregroundStyle(.secondary)
                }
                if let result = mind.state.readings[row.id] {
                    if result.fingerprint != row.note.fingerprint {
                        Text("Previous analysis · source text changed").foregroundStyle(JournalStyle.accent)
                        if let error=mind.errors[row.id] { Text(error).font(.footnote) }
                        Group {
                            if mind.configured {
                                Button("Update analysis",systemImage:"arrow.clockwise") { reviewing=true }
                            } else { optionalSetup }
                        }.disabled(mind.readingSources || mind.runningBatch || mind.jobs.contains(row.id))
                    }
                    JournalStyle.kicker("AI · " + result.thought.category)
                    Text(verbatim:result.thought.title).font(.system(.title,design:.serif,weight:.semibold))
                    Text(verbatim:result.thought.takeaway).textSelection(.enabled)
                    Button(result.kept ? "Remove from Knowledge" : "Save to Knowledge", systemImage:result.kept ? "bookmark.fill" : "bookmark") {
                        mind.update { $0.readings[row.id]?.kept.toggle() }
                    }
                    ActionPlan(row:row)
                    if mind.meaningEnabled {
                        if mind.jobs.contains(row.id) {
                            ProgressView("Finding related notes…")
                        } else if mind.index.meanings.contains(row.id) {
                            Label("Included in AI connections",systemImage:"point.3.connected.trianglepath.dotted")
                                .font(.footnote).foregroundStyle(.secondary)
                        } else if mind.canConnectExisting(row.note) {
                            Text("Use Analyze notes in Library or Revisit notes to add AI connections without repeating the analysis.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                } else if !row.note.text.isEmpty {
                    if mind.jobs.contains(row.id) || mind.state.pending[row.id] != nil {
                        ProgressView(mind.jobs.contains(row.id) ? "Analyzing…" : "Waiting for the undo period…")
                    } else if mind.configured {
                        if let error = mind.errors[row.id] { Text(error).foregroundStyle(JournalStyle.accent) }
                        Button(row.textOnly ? "Analyze my text only" : (mind.errors[row.id] == nil ? "Analyze with AI" : "Retry with AI"),systemImage:"sparkles") {
                            reviewing = true
                        }.buttonStyle(.borderedProminent).accessibilityIdentifier("review-analysis")
                    } else {
                        optionalSetup
                    }
                }
                let related = mind.visible.filter { $0.members.contains(row.id) }
                JournalStyle.kicker("Topics")
                ForEach(related) { topic in
                    HStack {
                        Text(topic.name)
                        Spacer()
                        Text("\(topic.members.count)").foregroundStyle(.secondary)
                    }
                }
                Button("Tag",systemImage:"plus") { tag = ""; tagging = true }
                Divider()
                if !row.originalText.isEmpty {
                    JournalStyle.kicker("My note")
                    Text(verbatim:row.originalText).textSelection(.enabled)
                }
                if let store = inbox.store {
                    NavigationLink {
                        LocalRecordDetail(store:store,record:row.record,sync:inbox.kick,highlightPartID:inspection.detailPart)
                            .safeAreaInset(edge:.top,spacing:0) {
                                if row.linkFiles.contains(where:{ $0.livePageURL != nil }) {
                                    Text("Web links open the live page. Its content may have changed.")
                                        .font(.footnote).foregroundStyle(.secondary)
                                        .frame(maxWidth:.infinity,alignment:.leading)
                                        .padding(12).background(.bar)
                                }
                            }
                            .navigationTitle("Note details").navigationBarTitleDisplayMode(.inline)
                            .onDisappear { inbox.refresh() }
                    } label: { Label("Attachments & note details",systemImage:"doc.text.magnifyingglass") }
                }
            }.frame(maxWidth:720,alignment:.leading).padding(20).frame(maxWidth:.infinity,alignment:.leading)
        }.background(JournalStyle.paper).navigationTitle("Note").navigationBarTitleDisplayMode(.inline)
        .alert("Add a topic",isPresented:$tagging) {
            TextField("Topic name",text:$tag)
            Button("Add") { mind.tag(tag,note:row.id) }
            Button("Cancel",role:.cancel) {}
        }.sheet(isPresented:$setup) { AISettings() }
        .sheet(isPresented:$reviewing) {
            NavigationStack {
                List {
                    Text(mind.meaningEnabled ? "Send this text and capture time to \(mind.providerName) for analysis, then the text alone for AI connections. API charges may apply." : "Send only this text and its capture time to \(mind.providerName) for analysis. API charges may apply.")
                    if mind.state.readings[row.id] != nil { Text("New insights will replace this note’s previous analysis. Saved choices stay.") }
                    if let limit=row.noteAnalysisLimit { Text(limit).foregroundStyle(.secondary) }
                    Text(verbatim:row.note.excerpt)
                }.navigationTitle("Review note").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement:.cancellationAction) { Button("Cancel") { reviewing = false } }
                    ToolbarItem(placement:.confirmationAction) {
                        Button("Send to AI") {
                            reviewing = false
                            Task { await mind.analyze(row.note,refresh:mind.state.readings[row.id] != nil) }
                        }.accessibilityIdentifier("send-analysis")
                    }
                }
            }
        }
    }
}

struct KnowledgeList: View {
    @EnvironmentObject var mind: ThinkingSession
    @EnvironmentObject var inbox: Inbox
    let query: String
    var body: some View {
        let ids = mind.libraryTopic.map { Set($0.members) }
        let kept = inbox.rows.filter { row in
            guard let analysis = mind.state.readings[row.id], analysis.kept, ids?.contains(row.id) ?? true else { return false }
            return query.isEmpty || (analysis.thought.title + " " + analysis.thought.takeaway).localizedCaseInsensitiveContains(query)
        }
        let answers = mind.state.threads.flatMap(\.rounds).filter { turn in
            turn.saved && (ids == nil || turn.sources.contains(where:{ ids?.contains($0.id) == true })) &&
            (query.isEmpty || (turn.question + turn.answer).localizedCaseInsensitiveContains(query))
        }.sorted { $0.time > $1.time }
        if answers.isEmpty && kept.isEmpty {
            if query.isEmpty {
                ContentUnavailableView("No saved insights here",systemImage:"bookmark",
                    description:Text("Save a takeaway from a note or keep an answer from Ask."))
            } else {
                NoSearchMatches()
            }
        }
        ForEach(kept) { row in NoteLink(row:query.isEmpty ? row : row.forSearchResult()) }
        ForEach(answers) { turn in
            NavigationLink {
                ScrollView {
                    VStack(alignment:.leading,spacing:18) {
                        RoundView(round:turn,prior:[],editable:false)
                        if let chat = mind.state.threads.first(where:{ $0.rounds.contains(where:{ $0.id == turn.id }) }) {
                            Button("Remove from Knowledge") {
                                mind.update { state in
                                    if let i = state.threads.firstIndex(where:{ $0.id == chat.id }),
                                       let j = state.threads[i].rounds.firstIndex(where:{ $0.id == turn.id }) {
                                        state.threads[i].rounds[j].saved = false
                                    }
                                }
                            }.disabled(!mind.state.threads.flatMap(\.rounds).contains(where:{ $0.id == turn.id && $0.saved }))
                        }
                    }.padding(20)
                }.background(JournalStyle.paper).navigationTitle("Saved answer")
            } label: {
                VStack(alignment:.leading,spacing:6) {
                    Text(turn.time,format:.dateTime.month().day().hour().minute()).font(.caption).foregroundStyle(.secondary)
                    Text(verbatim:turn.question).font(.system(.headline,design:.serif))
                    Text(verbatim:turn.answer).font(.callout).lineLimit(3)
                }.padding(.vertical,5)
            }
        }
    }
}
