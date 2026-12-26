import SwiftUI

private extension HistoryBatch.Status {
    var label: String {
        switch self {
        case .queued: return "Waiting"
        case .sending: return "Sending"
        case .done: return "Analyzed"
        case .failed: return "Failed"
        case .skipped: return "Skipped"
        }
    }
}

struct BatchLauncher: View {
    @EnvironmentObject var mind: ThinkingSession
    let rows: [LibraryRow]
    let filtered: Bool
    private struct Snapshot: Identifiable {
        let id = UUID()
        let notes: [NoteInput]
        let filtered: Bool
    }
    @State private var snapshot: Snapshot?

    var body: some View {
        Button {
            // Freeze the visible list when the user opens the review. New arrivals
            // cannot silently join a selection, even if filters or topics change.
            snapshot = Snapshot(notes:rows.map(\.note),filtered:filtered)
        } label: {
            HStack(spacing:12) {
                Image(systemName:"sparkles").font(.title3).foregroundStyle(JournalStyle.accent)
                VStack(alignment:.leading,spacing:4) {
                    Text(mind.runningBatch ? "Analyzing notes" : "Analyze notes").font(.headline)
                    if let batch = mind.state.batch {
                        Text(summary(batch)).font(.footnote).foregroundStyle(.secondary)
                        if mind.runningBatch { BatchProgress(batch:batch) }
                    } else {
                        Text(rows.contains(where:{ !$0.note.text.isEmpty }) ? (filtered ? "Review filtered text" : "Use saved and extracted text") : "Read sources first to get text")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Image(systemName:"chevron.right").font(.caption.weight(.bold)).foregroundStyle(.secondary)
            }.padding(.vertical,8).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityIdentifier("batch-entry")
        .sheet(item:$snapshot) { reviewed in
            BatchSheet(notes:reviewed.notes, filtered:reviewed.filtered)
        }
    }

    private func summary(_ batch: HistoryBatch) -> String {
        if mind.stoppingBatch { return "Pausing after this request…" }
        if mind.runningBatch { return "\(batch.completed) of \(batch.entries.count) processed" }
        if batch.hasWork { return "\(batch.remaining) left · \(batch.failed) failed · Review" }
        return "\(batch.successes) completed · View results or start again"
    }
}

private struct BatchProgress: View {
    let batch: HistoryBatch
    var body: some View {
        ProgressView(value:Double(batch.completed),total:Double(max(batch.entries.count,1)))
            .accessibilityLabel("Notes processed")
    }
}

private struct BatchSheet: View {
    @EnvironmentObject private var mind: ThinkingSession
    @Environment(\.dismiss) private var dismiss
    let notes: [NoteInput]
    let filtered: Bool
    @State private var setup = false

    var body: some View {
        NavigationStack {
            Group {
                if let batch = mind.state.batch {
                    BatchReport(batch:batch,setup:$setup)
                } else {
                    BatchReview(notes:notes,filtered:filtered,setup:$setup)
                }
            }
            .navigationTitle("Analyze notes").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) {
                    Button(mind.state.batch == nil ? "Cancel" : mind.runningBatch ? "Minimize" : "Close") { dismiss() }
                        .accessibilityIdentifier("batch-close")
                }
            }
            .sheet(isPresented:$setup) { AISettings() }
        }
    }
}

private struct BatchReview: View {
    @EnvironmentObject private var mind: ThinkingSession
    let notes: [NoteInput]
    let filtered: Bool
    @Binding var setup: Bool
    private var excluded: Set<String> { mind.state.excludedFromBatch ?? [] }
    @State private var keep = true
    @State private var includeEarlier = true

    var body: some View {
        let incoming = notes.filter { mind.eligibleForBatch($0) }
        let earlier = notes.filter { mind.canConnectExisting($0) }
        let candidates = incoming + (includeEarlier ? earlier : [])
        let selected = candidates.filter { !excluded.contains($0.id) }
        let newCount = selected.filter { mind.state.readings[$0.id] == nil }.count
        let requests = selected.count + (mind.meaningEnabled ? newCount : 0)
        List {
            Section {
                VStack(alignment:.leading,spacing:9) {
                    JournalStyle.kicker(filtered ? "Filtered notes" : "Current library")
                    Text("\(selected.count) of \(notes.count) selected")
                        .font(.system(.title2,design:.serif,weight:.semibold))
                    if candidates.count > selected.count {
                        Text("\(candidates.count - selected.count) excluded by you").foregroundStyle(JournalStyle.accent)
                        Text("Exclusions stay in this library until you select those notes again. Nothing has been sent.").font(.footnote)
                    }
                    if mind.meaningEnabled {
                        Text("\(newCount) to analyze · \(selected.count) to connect by meaning").font(.callout)
                    } else {
                        Text("AI suggests a category, topics, a takeaway and any action. Originals stay intact.").font(.callout)
                    }
                    if notes.count > incoming.count + earlier.count {
                        Text("\(notes.count - incoming.count - earlier.count) already up to date or unavailable")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }.padding(.vertical,4)
                if !earlier.isEmpty {
                    Toggle(earlier.count == 1 ? "Connect 1 earlier note" : "Connect \(earlier.count) earlier notes",isOn:$includeEarlier)
                        .accessibilityIdentifier("batch-meaning")
                    Text("Only the missing connections will be added. Existing takeaways, categories and plans stay unchanged.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if !incoming.isEmpty {
                    Toggle("Save takeaways to Knowledge",isOn:$keep).accessibilityIdentifier("batch-keep")
                }
            } footer: {
                Text(mind.meaningEnabled ? "\(mind.providerName) receives up to 12,000 characters per note for AI connections. New analyses also send that text and capture time to AI. Includes extracted text. No files or chats." : "Each selected note sends its first 12,000 characters and capture time to \(mind.providerName). Includes extracted text. No files or chat history. Review the text below.")
            }
            if !mind.batchNotice.isEmpty { Text(mind.batchNotice).foregroundStyle(JournalStyle.accent) }
            if candidates.isEmpty && earlier.isEmpty {
                ContentUnavailableView("Nothing to analyze",systemImage:"checkmark.circle",
                    description:Text("Try a different filter or reopen after pending saves finish."))
            } else {
                Section {
                    HStack {
                        Button("Select all") { mind.exclude(Set(candidates.map(\.id)),fromBatch:false) }.disabled(selected.count == candidates.count)
                        Spacer()
                        Button("Clear selection") { mind.exclude(Set(candidates.map(\.id)),fromBatch:true) }.disabled(selected.isEmpty)
                    }.buttonStyle(.borderless)
                    ForEach(candidates) { note in
                        HStack(alignment:.top,spacing:8) {
                            Button {
                                mind.exclude([note.id],fromBatch:!excluded.contains(note.id))
                            } label: {
                                Image(systemName:excluded.contains(note.id) ? "circle" : "checkmark.circle.fill")
                                    .font(.title2).frame(width:44,height:44).contentShape(Rectangle())
                            }.buttonStyle(.borderless)
                                .accessibilityLabel((excluded.contains(note.id) ? "Select " : "Deselect ") + note.title)
                            DisclosureGroup {
                                Text(verbatim:note.excerpt).font(.callout).textSelection(.enabled)
                                    .frame(maxWidth:.infinity,alignment:.leading)
                            } label: {
                                VStack(alignment:.leading,spacing:4) {
                                    Text(verbatim:note.title).font(.body.weight(.medium)).lineLimit(2)
                                    if let date = note.date {
                                        Text(date,format:.dateTime.year().month().day().hour().minute())
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                    if mind.state.readings[note.id] != nil {
                                        Text("Connections only").font(.caption).foregroundStyle(JournalStyle.accent)
                                    }
                                    if note.text.count > 12000 {
                                        Text("Only the first 12,000 characters").font(.caption).foregroundStyle(JournalStyle.accent)
                                    }
                                }
                            }
                        }
                    }
                } header: { Text("Review text") }
            }
        }.scrollContentBackground(.hidden).background(JournalStyle.paper)
        .safeAreaInset(edge:.bottom,spacing:0) {
            if !candidates.isEmpty {
                VStack(spacing:8) {
                    if mind.configured {
                        Text("About \(requests) requests to \(mind.providerName). Long notes may need extra embedding requests. API charges apply.")
                            .font(.footnote).foregroundStyle(.secondary)
                        Button {
                            mind.beginBatch(selected,keep:keep,connectExisting:includeEarlier)
                        } label: {
                            Text(selected.count == 1 ? "Send 1 note to \(mind.providerName)" : "Send \(selected.count) notes to \(mind.providerName)").frame(maxWidth:.infinity)
                        }.disabled(selected.isEmpty || !mind.canWrite).accessibilityIdentifier("batch-send")
                    } else {
                        Button { setup = true } label: {
                            Label("Set up AI",systemImage:"key").frame(maxWidth:.infinity)
                        }.accessibilityIdentifier("batch-setup")
                    }
                }.padding().background(.bar).buttonStyle(.borderedProminent).controlSize(.large)
            }
        }
    }
}

private struct BatchReport: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var mind: ThinkingSession
    @EnvironmentObject private var inbox: Inbox
    let batch: HistoryBatch
    @Binding var setup: Bool
    @State private var resetting = false
    @State private var retrying = false
    @State private var failuresOnly = false
    @State private var original: Evidence?

    var body: some View {
        let rows = Dictionary(inbox.rows.map { ($0.id,$0) }, uniquingKeysWith:{ first,_ in first })
        List {
            if mind.index.batchID == batch.id, let pair=mind.index.batchConnection, (!pair.semantic || mind.meaningEnabled),
               mind.state.hiddenComparisons?.contains(pair.key) != true, pair.valid(in:mind.notes) {
                Section {
                    ThenAndNow(connection:pair,batchCount:batch.successes,onOpen:{ original=$0 },onCompare:{ dismiss() })
                        .listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
                } header: {
                    if batch.hasWork && !mind.runningBatch {
                        Text("\(batch.statusTitle) · \(batch.remaining) waiting · \(batch.failed) failed")
                            .foregroundStyle(JournalStyle.accent).textCase(nil)
                    }
                }
            }
            Section {
                VStack(alignment:.leading,spacing:12) {
                    JournalStyle.kicker(mind.runningBatch ? "In progress" : batch.statusTitle)
                    Text("\(batch.successes) of \(batch.entries.count) completed")
                        .font(.system(.title2,design:.serif,weight:.semibold))
                    BatchProgress(batch:batch)
                    if batch.hasWork || batch.count(.skipped) > 0 {
                        Text("\(batch.remaining) left · \(batch.failed) failed · \(batch.count(.skipped)) skipped")
                            .font(.subheadline)
                    }
                    Text(batch.entries.allSatisfy { $0.connectionOnly == true } ? "Existing takeaways are unchanged." : (batch.keep ? "New takeaways are saved in Knowledge." : "Takeaways are available on the original notes."))
                        .font(.footnote).foregroundStyle(.secondary)
                    if let notice = batch.connectionIssue {
                        Text(notice + " Start a new selection to add missing connections.").font(.footnote).foregroundStyle(JournalStyle.accent)
                    }
                    if let active = batch.entries.first(where:{ $0.status == .sending }), let row = rows[active.id] {
                        Label(row.title,systemImage:"sparkles").font(.callout).lineLimit(2)
                    }
                    if !mind.batchNotice.isEmpty && !mind.stoppingBatch {
                        Text(mind.batchNotice).font(.footnote).foregroundStyle(JournalStyle.accent)
                    }
                }.padding(.vertical,4)
                if mind.runningBatch {
                    Button(mind.stoppingBatch ? "Pausing…" : "Pause after this note") { mind.pauseBatch() }
                        .disabled(mind.stoppingBatch).accessibilityIdentifier("batch-pause")
                    Text("Keep Jianxiang open. You can minimize this sheet. Leaving the app pauses the queue.")
                        .font(.footnote).foregroundStyle(.secondary)
                } else {
                    if batch.hasWork && (!mind.configured || mind.state.model != batch.model) {
                        Button("Configure \(batch.model)") { setup = true }
                    } else {
                        if batch.remaining > 0 {
                            Button("Resume \(batch.remaining) remaining") { mind.continueBatch() }
                                .buttonStyle(.borderedProminent)
                                .accessibilityIdentifier("batch-resume")
                        }
                        if batch.failed > 0 {
                            Button("Retry failed only (\(batch.failed))") { retrying = true }
                                .buttonStyle(.bordered)
                                .accessibilityIdentifier("batch-retry")
                        }
                    }
                    if batch.hasWork {
                        Text("Resume sends waiting notes only. Retry sends failed notes again. Completed notes stay saved. \(mind.providerName) charges may apply.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Button("New selection") {
                        if batch.hasWork { resetting = true } else { mind.clearBatch() }
                    }.accessibilityIdentifier("batch-new")
                }
            }
            if !mind.runningBatch && batch.failed > 0 {
                Toggle("Show failed only",isOn:$failuresOnly)
            }
            Section("Notes in this batch") {
                ForEach(batch.entries.filter { !failuresOnly || $0.status == .failed || mind.runningBatch || batch.failed == 0 }) { entry in
                    if let row = rows[entry.id] {
                        NavigationLink {
                            NoteInspector(row:row)
                        } label: {
                            VStack(alignment:.leading,spacing:6) {
                                Text(verbatim:row.title).lineLimit(2)
                                if let result = mind.state.readings[entry.id], entry.status == .done {
                                    Text(entry.connectionOnly == true ? "Connections only" : result.thought.category)
                                        .font(.caption.bold()).foregroundStyle(JournalStyle.accent)
                                    Text(verbatim:result.thought.takeaway).font(.callout).foregroundStyle(.secondary).lineLimit(3)
                                } else {
                                    Text(entry.status.label).font(.caption.bold()).foregroundStyle(JournalStyle.accent)
                                    if let reason = entry.reason { Text(reason).font(.footnote).foregroundStyle(.secondary) }
                                }
                            }
                        }
                    } else { Text("Original unavailable").foregroundStyle(.secondary) }
                }
            }
        }.scrollContentBackground(.hidden).background(JournalStyle.paper)
        .navigationDestination(isPresented:Binding(get:{ original != nil },set:{ if !$0 { original=nil } })) {
            if let original, let row=rows[original.id] {
                SourcePassage(row:row,source:original,cited:false)
            } else { Text("Original unavailable") }
        }
        .confirmationDialog("Replace this queue?",isPresented:$resetting,titleVisibility:.visible) {
            Button("Clear remaining queue",role:.destructive) { mind.clearBatch() }
            Button("Cancel",role:.cancel) {}
        } message: { Text("Completed analyses, saved takeaways and original notes will stay in your library.") }
        .confirmationDialog("Retry \(batch.failed) failed requests?",isPresented:$retrying,titleVisibility:.visible) {
            Button("Retry failed requests") { mind.continueBatch(retryFailures:true) }
            Button("Cancel",role:.cancel) {}
        } message: { Text("Only failed notes from this selection will be sent again. Interrupted requests may already have been billed.") }
    }
}
