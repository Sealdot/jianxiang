import SwiftUI

enum JournalStyle {
    static let ink = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? .init(white:0.95,alpha:1) :
            UIColor(red:0.15,green:0.13,blue:0.11,alpha:1) })
    static let accent = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ?
        UIColor(red:1,green:0.54,blue:0.43,alpha:1) : UIColor(red:0.73,green:0.18,blue:0.09,alpha:1) })
    static let paper = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ?
        UIColor(red:0.11,green:0.10,blue:0.09,alpha:1) : UIColor(red:0.967,green:0.947,blue:0.91,alpha:1) })
    static func title(_ text: String) -> some View {
        Text(text).font(.system(.largeTitle,design:.serif,weight:.semibold)).foregroundStyle(ink)
            .accessibilityAddTraits(.isHeader)
    }
    static func kicker(_ text: String) -> some View {
        Text(text.uppercased()).font(.caption.weight(.semibold)).tracking(1.1).foregroundStyle(.secondary)
    }
}

struct NoteLink: View {
    @EnvironmentObject var mind: ThinkingSession
    let row: LibraryRow
    var hit: LocalSearchField? = nil
    var body: some View {
        let reading = mind.state.readings[row.id]
        let stem = row.title.trimmingCharacters(in:CharacterSet(charactersIn:"… ."))
        let showOriginal = row.sources.isEmpty && reading == nil && hit == nil && !stem.isEmpty && row.caption.hasPrefix(stem)
        NavigationLink {
            NoteInspector(row:row,part:hit?.partID,hit:hit)
        } label: {
            VStack(alignment:.leading,spacing:6) {
                HStack {
                    if row.starred { Image(systemName:"star.fill").foregroundStyle(.orange) }
                    if let date = row.captured { Text(date,format:.dateTime.year().month().day().hour().minute()) }
                    Spacer()
                    if mind.jobs.contains(row.id) { ProgressView().controlSize(.small); Text("Analyzing") }
                    else if mind.state.pending[row.id] != nil { Text("Queued") }
                    else if mind.errors[row.id] != nil { Text("Retry").foregroundStyle(JournalStyle.accent) }
                    else if let reading { Text(reading.thought.category).foregroundStyle(JournalStyle.accent) }
                }.font(.caption).foregroundStyle(.secondary)
                if !row.sources.isEmpty {
                    Label(row.origin + " · " + row.sourceLabel,systemImage:row.copy.warning != nil ? "exclamationmark.circle" : "doc.text.viewfinder")
                        .font(.caption).foregroundStyle(row.copy.warning != nil ? JournalStyle.accent : .secondary)
                }
                Text(verbatim:showOriginal ? String(row.caption.prefix(280)) : (hit == nil ? (reading?.thought.title ?? row.title) : row.title))
                    .font(.system(.title3,design:.serif,weight:.medium)).foregroundStyle(JournalStyle.ink).lineLimit(2)
                if let reading, reading.fingerprint != row.note.fingerprint {
                    Text("Previous analysis · source text changed").font(.caption).foregroundStyle(JournalStyle.accent)
                }
                if reading != nil || hit != nil, let coverage=row.coverage {
                    Text(coverage).font(.footnote).foregroundStyle(JournalStyle.accent)
                }
                if let hit {
                    Text(verbatim:row.originLabel(hit)).font(.caption.weight(.medium)).foregroundStyle(JournalStyle.accent).lineLimit(2)
                    HighlightedQuote(hit:hit).font(.callout).lineLimit(3).foregroundStyle(JournalStyle.ink)
                }
                else if let reading { Text(verbatim:reading.thought.takeaway).lineLimit(3).font(.callout) }
                else if !row.copy.text.isEmpty { Text(verbatim:String(row.copy.preview.prefix(230))).lineLimit(3).font(.callout) }
                else if !showOriginal && !row.caption.isEmpty { Text(verbatim:row.caption).font(.callout).lineLimit(2) }
            }.foregroundStyle(.secondary).padding(.vertical,5)
        }.accessibilityIdentifier("capture-" + row.id)
    }
}

struct TopicStrip: View {
    @EnvironmentObject var mind: ThinkingSession
    @State private var managing = false
    @State private var rename = ""
    @State private var editing: LivingTopic?
    var body: some View {
        VStack(alignment:.leading,spacing:10) {
            HStack {
                JournalStyle.kicker("Topics")
                Spacer()
                if !mind.index.topics.isEmpty {
                    Button("Manage") { managing = true }.font(.subheadline).accessibilityIdentifier("manage-topics")
                }
            }
            ScrollView(.horizontal,showsIndicators:false) {
                HStack {
                    ForEach(mind.visible) { topic in
                        Button {
                            mind.topicID = mind.topicID == topic.id ? nil : topic.id
                        } label: {
                            HStack(spacing:5) {
                                if topic.rule.pinned { Image(systemName:"pin.fill").font(.caption2) }
                                Text(topic.name).lineLimit(1)
                                Text("\(topic.members.count)").font(.caption).foregroundStyle(JournalStyle.accent)
                            }.padding(.horizontal,13).padding(.vertical,9)
                                .background(mind.topicID == topic.id ? JournalStyle.accent.opacity(0.12) : .clear,in:Capsule())
                                .overlay(Capsule().stroke(.secondary.opacity(0.45)))
                        }.buttonStyle(.plain)
                    }
                }.padding(.vertical,2)
            }
            if let topic = mind.libraryTopic {
                HStack {
                    Button("Ask about \(topic.name)",systemImage:"text.bubble") {
                        mind.start(topic.id)
                        mind.ask("What connects my notes on \(topic.name)?")
                    }
                    Spacer()
                    Button("Clear") { mind.topicID = nil }
                }.font(.subheadline)
            } else {
                Text("Shared phrases grow into topics after two notes. Start one with a #tag.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }.buttonStyle(.borderless)
        .sheet(isPresented:$managing) {
            NavigationStack {
                List(mind.index.topics) { topic in
                    HStack {
                        Button {
                            mind.topicID = topic.id
                            managing = false
                        } label: {
                            VStack(alignment:.leading) {
                                Text(topic.name).foregroundStyle(.primary)
                                Text("\(topic.members.count) notes" + (topic.rule.hidden ? " · Hidden" : ""))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }.disabled(topic.rule.hidden)
                        Spacer()
                        Button { mind.rule(topic) { $0.pinned.toggle() } } label: {
                            Image(systemName:topic.rule.pinned ? "pin.fill" : "pin").frame(width:34,height:44)
                        }.accessibilityLabel(topic.rule.pinned ? "Unpin" : "Pin")
                        Menu {
                            Button("Rename") { editing = topic; rename = topic.name }
                            Button(topic.rule.hidden ? "Restore" : "Hide") {
                                if mind.topicID == topic.id { mind.topicID = nil }
                                mind.rule(topic) { $0.hidden.toggle() }
                            }
                        } label: { Image(systemName:"ellipsis.circle").frame(width:34,height:44) }
                    }.buttonStyle(.borderless)
                }.navigationTitle("Manage topics")
                .toolbar { Button("Done") { managing = false } }
                .alert("Rename topic", isPresented:Binding(get:{ editing != nil },set:{ if !$0 { editing = nil } })) {
                    TextField("Topic",text:$rename)
                    Button("Save") {
                        if let editing { mind.rule(editing) { $0.name = String(rename.trimmingCharacters(in:.whitespacesAndNewlines).prefix(40)) } }
                    }
                    Button("Cancel",role:.cancel) {}
                } message: { Text("Leave blank to restore the original name. Your notes stay unchanged.") }
            }
        }
    }
}

struct FocusPane: View {
    @EnvironmentObject var inbox: Inbox
    @EnvironmentObject var mind: ThinkingSession
    private var tasks: [LibraryRow] {
        inbox.rows.filter { row in
            guard let r = mind.state.readings[row.id] else { return false }
            return !r.thought.action.isEmpty && !r.done && !r.dismissed
        }.sorted {
            (mind.state.readings[$0.id]?.actionDate ?? .distantFuture) < (mind.state.readings[$1.id]?.actionDate ?? .distantFuture)
        }
    }
    @State private var hidden: NoteConnection?
    private var connection: NoteConnection? {
        guard let c = mind.index.latestConnection, (!c.semantic || mind.meaningEnabled), c.later.id == inbox.rows.first?.id,
              mind.state.hiddenComparisons?.contains(c.key) != true, c.valid(in:mind.notes) else { return nil }
        return c
    }
    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment:.leading,spacing:19) {
                    JournalStyle.title("Focus").id("focus-heading")
                    if let first = inbox.rows.first {
                        if let connection {
                            ThenAndNow(connection:connection,onHide:{
                                mind.hideConnection(connection,hidden:true)
                                if mind.state.hiddenComparisons?.contains(connection.key) == true { hidden=connection }
                            })
                        }
                        if let previous=hidden, previous.later.id == first.id {
                            HStack {
                                Text("Comparison hidden").font(.footnote)
                                Spacer()
                                Button("Undo") { mind.hideConnection(previous,hidden:false); hidden=nil }
                            }
                        }
                        if connection == nil || mind.state.readings[first.id] != nil {
                            JournalStyle.kicker("Latest note")
                            NoteLink(row:first).buttonStyle(.plain)
                        }
                        if !first.sources.isEmpty && first.copy.text.isEmpty {
                            SourceLauncher(rows:[first],single:true)
                        }
                        if !inbox.message.isEmpty { Text(inbox.message).font(.footnote).foregroundStyle(.secondary) }
                        if let failure = mind.errors[first.id] { Text(failure).font(.footnote).foregroundStyle(JournalStyle.accent) }
                        if mind.meaningEnabled && !mind.connectionNotice.isEmpty {
                            Text(mind.connectionNotice).font(.footnote).foregroundStyle(.secondary)
                        }
                        if !mind.configured {
                            Button("Set up AI",systemImage:"key") { mind.showSettings = true }
                        } else if !mind.state.automatic {
                            Button("Enable automatic analysis",systemImage:"sparkles") { mind.showSettings = true }
                        }
                    } else {
                        Text("What’s on your mind?").font(.system(.title,design:.serif))
                        Text(mind.meaningEnabled ? "Write a thought below. Analyze notes to find related ideas, even when the wording changes." : "Write a thought below. When two notes share a specific phrase, you can compare them here.")
                            .foregroundStyle(.secondary)
                        Button(mind.configured ? "Review AI settings" : "Set up AI",systemImage:"slider.horizontal.3") {
                            mind.showSettings = true
                        }
                    }
                    if !tasks.isEmpty {
                        Divider()
                        JournalStyle.kicker("Plans · on this device")
                        ForEach(tasks) { row in ActionPlan(row:row) }
                    }
                    if let thread = mind.state.threads.first {
                        Divider()
                        JournalStyle.kicker("Keep exploring")
                        Button { mind.open(thread) } label: {
                            Label(thread.rounds.last?.question ?? thread.title,systemImage:"arrow.turn.down.right")
                                .multilineTextAlignment(.leading)
                        }
                    }
                    let pairedID = connection?.earlier.id
                    let earlier = Array(inbox.rows.dropFirst().lazy.filter { $0.id != pairedID }.prefix(3))
                    if !earlier.isEmpty {
                        Divider()
                        JournalStyle.kicker("Earlier notes")
                        ForEach(earlier) { row in NoteLink(row:row).buttonStyle(.plain) }
                        Button("Open Library",systemImage:"books.vertical") { mind.tab = .library }
                    }
                }.padding(.horizontal,20).padding(.bottom,30).frame(maxWidth:720,alignment:.leading).frame(maxWidth:.infinity)
            }.scrollDismissesKeyboard(.interactively).background(JournalStyle.paper)
            .onChange(of:inbox.rows.first?.id) { old, new in
                if old != nil && new != nil && mind.tab == .focus { proxy.scrollTo("focus-heading",anchor:.top) }
            }
        }
    }
}

// The same proof is visible immediately after capture and in completed batch results.
struct ThenAndNow: View {
    @EnvironmentObject private var mind: ThinkingSession
    @EnvironmentObject private var inbox: Inbox
    let connection: NoteConnection
    var batchCount: Int? = nil
    var onHide: (() -> Void)? = nil
    var onOpen: ((Evidence) -> Void)? = nil
    var onCompare: () -> Void = {}
    private var accent: Color { JournalStyle.accent }

    private func highlighted(_ source: Evidence) -> Text {
        if connection.semantic { return Text(verbatim:source.passage) }
        var value = AttributedString(source.passage)
        if let hit=NoteConnection.termRange(connection.term,in:source.passage), let range=Range(hit,in:value) {
            value[range].foregroundColor = accent
            value[range].inlinePresentationIntent = .stronglyEmphasized
        }
        return Text(value)
    }

    private func passage(_ source:Evidence, latest:Bool) -> some View {
        VStack(alignment:.leading,spacing:5) {
            HStack(spacing:7) {
                Circle().fill(latest ? accent : Color.secondary).frame(width:7,height:7)
                if let date=source.date {
                    Text(date,format: .dateTime.month(.abbreviated).day().year().hour().minute())
                        .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName:"arrow.up.right").font(.caption).foregroundStyle(.secondary)
            }
            highlighted(source)
                .font(.system(.body,design:.serif)).foregroundStyle(JournalStyle.ink)
                .lineLimit(connection.semantic ? 5 : nil).lineSpacing(2).multilineTextAlignment(.leading).fixedSize(horizontal:false,vertical:true)
        }.frame(maxWidth:.infinity,alignment:.leading).contentShape(Rectangle())
    }
    var body: some View {
        VStack(alignment:.leading,spacing:13) {
            HStack {
                Label(connection.semantic ? "AI connection" : "Then and now",systemImage:connection.semantic ? "sparkles" : "point.3.connected.trianglepath.dotted")
                    .font(.subheadline.weight(.semibold)).foregroundStyle(accent)
                Spacer()
                if let onHide {
                    Menu {
                        Button("Not related",systemImage:"eye.slash",action:onHide)
                    } label: {
                        Image(systemName:"ellipsis").frame(width:44,height:44).contentShape(Rectangle())
                    }.accessibilityLabel("Connection options").padding(.vertical,-11)
                }
            }
            Text(connection.semantic ? "These ideas may be related" : "Both mention “\(connection.term)”").font(.system(.title3,design:.serif,weight:.semibold))
                .foregroundStyle(JournalStyle.ink).fixedSize(horizontal:false,vertical:true)
            ForEach(connection.pair) { source in
                if let row=inbox.rows.first(where:{ $0.id == source.id }) {
                    Group {
                        if let onOpen {
                            Button { onOpen(source) } label: { passage(source,latest:source.id == connection.later.id) }
                        } else {
                            NavigationLink {
                                SourcePassage(row:row,source:source,cited:false)
                            } label: { passage(source,latest:source.id == connection.later.id) }
                        }
                    }.buttonStyle(.plain).accessibilityHint("Show the original passage")
                }
                if source.id == connection.earlier.id { Divider() }
            }
            Button {
                if mind.compare(connection) { onCompare() }
            } label: {
                Label("Compare in Ask",systemImage:"bubble.left.and.text.bubble.right")
                    .frame(maxWidth:.infinity).padding(.vertical,4)
            }.disabled(mind.waiting != nil || !mind.canWrite)
                .buttonStyle(.borderedProminent).tint(accent).accessibilityIdentifier("compare-notes")
            Text(connection.semantic
                 ? (batchCount.map { "Matched by meaning · \($0) notes processed" } ?? "Matched by meaning on this iPhone")
                 : (batchCount.map { "From \($0) analyzed notes · Word match" } ?? "Matched by words on this iPhone"))
                .font(.caption).foregroundStyle(.secondary).frame(maxWidth:.infinity)
        }
        .padding(16).background(Color(uiColor:.secondarySystemGroupedBackground),in:RoundedRectangle(cornerRadius:20))
        .overlay { RoundedRectangle(cornerRadius:20).stroke(accent.opacity(0.16),lineWidth:1) }
    }
}
