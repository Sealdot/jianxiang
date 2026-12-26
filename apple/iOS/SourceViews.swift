import SwiftUI
import PhotosUI

struct SourceLauncher:View {
    @EnvironmentObject var inbox:Inbox
    @EnvironmentObject var mind:ThinkingSession
    let rows:[LibraryRow]
    var single=false
    private struct Selection:Identifiable { let id=UUID();let rows:[LibraryRow] }
    @State private var selection:Selection?
    var body:some View {
        let sources=rows.filter { !$0.sources.isEmpty }
        let run=mind.state.sourceRun
        let unread=sources.filter(\.unread).count
        let attention=sources.filter { $0.copy.warning != nil || run?.failures[$0.id] != nil }.count
        if !sources.isEmpty || (!single && run != nil) {
            VStack(alignment:.leading,spacing:10) {
            Button {
                selection=Selection(rows:rows)
            } label: {
                HStack(spacing:12) {
                    Image(systemName:"doc.text.viewfinder").font(.title3).foregroundStyle(JournalStyle.accent)
                    VStack(alignment:.leading,spacing:3) {
                        Text(mind.readingSources ? mind.sourceProgress : single ?
                             (sources.first?.unread == true ? "Read source" : "Read again") :
                                "Revisit notes").font(.headline)
                        if !single {
                            Text(mind.runningBatch ? "Analyzing saved text" : "\(unread) unread · \(attention) to review" + ((run?.remaining.count ?? 0)>0 ? " · paused":""))
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Image(systemName:"chevron.right").font(.caption)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityIdentifier(single ? "read-source" : "read-sources")
            }
            .sheet(item:$selection) { snapshot in
                SourceSheet(rows:snapshot.rows,single:single)
            }
        } else if !single {
            BatchLauncher(rows: rows, filtered: rows.count != inbox.rows.count)
        }
    }
}

struct SourceSheet:View {
    @EnvironmentObject var mind:ThinkingSession
    @EnvironmentObject var inbox:Inbox
    @Environment(\.dismiss) private var dismiss
    let rows:[LibraryRow]
    let single:Bool
    private enum Scope { case all, local, links }
    @State private var scope = Scope.all
    private var localOnly: Bool { scope == .local }
    private var linkMode: Bool { scope == .links }
    @State private var refreshed:[LibraryRow]?
    @State private var queue:ImportList?
    private struct ImportList:Identifiable { let id=UUID();let targets:[ArticleTarget] }
    private var allowed:[LibraryRow] {
        let currentRows = (refreshed ?? rows).filter { !$0.sources.isEmpty }
        return single ? currentRows : currentRows.filter { mind.state.excludedFromBatch?.contains($0.id) != true }
    }
    private var selectable:[LibraryRow] { linkMode ? allowed.filter(\.canProcessLinks) : localOnly ? allowed.filter { !$0.localFiles.isEmpty } : allowed }
    private var waiting:[ArticleTarget] { ArticleTarget.waiting(allowed) }
    @ViewBuilder private func openWaiting(_ targets:[ArticleTarget]) -> some View {
        if !targets.isEmpty {
            Section {
                Button {
                    queue=ImportList(targets:targets)
                } label: {
                    Label(targets.count==1 ? "Open & Import" : "Open & Import · \(targets.count) articles",systemImage:"doc.badge.arrow.up")
                }.accessibilityIdentifier("open-import").disabled(mind.readingSources || mind.runningBatch)
                Text("Open each saved page in a private window. Verify if asked, then check the text. Nothing goes to AI when you import.").font(.footnote).foregroundStyle(.secondary)
            } header:{ Text("Needs your review") }
        }
    }
    @State private var selected=Set<String>()
    @State private var analyze=false
    @State private var vision=false
    @State private var keep=false
    @State private var report=false
    @State private var replace=false
    @State private var force=false
    private var current:SourceRun? { single ? mind.singleRun : mind.state.sourceRun }
    private var activeHere:Bool { mind.readingSources && ((mind.singleRun != nil) == single) }
    private var fresh: Set<String> {
        Set(selectable.filter { row in
            if linkMode { return row.needsLinkReading }
            if localOnly { return row.localFiles.contains(where: row.needsReading) }
            return row.unread
        }.map(\.id))
    }
    private var unfinished:Bool { !single && ((mind.state.sourceRun?.remaining.count ?? 0)>0 || (mind.state.sourceRun?.failures.count ?? 0)>0) }
    @State private var setup=false
    @State private var ready=false
    private var picked:[LibraryRow] { selectable.filter { selected.contains($0.id) } }
    private var photos:Bool { !linkMode && picked.contains { $0.sources.contains { $0.kind=="Image" } } }
    private var links:Bool { !localOnly && picked.contains { !$0.refreshableLinks.isEmpty } }
    private var old:Int { picked.filter { mind.state.readings[$0.id] != nil }.count }
    private var actionLabel:String {
        let n=picked.count
        if n==0 { return "Select notes to read" }
        if linkMode { return (analyze ? "Refresh & analyze " : "Refresh ") + "\(n) " + (n==1 ? "note" : "notes") }
        return (analyze ? "Read & analyze " : "Read ") + "\(n) " + (n==1 ? "note":"notes")
    }
    private func start(_ retry:Bool=false,_ resume:Bool=false) {
        guard let store=inbox.store else { return }
        let scope = retry || resume ? inbox.rows : picked
        if mind.startSources(scope,store:store,analyze:analyze,vision:vision && photos && analyze,keep:keep,
                             retry:retry,resume:resume,single:single,force:force,linksOnly:linkMode,localOnly:localOnly,refresh:{ [weak inbox] in inbox?.refresh() }) {
            report=true
        } else if !mind.sourceProgress.isEmpty { mind.issue=mind.sourceProgress }
    }
    var body:some View {
        NavigationStack {
            List {
                if let run=current,report || activeHere { results(run) }
                else { options }
            }
            .safeAreaInset(edge:.bottom) {
                if !mind.readingSources && !(report && current != nil) && !selectable.isEmpty {
                    Button {
                        if unfinished || (old>0 && analyze && (!linkMode || force)) { replace=true } else { start() }
                    } label:{ Text(actionLabel).frame(maxWidth:.infinity).padding(.vertical,5) }
                        .buttonStyle(.borderedProminent).disabled(picked.isEmpty || mind.runningBatch)
                        .padding().background(.regularMaterial).accessibilityIdentifier("read-selection")
                }
            }
            .navigationTitle(single ? "Read source" : "Revisit notes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement:.cancellationAction) { Button(mind.readingSources ? "Hide" : "Close") { dismiss() } } }
            .onAppear {
                guard !ready else { return };ready=true
                if !single {
                    scope = allowed.contains { !$0.localFiles.isEmpty } ? .local : .links
                }
                resetSelection()
                report = activeHere
            }
            .onChange(of:analyze) { _,enabled in if !enabled { vision=false;keep=false;force=false } }
            .sheet(item:$queue,onDismiss:reloadAfterImport) { list in ArticleQueue(targets:list.targets) }
            .sheet(isPresented:$setup) { AISettings() }
            .confirmationDialog(unfinished ? "Replace the waiting queue?" : "Replace previous analysis?",isPresented:$replace,titleVisibility:.visible) {
                Button(actionLabel) { start() }
                Button("Cancel",role:.cancel) {}
            } message: { Text((unfinished ? "Waiting notes will leave the queue. " : "") + (analyze ? "New results replace insights for \(old) notes. API charges may apply again. " : "") + "Originals and saved choices stay.") }
        }
    }
    private func reloadAfterImport() {
        let scope=Set(rows.map(\.id))
        let previous=Set(selectable.map(\.id))
        let updates=inbox.rows.filter { scope.contains($0.id) }
        refreshed=updates
        if linkMode && !report {
            selected.formUnion(updates.filter { !previous.contains($0.id) && $0.canProcessLinks }.map(\.id))
        }
    }
    private func resetSelection() {
        selected=single ? Set(selectable.map(\.id)) : fresh
        analyze=false
        keep=false
        vision=false
        force=false
        report=false
    }
    @ViewBuilder private var options:some View {
        if !single && mind.state.sourceRun != nil {
            Section {
                Button(unfinished ? "Review unfinished reading" : "View last report") { report=true }
                    .accessibilityIdentifier("reading-report")
            }
        }
        if !allowed.isEmpty {
            Section {
                if allowed.contains(where: { !$0.linkFiles.isEmpty }) && allowed.contains(where: { !$0.localFiles.isEmpty }) {
                    Picker("Read", selection: $scope) {
                        Text("Images & PDFs").tag(Scope.local)
                        Text("Links").tag(Scope.links)
                        Text("All").tag(Scope.all)
                    }.pickerStyle(.segmented).accessibilityIdentifier("source-scope")
                }
                if localOnly { Text("No visits to linked sites. Saved link text stays in your note.").font(.footnote) }
                if !single && fresh.isEmpty && !selectable.isEmpty {
                    Text("No unread notes here. Select notes below to read them again.").font(.footnote)
                }
            } header: { Text(single ? "Read from" : "Read sources again") }
                .onChange(of: scope) { _, _ in resetSelection() }
        }
        if linkMode {
            Section {
                let count=picked.reduce(0) { $0+$1.refreshableLinks.count }
                Text(count==1 ? "1 link to revisit" : "\(count) links to revisit").font(.title3.bold())
                Text("Revisit links in this Library view. Use saved text for confirmed imports and manual additions. Skip unavailable links and excluded notes.").font(.subheadline)
                if analyze && !picked.isEmpty {
                    Label("Send note text to \(mind.providerName) · API charges apply",systemImage:"sparkles").font(.footnote)
                }
                if old>0 && analyze { Text("Only changed or missing insights are updated by default.").font(.footnote).foregroundStyle(.secondary) }
            }
            openWaiting(waiting)
        }
        Section {
            if linkMode && selectable.isEmpty {
                Text(waiting.isEmpty ? "No available links in this view." : "Import an article above to make it available for analysis.").foregroundStyle(.secondary)
            }
            if links {
                Label("Visit linked sites",systemImage:"globe")
                Text("Sites see a visit from this device. Only public pages and available captions can be read. No sign-in cookies.").font(.footnote).foregroundStyle(.secondary)
            }
            if !linkMode && picked.contains(where:{ $0.sources.contains { $0.kind != "Link" } }) {
                Label("Read image & PDF text on device",systemImage:"text.viewfinder")
                Text("Up to 40 PDF pages and 48,000 characters per source. Originals stay intact.").font(.footnote).foregroundStyle(.secondary)
            }
            if mind.configured {
                Toggle("Analyze with " + mind.providerName,isOn:$analyze).accessibilityIdentifier("source-analyze")
                if analyze {
                    if photos && mind.canSeeImages {
                        Toggle("Send resized images for vision",isOn:$vision)
                        if vision { Text("One image request per photo to \(mind.state.profile.vision).").font(.footnote) }
                    }
                    if old>0 {
                        Toggle("Reanalyze unchanged text",isOn:$force)
                        Text("Unchanged insights are kept by default. Changed text gets a new analysis.").font(.footnote)
                    }
                    Toggle("Save new insights to Knowledge",isOn:$keep)
                    Text("Send up to 12,000 characters from the start of the combined note and saved source text, plus capture time, to \(mind.providerName) (\(mind.state.model))." + (mind.meaningEnabled ? " Text is also sent for embeddings." : "") + " API charges apply.").font(.footnote)
                }
            } else { Button("Set up AI for analysis") { setup=true } }
            if !picked.isEmpty {
                let visits=localOnly ? 0 : picked.reduce(0) { $0 + $1.refreshableLinks.count }
                let images=analyze && vision ? picked.reduce(0) { count, row in count + row.localFiles.filter { $0.kind == "Image" && row.addition(for: $0) == nil }.count } : 0
                Text("Planned visits: \(visits) · Previously read: \(picked.filter { !$0.copy.text.isEmpty }.count)" +
                     (analyze ? "\nUp to \(picked.count) analyses · \(images) image requests" + (mind.meaningEnabled ? " · plus embeddings" : "") : ""))
                    .font(.footnote)
            }
            if !analyze { Text("No content goes to an AI service. Review the text before analyzing it later.").font(.footnote).foregroundStyle(.secondary) }
            if mind.readingSources { Text("Another reading is in progress. You can check it in Library.").foregroundStyle(.secondary) }
            if mind.runningBatch { Text("Pause Analyze notes first.").foregroundStyle(JournalStyle.accent) }
        }
        if !selectable.isEmpty {
        Section {
            if !single {
                HStack {
                    Button("All") { selected=Set(selectable.map(\.id)) }
                    Spacer()
                    Button("Needs reading") { selected=fresh }
                    Spacer()
                    Button("None") { selected=[] }
                }.buttonStyle(.borderless)
            }
            ForEach(selectable) { row in
                Button {
                    if selected.contains(row.id) { selected.remove(row.id) } else { selected.insert(row.id) }
                } label:{
                    HStack {
                        Image(systemName:selected.contains(row.id) ? "checkmark.circle.fill":"circle").foregroundStyle(JournalStyle.accent)
                        VStack(alignment:.leading,spacing:3) {
                            Text(verbatim:row.title).lineLimit(2).foregroundStyle(.primary)
                            Text(row.origin + " · " + row.sourceLabel).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }.buttonStyle(.plain).accessibilityAddTraits(selected.contains(row.id) ? .isSelected : [])
            }
        } header:{ Text("\(picked.count) of \(selectable.count) selected") }
        }
        if !single {
            Section {
                BatchLauncher(rows:refreshed ?? rows, filtered:rows.count != inbox.rows.count)
            } header: { Text("Analyze without rereading") }
              footer: { Text("Review the current Library selection without rereading files or visiting links.") }
        }
    }
    @ViewBuilder private func results(_ run:SourceRun) -> some View {
        Section {
            Text(mind.readingSources ? mind.sourceProgress : run.remaining.isEmpty ?
                 (run.failures.isEmpty ? (run.analyzed ? "Analysis complete" : "Reading complete") : "Some notes need attention") : "Paused")
                .font(.title3.bold())
            ProgressView(value:Double(run.completed+run.failures.count),total:Double(max(1,run.total)))
            Text("\(run.completed) finished · \(run.failures.count) to review · \(run.remaining.count) queued")
            if run.localOnly == true { Text("Images & PDFs only · No site visits").font(.footnote) }
            if run.linksOnly == true { Text("Links only · Attachments unchanged").font(.footnote) }
            if run.analyzed,let ids=run.analyzedIDs {
                Text("\(ids.count) newly analyzed · \(max(0,run.completed-ids.count)) unchanged or added manually").font(.footnote)
            }
            if mind.readingSources {
                Button("Pause") { mind.pauseSources() }
                Text("Keep Jianxiang in the foreground. You can hide this sheet.").font(.footnote)
            } else {
                if !mind.sourceProgress.isEmpty && mind.sourceProgress != "Finished" { Text(mind.sourceProgress).font(.footnote) }
                if !run.remaining.isEmpty || !run.retryable.isEmpty {
                    Text((run.localOnly == true ? "Only local attachments will be retried." : run.manual.isEmpty ? "Analysis retries reuse saved text. Unread sites may be visited again." : "Open the note to add text or screenshots. Verification pages won’t be retried.") + (run.analyzed ? " Sends text\(run.vision ? " and images" : "") to \(mind.providerName). Charges may apply." : " No AI requests.")).font(.footnote)
                }
                if !run.remaining.isEmpty { Button("Resume waiting notes") { start(false,true) } }
                else if !run.retryable.isEmpty {
                    let saved=run.retryable.allSatisfy { run.ready[$0] != nil }
                    Button(saved ? "Analyze saved text (\(run.retryable.count))" : (run.retryable.count == 1 ? "Retry failed note" : "Retry \(run.retryable.count) failed notes")) { start(true,false) }
                }
            }
        }
        if !mind.readingSources && run.localOnly != true {
            openWaiting(ArticleTarget.waiting(inbox.rows.filter { run.failures[$0.id] != nil && (single || mind.state.excludedFromBatch?.contains($0.id) != true) }))
        }
        if !run.failures.isEmpty {
            Section("Needs attention") {
                ForEach(run.failures.keys.sorted(),id:\.self) { id in
                    if let row=inbox.rows.first(where:{$0.id==id}) {
                        NavigationLink { NoteInspector(row:row) } label:{
                            VStack(alignment:.leading) {
                                Text(verbatim:row.title).lineLimit(2)
                                Text(run.failures[id] ?? "").font(.footnote).foregroundStyle(JournalStyle.accent)
                            }
                        }
                    } else { Text("Original unavailable") }
                }
            }
        }
        if !mind.readingSources {
            if let ids=run.successes,!ids.isEmpty {
                let set=Set(ids)
                let available=inbox.rows.filter { set.contains($0.id) }
                Section {
                    if !run.analyzed && mind.state.batch == nil && available.contains(where:{ mind.eligibleForBatch($0.note) }) {
                        BatchLauncher(rows:available,filtered:true)
                    }
                    ForEach(available) { row in NoteLink(row:row) }
                } header: { Text("Ready to review") }
            }
            Section {
                if !single && !rows.isEmpty { Button("New selection") {
                    reloadAfterImport()
                    resetSelection()
                } }
                if !single {
                    Button(run.remaining.isEmpty ? "Clear report" : "Clear report & remaining queue",role:.destructive) {
                        if mind.update({ $0.sourceRun=nil }) { dismiss() }
                    }
                }
            }
        }
    }
}
struct SourceDetails:View {
    @EnvironmentObject var mind:ThinkingSession
    @EnvironmentObject var inbox:Inbox
    let row:LibraryRow
    @State private var adding=false
    @State private var editing: SourceFile?
    @State private var original: LibraryRow?
    private func sourceName(_ file: SourceFile) -> String {
        let number = (row.sources.firstIndex { $0.id == file.id } ?? 0) + 1
        let title = file.kind == "Link" ? file.url.absoluteString : row.parts.first { $0.id == file.id }?.filename ?? file.kind
        return "\(number). \(title)"
    }
    @State private var importing:ArticleTarget?
    @State private var content=""
    @State private var photos:[PhotosPickerItem]=[]
    @State private var scanning=false
    @State private var notice=""
    var body:some View {
        VStack(alignment:.leading,spacing:12) {
            JournalStyle.kicker("Source · " + row.origin)
            if let issue = row.copy.loadIssue { Text(issue).foregroundStyle(JournalStyle.accent) }
            ForEach(row.sources,id:\.id) { file in
                if row.sources.count > 1 {
                    Text(verbatim: sourceName(file)).font(.subheadline.weight(.medium)).textSelection(.enabled)
                }
                if !row.hasText(file) && row.copy.errors[file.id] == nil && row.copy.loadIssue == nil {
                    Text("Not read yet").font(.caption).foregroundStyle(.secondary)
                }
                if file.kind=="Link",["http","https"].contains(file.url.scheme?.lowercased() ?? "") {
                    Link(destination:file.url) { Label(file.url.host ?? "Open original",systemImage:"arrow.up.right.square") }
                }
                if let reason=row.copy.errors[file.id] { Text(reason).font(.callout).foregroundStyle(JournalStyle.accent) }
                if row.copy.loadIssue == nil && row.addition(for: file) == nil && WeChatPage.identity(file.url) != nil && row.copy.problems?[file.id] != .unavailable {
                    Button("Open & Import",systemImage:"doc.badge.arrow.up") { importing=ArticleTarget(row:row,file:file) }
                        .disabled(mind.readingSources || mind.runningBatch || mind.jobs.contains(row.id))
                }
                if let page=row.copy.pages[file.id] {
                    DisclosureGroup((row.copy.errors[file.id] == nil ? "" : "Previous ") + page.kind + " · \(page.body.count) characters") {
                        if page.clipped { Text("Partial extraction. Review the original for missing pages or text.").font(.footnote) }
                        if !page.title.isEmpty && !page.body.hasPrefix(page.title+"\n") { Text(verbatim:page.title).font(.headline) }
                        Text(verbatim:page.body).textSelection(.enabled)
                    }
                }
                if let text = row.addition(for: file) {
                    DisclosureGroup("Added text") { Text(verbatim: text).textSelection(.enabled) }
                }
                Button(row.addition(for: file) == nil ? "Add text or screenshot" : "Edit added text", systemImage:"text.badge.plus") {
                    original = row
                    editing = file
                    content = row.addition(for: file) ?? ""
                    notice = ""
                    photos = []
                    adding = true
                }.disabled(row.copy.loadIssue != nil || mind.readingSources || mind.runningBatch || mind.jobs.contains(row.id))
            }
            if row.sources.count > 1 && !row.copy.supplement.isEmpty {
                DisclosureGroup("Earlier text for this note") { Text(verbatim:row.copy.supplement).textSelection(.enabled) }
            }
            if row.copy.loadIssue == nil { SourceLauncher(rows:[row],single:true) }
        }.sheet(item:$importing) { item in ArticleQueue(targets:[item]) }
        .sheet(isPresented:$adding) {
            NavigationStack {
                Form {
                    Section {
                        if let editing { Text(verbatim: sourceName(editing)).font(.footnote).foregroundStyle(.secondary) }
                        TextEditor(text:$content).frame(minHeight:210)
                        PasteButton(payloadType:String.self) { values in
                            content += (content.isEmpty ? "" : "\n\n") + values.joined(separator:"\n")
                        }
                        PhotosPicker(selection:$photos,maxSelectionCount:12,selectionBehavior:.ordered,matching:.images) {
                            Label("Read screenshots in order",systemImage:"photo.stack")
                        }
                            .disabled(scanning)
                        if scanning { ProgressView("Recognizing text…") }
                        if !notice.isEmpty { Text(notice).foregroundStyle(JournalStyle.accent) }
                    } header:{Text("Add article text, captions or notes")} footer:{ Text("Only the recognized text is saved, up to 48,000 characters for this source. The original stays unchanged. Screenshots are processed on this device and discarded.") }
                }.navigationTitle("Add text").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement:.cancellationAction) { Button("Cancel"){ adding=false } }
                    ToolbarItem(placement:.confirmationAction) {
                        Button("Save") {
                            guard let store=inbox.store, let original, let editing else { return }
                            do {
                                try mind.addSourceText(content,to:original,store:store,sourceID:editing.id)
                                inbox.refresh(); adding=false
                            } catch { notice=error.localizedDescription }
                        }.disabled(scanning || content.count>48000 || content.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                    }
                }.task(id:photos) {
                    guard !photos.isEmpty else { return }
                    scanning=true;notice=""
                    defer { scanning=false }
                    for photo in photos {
                    do {
                        guard let bytes=try await photo.loadTransferable(type:Data.self) else { throw ThinkingError.invalid }
                        let text=try await Task.detached(priority:.utility) {
                            let temp=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                            defer { try? FileManager.default.removeItem(at:temp) }
                            try bytes.write(to:temp,options:.completeFileProtection)
                            return try BookOCR.readSource(temp).text
                        }.value
                        try Task.checkCancellation()
                        if text.isEmpty { notice="No readable text. Try a clearer screenshot." }
                        else { content += (content.isEmpty ? "" : "\n\n") + text }
                    } catch let issue as BookOCR.Unavailable { notice = issue.localizedDescription }
                    catch { notice="Could not read one of the screenshots." }
                    }
                    if !Task.isCancelled { photos=[] }
                }
            }
        }
    }
}
