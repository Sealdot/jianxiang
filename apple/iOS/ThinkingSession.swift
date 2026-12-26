import Foundation
import Combine

enum JournalTab: Hashable { case focus, library, ask }

@MainActor final class ThinkingSession: ObservableObject {
    @Published private(set) var state = ThoughtState()
    @Published private(set) var index = ThoughtIndex()
    @Published private(set) var configured = false
    @Published private(set) var jobs = Set<String>()
    @Published private(set) var errors: [String:String] = [:]
    @Published var issue = ""
    @Published var tab = JournalTab.focus
    @Published var topicID: String?
    @Published var showSettings = false
    @Published var threadID: UUID?
    @Published var question = ""
    @Published var comparisonNotice = ""
    @Published var askScope: String?
    @Published var waiting: UUID?
    private let root: URL
    private var api: PersonalGPT
    private let injected:Bool
    @Published var readingSources = false
    @Published var sourceProgress = ""
    @Published var singleRun:SourceRun?
    var sourceWork:Task<Void,Never>?
    var sourceGeneration=UUID()
    var captureWork:[String:Task<Void,Never>] = [:]
    func replaceInput(_ note:NoteInput) {
        if let n=inputs.firstIndex(where:{$0.id==note.id}) { inputs[n]=note;buildIndex() }
    }
    var providerName:String { state.profile.label }
    var canSeeImages:Bool { configured && !state.profile.vision.isEmpty }
    private var unlocked = false
    private var revision = 0
    private var inputs: [NoteInput] = []
    private var deadlines: [String:Date] = [:]
    private var rebuild: Task<Void,Never>?
    private var automaticTask: Task<Void,Never>?
    private var active = true
    private var batchTask: Task<Void,Never>?
    @Published private(set) var runningBatch = false
    @Published private(set) var stoppingBatch = false
    @Published private(set) var batchNotice = ""
    @Published private(set) var connectionNotice = ""
    private var meaningGeneration = 0
    var meaningEnabled: Bool { configured && state.wantsMeaning && !state.profile.embedding.isEmpty }
    func setMeaning(_ enabled: Bool) throws {
        guard !runningBatch else { throw ThinkingError("Pause the batch before changing connections.") }
        guard update(reindex:true,{ $0.semanticPreference = enabled }) else { throw ThinkingError("Could not save the connection setting.") }
        meaningGeneration += 1
        connectionNotice = ""
    }
    var current: Inquiry? { state.threads.first { $0.id == threadID } }
    var libraryTopic: LivingTopic? { index.topics.first { $0.id == topicID } }
    var visible: [LivingTopic] { index.topics.filter { !$0.rule.hidden } }
    var notes: [NoteInput] { inputs }
    var canWrite: Bool { unlocked }
    init(root: URL, api: PersonalGPT? = nil) {
        self.injected = api != nil
        self.root = root
        self.api = api ?? PersonalGPT(vault: DeviceKey(libraryRoot:root))
        reload()
    }

    func reload() {
        do {
            state = try ThoughtState.read(root)
            api = client(state.profile)
            state.batch?.recoverUnconfirmed()
            state.sourceRun?.interrupt()
            batchNotice = state.batch?.pauseReason ?? ""
            unlocked = true
            configured = try api.vault.read() != nil
            if !configured && state.automatic { update { $0.setAutomatic(false) } }
        } catch {
            unlocked = false
            issue = "Cannot open the private workspace. Your originals are safe. Unlock the phone and try again."
        }
    }

    @discardableResult func update(reindex: Bool = false, _ change: (inout ThoughtState) -> Void) -> Bool {
        guard unlocked else { return false }
        var next = state
        change(&next)
        do { try next.write(root) }
        catch {
            issue = "Changes could not be saved. Check free space and unlock this device."
            return false
        }
        state = next
        if reindex { buildIndex() }
        return true
    }

    func client(_ profile:ServiceProfile) -> PersonalGPT {
        var next = injected ? api : PersonalGPT(vault:DeviceKey(libraryRoot:root,scope:profile.scope))
        next.profile=profile
        return next
    }
    func hasKey(_ profile:ServiceProfile) -> Bool {
        if profile.scope == state.profile.scope { return configured }
        return (try? client(profile).vault.read()) != nil
    }
    func configure(_ profile:ServiceProfile,key:String,model:String) throws {
        guard !readingSources,!runningBatch,jobs.isEmpty,waiting==nil else { throw ThinkingError("Finish or pause processing first.") }
        try profile.validate()
        let text = key.trimmingCharacters(in:.whitespacesAndNewlines)
        let name = model.trimmingCharacters(in:.whitespacesAndNewlines)
        try PersonalGPT.validate(model:name)
        let next=client(profile)
        if !text.isEmpty { try PersonalGPT.validateKey(text);try next.vault.replace(text) }
        let ready = try next.vault.read() != nil
        let changed=state.profile.scope != profile.scope
        cancelWork()
        guard update({ data in
            data.provider=profile;data.model=name
            if changed || !ready { data.setAutomatic(false);data.analyzeSources=false;data.semanticPreference=false }
            if profile.embedding.isEmpty { data.semanticPreference=false }
        }) else { throw ThinkingError("Could not save provider settings.") }
        api=next;configured=ready;meaningGeneration+=1;connectionNotice=""
        buildIndex()
    }
    func describeSource(_ data:Data) async throws -> String {
        try await api.describe(data)
    }
    func setKey(_ text: String, model: String) throws {
        guard !runningBatch else { throw ThinkingError("Pause bulk analysis before changing the key or model.") }
        let trimmed = text.trimmingCharacters(in:.whitespacesAndNewlines)
        let modelID = model.trimmingCharacters(in:.whitespacesAndNewlines)
        try PersonalGPT.validate(model:modelID)
        if !trimmed.isEmpty {
            try PersonalGPT.validateKey(trimmed)
            try api.vault.replace(trimmed)
            meaningGeneration += 1
            configured = true
        }
        guard configured else { throw ThinkingError("Enter your personal API key.") }
        guard update(reindex:true,{ $0.model = modelID }) else { throw ThinkingError("Check your settings and try again.") }
    }
    func forget() throws {
        cancelWork()
        guard update({ $0.setAutomatic(false) }) else { throw ThinkingError("Could not turn off automatic analysis.") }
        try api.vault.remove()
        configured = false
        connectionNotice = ""
        buildIndex()
    }
    func checkNetwork(profile:ServiceProfile?=nil) async throws { try await client(profile ?? state.profile).checkNetwork() }

    func testConnection(key: String = "", model: String? = nil, checkMeaning: Bool = false, profile:ServiceProfile?=nil) async throws {
        let api=client(profile ?? state.profile)
        let candidate = key.trimmingCharacters(in:.whitespacesAndNewlines)
        if !candidate.isEmpty { try PersonalGPT.validateKey(candidate) }
        let chosen = (model ?? state.model).trimmingCharacters(in:.whitespacesAndNewlines)
        let fiction = NoteInput(id:"probe",date:nil,title:"",text:"My reading project starts with a short story.")
        let override = candidate.isEmpty ? nil : candidate
        _ = try await api.analyze(text:fiction.text,date:nil,model:chosen,testKey:override)
        if checkMeaning {
            do { _ = try await api.embed(fiction,testKey:override) }
            catch {
                throw ThinkingError((api.profile.service == .openAI ? "GPT" : "Text model") + " passed. AI connections failed (" + api.profile.embedding + "). " +
                                    ((error as? ThinkingError)?.errorDescription ?? "Check model access."))
            }
        }
    }
    func automatic(_ enabled: Bool) {
        if !enabled { automaticTask?.cancel(); automaticTask = nil }
        update { $0.setAutomatic(enabled && configured) }
    }
    func resume() {
        active = true
        if !unlocked { reload() }
        buildIndex()
        schedule()
    }
    func cancelWork() {
        batchTask?.cancel()
        batchTask = nil
        if runningBatch {
            runningBatch = false
            stoppingBatch = false
            batchNotice = "Stopped. Check unconfirmed requests before retrying."
            update { $0.batch?.recoverUnconfirmed(); $0.batch?.pauseReason = batchNotice }
            buildIndex()
        }
        revision += 1
        for task in captureWork.values { task.cancel() };captureWork.removeAll()
        automaticTask?.cancel()
        automaticTask = nil
        waiting = nil
    }
    func suspend() {
        active = false
        cancelWork()
        rebuild?.cancel()
    }
    func sync(_ notes: [NoteInput], deadlines: [String: Date] = [:]) {
        self.deadlines = deadlines
        if notes != inputs || index.documents != notes {
            inputs = notes
            buildIndex()
        }
        schedule()
    }
    private func buildIndex() {
        rebuild?.cancel()
        let docs = inputs
        let meaning = meaningEnabled
        var snapshot = state
        snapshot.threads = []
        rebuild = Task {
            let worker = Task.detached(priority:.utility) { ThoughtIndex(docs, state:snapshot,useMeaning:meaning) }
            let built = await withTaskCancellationHandler(operation:{ await worker.value },onCancel:{ worker.cancel() })
            if !Task.isCancelled { index = built }
        }
    }
    func captured(_ id: String) {
        guard configured, state.automatic, let doc = inputs.first(where: { $0.id == id }), !doc.text.isEmpty else { return }
        if update({ $0.queueNewCapture(doc) }) { schedule() }
    }
    private func schedule() {
        guard active, configured, unlocked, state.automatic, !state.pending.isEmpty, automaticTask == nil else { return }
        automaticTask = Task { [weak self] in
            guard let self else { return }
            defer { if !Task.isCancelled { self.automaticTask = nil } }
            while !Task.isCancelled, self.active, self.state.automatic, let pair = self.state.pending.first {
                let id = pair.key
                if let deadline = self.deadlines[id], deadline > Date() {
                    try? await Task.sleep(for:.seconds(max(0,deadline.timeIntervalSinceNow) + 0.15))
                    continue
                }
                // Consume before the network call. A retry after a crash must be explicit.
                guard self.update({ $0.pending.removeValue(forKey:id) }) else { return }
                guard let note = self.inputs.first(where: { $0.id == id }), note.fingerprint == pair.value,
                      self.state.readings[id] == nil,
                      FileManager.default.fileExists(atPath:self.root.appendingPathComponent(id + "/record.json").path)
                else { continue }
                await self.analyze(note)
            }
        }
    }
    func analyze(_ note: NoteInput, refresh:Bool = false, keep:Bool = false) async {
        guard configured, unlocked, (refresh || state.readings[note.id] == nil), !jobs.contains(note.id), inputs.contains(note) else { return }
        let generation = revision
        let permission = meaningEnabled ? meaningGeneration : nil
        jobs.insert(note.id)
        errors.removeValue(forKey:note.id)
        defer { jobs.remove(note.id) }
        do {
            let result = try await api.analyze(text:note.excerpt,date:note.date,model:state.model)
            guard revision == generation, inputs.contains(note), !Task.isCancelled, (refresh || state.readings[note.id] == nil) else { return }
            guard update(reindex:true,{ data in
                let old=data.readings[note.id]
                var reading=Reading(fingerprint:note.fingerprint,thought:result)
                reading.kept=old?.kept ?? keep
                reading.done=old?.done ?? false
                reading.actionDate=old?.actionDate
                reading.dismissed=old?.dismissed ?? false
                data.readings[note.id]=reading
            }) else { return }
            if let permission {
                await connectAfterAnalysis(note,generation:generation,permission:permission)
            }
        } catch {
            if revision == generation { errors[note.id] = error.localizedDescription }
        }
    }
    // Analysis is already committed. The optional second call cannot turn a
    // successful analysis into a failure or trigger a second chat charge.
    private func connectAfterAnalysis(_ doc:NoteInput, generation:Int, permission:Int, batchID:UUID? = nil) async {
        func valid() -> Bool {
            active && !Task.isCancelled && generation == revision && permission == meaningGeneration &&
            meaningEnabled && inputs.contains(doc) && sourceExists(doc.id) &&
            state.readings[doc.id]?.fingerprint == doc.fingerprint &&
            (batchID == nil || state.batch?.id == batchID)
        }
        guard valid(), state.readings[doc.id]?.semantic == nil else { return }
        do {
            let stamp = try await api.embed(doc)
            guard valid() else { return }
            if update(reindex:batchID == nil,{ $0.readings[doc.id]?.semantic = stamp }) { connectionNotice = "" }
        } catch {
            guard valid() else { return }
            let message = Self.connectionFailure(error)
            connectionNotice = message
            if batchID != nil { update { $0.batch?.connectionIssue = message } }
        }
    }

    private static func connectionFailure(_ error:Error) -> String {
        let detail = (error as? ThinkingError)?.errorDescription ?? "Try again later."
        return "AI connections unavailable. Using word matches. " + detail
    }

    func canConnectExisting(_ note:NoteInput) -> Bool {
        guard meaningEnabled, let reading=state.readings[note.id], reading.semantic?.matches(state.profile.vectorSpace) != true,
              state.pending[note.id] == nil, !jobs.contains(note.id),
              (deadlines[note.id] ?? .distantPast) <= Date() else { return false }
        return reading.fingerprint == note.fingerprint && !note.text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty
    }
    @discardableResult func compare(_ connection:NoteConnection) -> Bool {
        guard waiting == nil, canWrite, connection.valid(in:inputs),
              !connection.semantic || (meaningEnabled && connection.pair.allSatisfy { index.meanings.contains($0.id) }),
              state.hiddenComparisons?.contains(connection.key) != true else { return false }
        if let existing=state.threads.first(where: {
            ($0.comparisonByMeaning == true) == connection.semantic && $0.comparisonIDs == connection.pair.map(\.id) && $0.rounds.first?.sources == connection.pair &&
            $0.rounds.count == 1 && $0.rounds.first?.revision == nil
        }) { open(existing); return true }
        var thread = Inquiry(comparisonIDs:connection.pair.map(\.id),comparisonTerm:connection.semantic ? nil : connection.term,comparisonByMeaning:connection.semantic)
        thread.rounds = [Round(question:connection.question,sources:connection.pair)]
        guard update({ $0.threads.insert(thread,at:0) }) else { return false }
        open(thread)
        return true
    }
    func hideConnection(_ connection: NoteConnection, hidden: Bool) {
        update(reindex:true) { data in
            var keys = data.hiddenComparisons ?? []
            if hidden { keys.insert(connection.key) } else { keys.remove(connection.key) }
            data.hiddenComparisons = keys
        }
    }
    func start(_ topic: String? = nil) {
        comparisonNotice = ""
        threadID = nil
        question = ""
        askScope = topic
        tab = .ask
    }
    func open(_ thread: Inquiry) {
        comparisonNotice = ""
        threadID = thread.id
        askScope = thread.topic
        question = ""
        tab = .ask
    }
    func tag(_ raw: String, note: String) {
        let label = String(raw.trimmingCharacters(in:.whitespacesAndNewlines).prefix(40))
        let key = ThoughtIndex.key(label)
        guard !key.isEmpty, !state.tags[note,default:[]].contains(where:{ ThoughtIndex.key($0) == key }) else { return }
        update(reindex:true) { $0.tags[note,default:[]].append(label) }
    }
    func rule(_ topic: LivingTopic, _ change: (inout TopicRule)->Void) {
        update(reindex:true) { change(&$0.rules[topic.id, default:TopicRule()]) }
    }
    func ask(_ text: String, adding note: NoteInput? = nil, recent: Bool = false) {
        let q = text.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !q.isEmpty, waiting == nil else { return }
        guard q.count <= 1200 else { issue = "Keep this question under 1,200 characters."; return }
        var thread = current ?? Inquiry(topic:askScope)
        if let note, thread.included?.contains(note.id) != true {
            thread.included = (thread.included ?? []) + [note.id]
        }
        var sources = index.search(q, in:thread, adding:note?.id, current:inputs)
        if recent && thread.topic == nil && thread.comparisonIDs == nil {
            sources = inputs.lazy.filter { !$0.text.isEmpty }.prefix(5).map {
                Evidence(id:$0.id,title:$0.title,passage:String($0.text.prefix(640)),date:$0.date)
            }
        }
        if let note, !sources.contains(where:{ $0.id == note.id }) {
            sources.insert(Evidence(id:note.id,title:note.title,passage:String(note.text.prefix(640)),date:note.date),at:0)
            sources = Array(sources.prefix(5))
        }
        thread.rounds.append(Round(question:q,sources:sources))
        if update({ data in
            data.threads.removeAll { $0.id == thread.id }
            data.threads.insert(thread,at:0)
        }) { open(thread) }
    }
    func includeEvidence(_ note: NoteInput, alsoTag: Bool = false) {
        guard let previous = current?.rounds.last else { return }
        if alsoTag, let scope = askScope { tag(scope,note:note.id) }
        ask(previous.question,adding:note)
    }
    func searchBeyondComparison() {
        guard waiting == nil, var thread=current, let pair=thread.comparisonIDs else { return }
        let previous = thread.rounds.flatMap(\.sources)
        let question: String
        var fresh: [Evidence] = []
        if thread.comparisonByMeaning == true {
            guard meaningEnabled else {
                comparisonNotice = "AI connections are off. Use Search all notes to search by words."
                return
            }
            fresh = index.meanings.more(like:thread.rounds.first?.sources ?? [],excluding:previous,in:inputs)
            guard !fresh.isEmpty else {
                comparisonNotice = "No more related passages. Analyze more notes or add evidence."
                return
            }
            question = "What other notes explore a similar idea?"
        } else {
            guard let term=thread.comparisonTerm,!term.isEmpty else { return }
            let used=Set(previous.map(\.id))
            var seen=Set(previous.map { $0.passage.lowercased() })
            for note in inputs where !used.contains(note.id) && note.text.localizedCaseInsensitiveContains(term) {
                guard let source=NoteConnection.quote(note,term), seen.insert(source.passage.lowercased()).inserted else { continue }
                fresh.append(source)
                if fresh.count == 3 { break }
            }
            guard !fresh.isEmpty else {
                comparisonNotice = "No new passages for “\(term)”. Try adding evidence."
                return
            }
            question = "What else have I written about “\(term)”?"
        }
        let original=thread.rounds.first?.sources.filter { source in
            pair.contains(source.id) && inputs.contains { $0.id==source.id && $0.text.contains(source.passage) }
        } ?? []
        thread.included=Array(Set((thread.included ?? []) + fresh.map(\.id))).sorted()
        thread.rounds.append(Round(question:question,sources:fresh + original))
        guard update({ data in
            data.threads.removeAll { $0.id == thread.id }
            data.threads.insert(thread,at:0)
        }) else { return }
        open(thread)
    }
    func searchAllNotes() {
        comparisonNotice = ""
        if let id = threadID, let i = state.threads.firstIndex(where:{ $0.id == id }) {
            guard update({ $0.threads[i].topic = nil; $0.threads[i].comparisonIDs = nil; $0.threads[i].comparisonTerm = nil; $0.threads[i].comparisonByMeaning = nil }) else { return }
        }
        askScope = nil
    }
    func deleteThread(_ id: UUID) {
        if update({ $0.threads.removeAll { $0.id == id } }), threadID == id { start() }
    }
    func keep(_ round: Round) {
        guard let id = threadID, let i = state.threads.firstIndex(where:{ $0.id == id }),
              let j = state.threads[i].rounds.firstIndex(where:{ $0.id == round.id }) else { return }
        update { $0.threads[i].rounds[j].saved.toggle() }
    }
    func previous(for round: Round) -> String {
        guard let rounds = current?.rounds, let i = rounds.firstIndex(where:{ $0.id == round.id }), i > 0 else { return "" }
        let prior = rounds[i-1]
        return String((prior.question + "\n" + prior.answer).prefix(1500))
    }
    func refine(_ round: Round, selected: Set<String>, includePrevious: Bool) async throws {
        guard let thread = current, waiting == nil, configured else { throw ThinkingError("Check Settings first.") }
        let chosen = round.sources.filter { selected.contains($0.id) }
        let prior = includePrevious ? previous(for:round) : ""
        let generation = revision
        waiting = round.id
        defer { if waiting == round.id { waiting = nil } }
        let answer = try await api.refine(question:round.question,previous:prior,selected:chosen,model:state.model)
        guard generation == revision, let i = state.threads.firstIndex(where:{ $0.id == thread.id }),
              let j = state.threads[i].rounds.firstIndex(where:{ $0.id == round.id }) else { throw CancellationError() }
        var edited = round
        edited.revision = answer
        edited.cited = answer.citations.map { chosen[$0-1] }
        if !update({ data in
            if round.saved || round.revision != nil {
                edited.id = UUID()
                edited.saved = false
                edited.time = Date()
                data.threads[i].rounds.append(edited)
            } else {
                data.threads[i].rounds[j] = edited
            }
        }) { throw ThinkingError("Could not save the revision.") }
    }
}

// A batch is scoped to one reviewed snapshot. The new-note opt-in and this command
// are independent. Relaunching, refreshing, and opening the sheet never start work.
extension ThinkingSession {
    func eligibleForBatch(_ note: NoteInput, now: Date = Date()) -> Bool {
        guard state.readings[note.id] == nil, state.pending[note.id] == nil,
              !jobs.contains(note.id), (deadlines[note.id] ?? .distantPast) <= now else { return false }
        let text = note.text.trimmingCharacters(in:.whitespacesAndNewlines)
        if text.isEmpty { return false }
        if text.rangeOfCharacter(from:.whitespacesAndNewlines) == nil,
           let scheme = URL(string:text)?.scheme?.lowercased(), ["http","https"].contains(scheme) { return false }
        return true
    }

    func exclude(_ ids: Set<String>, fromBatch exclude: Bool) {
        guard !runningBatch else { return }
        update(reindex:true) { data in
            var denied = data.excludedFromBatch ?? []
            if exclude { denied.formUnion(ids) } else { denied.subtract(ids) }
            data.excludedFromBatch = denied
        }
    }

    @discardableResult func beginBatch(_ reviewed: [NoteInput], keep: Bool, connectExisting: Bool = false) -> Bool {
        guard active, configured, unlocked, !runningBatch, !readingSources, state.batch == nil else { return false }
        let current = Dictionary(inputs.map { ($0.id,$0) }, uniquingKeysWith:{ first,_ in first })
        var seen = Set<String>()
        let entries = reviewed.compactMap { note -> HistoryBatch.Entry? in
            guard state.excludedFromBatch?.contains(note.id) != true, seen.insert(note.id).inserted, current[note.id] == note else { return nil }
            let only = connectExisting && canConnectExisting(note)
            guard only || eligibleForBatch(note) else { return nil }
            var entry = HistoryBatch.Entry(note)
            entry.connectionOnly = only
            return entry
        }
        guard !entries.isEmpty else {
            batchNotice = "These notes are no longer eligible. Review the current list."
            return false
        }
        let new = HistoryBatch(model:state.model,keep:keep,entries:entries,serviceScope:state.profile.scope,withConnections:meaningEnabled)
        guard update({ $0.batch = new }) else { return false }
        continueBatch()
        return true
    }

    func clearBatch() {
        guard !runningBatch else { return }
        if update({ $0.batch = nil }) { batchNotice = "" }
    }

    func pauseBatch(background: Bool = false) {
        guard runningBatch else { return }
        stoppingBatch = true
        batchNotice = background ? "Paused because you left Jianxiang." : "Paused by you. Completed notes are saved."
        update { $0.batch?.pauseReason = batchNotice }
    }

    func continueBatch(retryFailures: Bool = false) {
        guard active, configured, unlocked, !runningBatch, !readingSources, var batch = state.batch else { return }
        guard batch.model == state.model, (batch.serviceScope ?? "") == state.profile.scope else {
            batchNotice = "The model changed. Restore \(batch.model) or start a new selection."
            return
        }
        let positions = batch.entries.indices.filter {
            batch.entries[$0].status == (retryFailures ? .failed : .queued)
        }
        guard !positions.isEmpty else { return }
        if retryFailures {
            for i in positions {
                batch.entries[i].status = .queued
                batch.entries[i].reason = nil
            }
            guard update({ $0.batch = batch }) else { return }
        }
        if batch.pauseReason != nil && !update({ $0.batch?.pauseReason = nil }) { return }
        if batch.connectionIssue != nil && !update({ $0.batch?.connectionIssue=nil }) { return }
        let generation = revision
        let id = batch.id
        batchNotice = ""
        stoppingBatch = false
        runningBatch = true
        batchTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.revision == generation, self.state.batch?.id == id {
                    self.batchTask = nil
                    self.runningBatch = false
                    if self.state.batch?.hasWork == false { self.batchNotice = "" }
                    if self.state.batch?.pauseReason != self.batchNotice && !self.batchNotice.isEmpty {
                        self.update { $0.batch?.pauseReason = self.batchNotice }
                    }
                    self.stoppingBatch = false
                    self.buildIndex()
                }
            }
            var badReplies = 0
            for position in positions {
                guard !Task.isCancelled, self.active, !self.stoppingBatch,
                      self.revision == generation, self.state.batch?.id == id else { break }
                let result = await self.processEntry(position, generation:generation)
                switch result {
                case .finished: badReplies = 0
                case .invalid:
                    badReplies += 1
                    if badReplies >= 3 {
                        self.batchNotice = "Three incomplete replies. Check the model before continuing."
                        return
                    }
                case .stop: return
                }
                if position != positions.last { await Task.yield() }
            }
        }
    }

    private enum BatchResult { case finished, invalid, stop }

    private func mark(_ i: Int, _ status: HistoryBatch.Status, _ reason: String? = nil,
                      reading: Reading? = nil) -> Bool {
        guard let batch = state.batch, batch.entries.indices.contains(i) else { return false }
        let noteID = batch.entries[i].id
        let saved = update { data in
            data.batch?.entries[i].status = status
            data.batch?.entries[i].reason = reason
            if let reading { data.readings[noteID] = reading }
        }
        if !saved { batchNotice = "Storage unavailable. Analysis stopped. Check free space and reopen the app." }
        return saved
    }

    private func sourceExists(_ id: String) -> Bool {
        guard UUID(uuidString:id) != nil else { return false }
        return FileManager.default.fileExists(atPath:root.appendingPathComponent(id + "/record.json").path)
    }

    private func processEntry(_ i: Int, generation: Int) async -> BatchResult {
        guard let batch = state.batch, configured, unlocked, batch.model == state.model else { return .stop }
        let entry = batch.entries[i]
        let key = entry.id
        let only = entry.connectionOnly == true
        if only && (!meaningEnabled || batch.withConnections != true || batch.connectionIssue != nil) {
            batchNotice = batch.connectionIssue ?? "Enable AI connections in Settings to resume."
            return .stop
        }
        guard let doc = inputs.first(where:{ $0.id == key }), entry.matches(doc),
              state.excludedFromBatch?.contains(key) != true,
              (only ? canConnectExisting(doc) : eligibleForBatch(doc)), sourceExists(key) else {
            return mark(i,.skipped,"Changed, unavailable or already processed.") ? .finished : .stop
        }
        // Persist the in-flight marker before the request and the result + status
        // in a single atomic write. A crash cannot silently bill the same note twice.
        guard mark(i,.sending) else { return .stop }
        jobs.insert(key)
        errors.removeValue(forKey:key)
        defer { jobs.remove(key) }
        do {
            if only {
                let stamp = try await api.embed(doc)
                guard !Task.isCancelled, generation == revision, state.batch?.id == batch.id else { return .stop }
                guard inputs.contains(doc), sourceExists(key), var existing=state.readings[key],
                      existing.fingerprint == entry.hash else {
                    return mark(i,.skipped,"The original changed. No connection was saved.") ? .finished : .stop
                }
                existing.semantic = stamp
                connectionNotice = ""
                return mark(i,.done,reading:existing) ? .finished : .stop
            }
            let thought = try await api.analyze(text:doc.excerpt,date:doc.date,model:batch.model)
            guard !Task.isCancelled, revision == generation, state.batch?.id == batch.id else { return .stop }
            guard inputs.contains(doc), sourceExists(key), state.readings[key] == nil else {
                return mark(i,.skipped,"The original changed. No result was saved.") ? .finished : .stop
            }
            let reading = Reading(fingerprint:entry.hash,thought:thought,kept:batch.keep)
            guard mark(i,.done,reading:reading) else { return .stop }
            if batch.withConnections == true && meaningEnabled && !stoppingBatch && batch.connectionIssue == nil {
                await connectAfterAnalysis(doc,generation:generation,permission:meaningGeneration,batchID:batch.id)
            }
            return .finished
        } catch {
            guard !Task.isCancelled, revision == generation, state.batch?.id == batch.id else { return .stop }
            let message = only ? Self.connectionFailure(error) : ((error as? ThinkingError)?.errorDescription ?? "Request failed. Check your connection.")
            errors[key] = message
            guard mark(i,.failed,message) else { return .stop }
            if only || (error as? ThinkingError)?.pauseBatch != false {
                batchNotice = message
                return .stop
            }
            return .invalid
        }
    }
}
