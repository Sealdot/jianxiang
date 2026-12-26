import Foundation

extension ThinkingSession {
    func pauseSources() {
        guard readingSources else { return }
        sourceGeneration=UUID()
        sourceWork?.cancel()
        sourceWork=nil
        readingSources=false
        if singleRun != nil { singleRun?.interrupt() } else { update { $0.sourceRun?.interrupt() } }
        sourceProgress="Paused. Completed notes are saved."
    }

    func addSourceText(_ text: String, to row: LibraryRow, store: LocalStore, sourceID: String? = nil) throws {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canWrite, !readingSources, !runningBatch, !value.isEmpty, value.count <= SourcePage.limit,
              !jobs.contains(row.id), captureWork[row.id] == nil else {
            throw ThinkingError("Wait for processing to finish or check the text length.")
        }
        let current = LibraryRow(record: row.record, store: store)
        let missing = current.sources.filter(current.needsReading)
        let id = sourceID ?? (current.sources.count == 1 ? current.sources.first?.id : missing.count == 1 ? missing.first?.id : nil)
        guard let file = current.sources.first(where: { $0.id == id }) else {
            throw ThinkingError("Choose the link or attachment this text belongs to.")
        }
        guard current.copy.loadIssue == nil, current.addition(for: file) == row.addition(for: file),
              row.sources.contains(where: { $0.id == file.id && $0.url == file.url }) else {
            throw ThinkingError("Saved text changed or is unavailable. Reopen the note.")
        }
        var copy = current.copy
        copy.setOrder(current.sources)
        if current.sources.count == 1 && copy.additions?[file.id] == nil {
            copy.supplement = value
        } else {
            if copy.additions == nil { copy.additions = [:] }
            copy.additions?[file.id] = value
        }
        copy.errors[file.id] = nil
        copy.problems?[file.id] = nil
        copy.manual?.remove(file.id)
        copy.completedParts = (copy.completedParts ?? []).union([file.id])
        if copy.errors.isEmpty { copy.connectionFailure = false }
        try copy.save(row.record, in: store, replacing: current.savedCopy)
        reconcileImport(LibraryRow(record: row.record, store: store))
    }

    // A preview belongs to one original URL, including in multi-link notes.
    // Keep all other successful parts and all unrelated errors intact.
    func importArticle(_ page:SourcePage, url:URL, file:SourceFile, row:LibraryRow, store:LocalStore) throws -> LibraryRow {
        guard !readingSources,!runningBatch,canWrite,!jobs.contains(row.id),captureWork[row.id]==nil,
              state.pending[row.id]==nil,notes.contains(where:{$0.id==row.id}),
              WeChatPage.matches(url,original:file.url),
              ["WeChat article","WeChat text post","WeChat photo caption"].contains(page.kind) else {
            throw ThinkingError("Check the original link or wait for processing to finish.")
        }
        let current=LibraryRow(record:row.record,store:store)
        guard current.linkFiles.contains(where:{$0.id==file.id && $0.url==file.url}),
              current.copy.pages[file.id] == row.copy.pages[file.id],
              current.copy.loadIssue == nil, current.addition(for: file) == nil else { throw ThinkingError("Note changed. Reopen the article.") }
        var copy=current.copy
        _ = try WeChatPage.page(title:page.title,body:page.body,kind:page.kind)
        copy.setOrder(current.sources)
        copy.pages[file.id]=page
        copy.confirmed=(copy.confirmed ?? []).union([file.id])
        copy.completedParts=(copy.completedParts ?? []).union([file.id])
        copy.errors[file.id]=nil
        copy.problems?[file.id]=nil
        copy.manual?.remove(file.id)
        if copy.errors.isEmpty { copy.connectionFailure=false }
        try copy.save(current.record, in: store, replacing: current.savedCopy)
        let updated=LibraryRow(record:current.record,store:store)
        reconcileImport(updated)
        return updated
    }

    private func reconcileImport(_ updated:LibraryRow) {
        let copy=updated.copy
        replaceInput(updated.note)
        func resolve(_ run:inout SourceRun?) {
            guard run?.failures[updated.id] != nil else { return }
            guard let saved = run else { return }
            let scope = saved.targets(in: updated)
            if let warning = saved.issue(in: updated) {
                run?.ready[updated.id] = nil
                run?.failures[updated.id] = warning
                if scope.contains(where: { copy.manual?.contains($0.id) == true }) {
                    run?.manual.insert(updated.id)
                } else { run?.manual.remove(updated.id) }
            } else if run?.analyzed == true && state.readings[updated.id]?.fingerprint != updated.note.fingerprint {
                run?.manual.remove(updated.id)
                run?.ready[updated.id]=updated.note.fingerprint
                run?.failures[updated.id]="Imported. Ready for analysis."
            } else { run?.resolved(updated.id) }
        }
        resolve(&singleRun)
        if state.sourceRun?.failures[updated.id] != nil { update { resolve(&$0.sourceRun) } }
    }

    private func persist(_ run:SourceRun,single:Bool) -> Bool {
        if single { singleRun=run;return true }
        return update { $0.sourceRun=run }
    }
    // Reading a URL discloses its address to that site. Uploading pixels and
    // sending text are two separate choices. Never replay an interrupted call.
    @discardableResult
    func startSources(_ rows:[LibraryRow],store:LocalStore,analyze:Bool,vision:Bool,keep:Bool,
                      retry:Bool=false,resume:Bool=false,single:Bool=false,force:Bool=false,linksOnly:Bool=false,localOnly:Bool=false,reader:SourceReader=SourceReader(),
                      refresh:@escaping ()->Void) -> Bool {
        guard !readingSources,!runningBatch,canWrite,!rows.isEmpty,
              (!analyze || configured),(!vision || (canSeeImages && analyze)) else { return false }
        var seen=Set<String>()
        let selected=rows.filter { row in
            seen.insert(row.id).inserted && (single || state.excludedFromBatch?.contains(row.id) != true)
                && (!linksOnly || row.canProcessLinks) && (!localOnly || !row.localFiles.isEmpty)
        }
        var run=SourceRun(remaining:selected.map(\.id),analyzed:analyze,vision:vision,keep:keep,service:state.profile.scope,model:state.model)
        run.linksOnly=linksOnly
        run.localOnly=localOnly
        run.analyzedIDs=[]
        run.force=force
        run.embedding=meaningEnabled ? state.profile.embedding : ""
        run.visionID=vision ? state.profile.vision : ""
        if retry || resume {
            guard let saved=single ? singleRun : state.sourceRun else { return false }
            run=saved
            if run.analyzed && (!configured || run.service != state.profile.scope || run.model != state.model || run.embedding != (meaningEnabled ? state.profile.embedding : "") || (run.vision && (!canSeeImages || run.visionID != state.profile.vision))) {
                sourceProgress="Provider or model changed. Make a new selection."
                return false
            }
            if retry {
                guard run.remaining.isEmpty else { return false }
                run.remaining=run.retryable
                for id in run.remaining { run.failures[id]=nil }
            }
        }
        guard !(run.linksOnly==true && (run.vision || run.localOnly==true)) else { return false }
        guard !run.remaining.isEmpty,persist(run,single:single) else { return false }
        if !single { singleRun=nil }
        readingSources=true
        let token=UUID()
        sourceGeneration=token
        let snapshot=Dictionary(rows.map { ($0.id,$0) },uniquingKeysWith:{ first,_ in first })
        sourceWork=Task {
            defer {
                if token==sourceGeneration {
                    self.readingSources=false
                    self.sourceWork=nil
                    refresh()
                }
            }
            var networkFailures=0
            while !run.remaining.isEmpty && token==sourceGeneration && !Task.isCancelled {
                let id=run.remaining.removeFirst()
                run.reading=id
                guard self.persist(run,single:single) else { break }
                self.sourceProgress="Reading \(run.completed+run.failures.count+1) of \(run.total)"
                var stop=false
                do {
                    guard let row=snapshot[id],!row.sources.isEmpty,
                          (single || self.state.excludedFromBatch?.contains(id) != true),
                          !self.jobs.contains(id),self.state.pending[id]==nil,self.captureWork[id]==nil,
                          (store.undoDeadline(row.record) ?? .distantPast)<=Date(),
                          self.notes.contains(where:{ $0.id==id }) else {
                        throw ThinkingError("Not available or still saving. Try again after the undo period.",pauseBatch:false)
                    }
                    let updated:LibraryRow
                    if let hash=run.ready[id] {
                        updated=LibraryRow(record:row.record,store:store)
                        guard updated.note.fingerprint==hash else { throw ThinkingError("Content changed. Review it in a new selection.",pauseBatch:false) }
                    } else {
                        updated=try await self.read(row,store:store,vision:run.vision,reader:reader,localOnly:run.localOnly==true,retry:retry,linksOnly:run.linksOnly==true)
                    }
                    if updated.copy.connectionFailure==true { networkFailures+=1 } else { networkFailures=0 }
                    if run.targets(in: updated).contains(where: { updated.copy.manual?.contains($0.id) == true }) { run.manual.insert(id) }
                    if networkFailures>=2 { stop=true }
                    try Task.checkCancellation()
                    if let warning=run.issue(in: updated) { throw ThinkingError(warning,pauseBatch:false) }
                    guard !updated.copy.text.isEmpty else { throw ThinkingError("Add text first.",pauseBatch:false) }
                    if run.linksOnly==true && !updated.hasSavedLink {
                        throw ThinkingError("No link text available.",pauseBatch:false)
                    }
                    if run.analyzed && (run.force || self.state.readings[id]?.fingerprint != updated.note.fingerprint) {
                        run.ready[id]=updated.note.fingerprint
                        guard self.persist(run,single:single) else { break }
                        self.sourceProgress="Analyzing \(run.completed+run.failures.count+1) of \(run.total)"
                        await self.analyze(updated.note,refresh:true,keep:run.keep)
                        try Task.checkCancellation()
                        if let error=self.errors[id] {
                            throw ThinkingError(error,pauseBatch:!error.contains("incomplete"))
                        }
                        guard self.state.readings[id]?.fingerprint==updated.note.fingerprint else {
                            throw ThinkingError("Analysis was not saved. Check available space.")
                        }
                        run.analyzedIDs?.insert(id)
                    }
                    run.ready[id]=nil
                    if single && self.state.sourceRun?.failures[id] != nil { self.reconcileImport(updated) }
                    if run.successes==nil { run.successes=[] }
                    run.successes?.append(id)
                    run.completed+=1
                } catch {
                    guard token==self.sourceGeneration,!Task.isCancelled else { return }
                    run.failures[id]=error.localizedDescription
                    stop=stop || (error as? ThinkingError)?.pauseBatch==true
                }
                guard token==self.sourceGeneration,!Task.isCancelled else { return }
                run.reading=nil
                guard self.persist(run,single:single) else { break }
                if stop { break }
            }
            if token==self.sourceGeneration {
                self.sourceProgress=run.remaining.isEmpty ? "Finished" :
                    (networkFailures>=2 ? "Two connections failed. Check your network before continuing." : "Paused. Review the issue before continuing.")
            }
        }
        return true
    }

    private func read(_ row:LibraryRow,store:LocalStore,vision:Bool,reader:SourceReader,
                      localOnly:Bool=false,retry:Bool=false,linksOnly:Bool=false) async throws -> LibraryRow {
        var reader=reader
        if vision { reader.describe={ data in try await self.describeSource(data) } }
        let current = LibraryRow(record: row.record, store: store)
        var copy = current.copy
        if let issue = copy.loadIssue { throw ThinkingError(issue, pauseBatch: false) }
        copy.setOrder(current.sources)
        var fatal:ThinkingError?
        copy.connectionFailure=false
        if copy.completedParts==nil { copy.completedParts=[] }
        if copy.problems==nil { copy.problems=[:] }
        if copy.manual==nil { copy.manual=[] }
        let targets = (linksOnly ? [] : current.localFiles) + (localOnly ? [] : current.refreshableLinks)
        for file in targets {
            try Task.checkCancellation()
            if current.addition(for: file) != nil || copy.confirmed?.contains(file.id)==true { continue }
            if retry && (copy.manual?.contains(file.id)==true || copy.problems?[file.id] == .unavailable) { continue }
            if retry && copy.completedParts?.contains(file.id)==true && copy.pages[file.id] != nil { continue }
            copy.completedParts?.remove(file.id)
            copy.manual?.remove(file.id)
            copy.problems?[file.id]=nil
            do {
                let page=try await reader.extract(file)
                guard !page.body.isEmpty else { throw ThinkingError("No readable content.") }
                copy.pages[file.id]=page
                copy.completedParts?.insert(file.id)
                copy.errors[file.id]=nil
            } catch {
                try Task.checkCancellation()
                if let problem=error as? MissingSourceText {
                    copy.manual?.insert(file.id)
                    copy.problems?[file.id]=problem.problem
                    copy.errors[file.id]=problem.localizedDescription
                } else if error is BookOCR.Unavailable {
                    // A runtime failure is retryable. Keep the previous text and original.
                    copy.errors[file.id] = error.localizedDescription
                } else if let urlError=error as? URLError {
                    copy.connectionFailure=true
                    copy.errors[file.id]=urlError.code == .timedOut ? "Site timed out. Check your connection." : "Couldn’t reach the site. Check your connection."
                } else {
                    copy.errors[file.id]=(error as? ThinkingError)?.localizedDescription ?? "Could not read the source. Check the connection and retry."
                }
                if vision && file.kind=="Image",let e=error as? ThinkingError,e.pauseBatch { fatal=e;break }
            }
        }
        try Task.checkCancellation()
        try copy.save(row.record, in: store, replacing: current.savedCopy)
        let updated=LibraryRow(record:row.record,store:store)
        replaceInput(updated.note)
        if let fatal { throw fatal }
        return updated
    }

    // Called only from a new Focus save. Settings inherited from 4.1 never
    // authorize a new host, extracted attachment text or an image upload.
    func captureSources(_ row:LibraryRow,store:LocalStore,reader:SourceReader=SourceReader(),refresh:@escaping ()->Void) {
        let allowLinks=state.autoReadLinks==true
        let send=state.analyzeSources==true && configured && state.automatic
        guard allowLinks || row.sources.contains(where:{$0.kind != "Link"}) else {
            // An unread URL or its short comment must never masquerade as an article.
            return
        }
        guard captureWork[row.id]==nil else { return }
        captureWork[row.id]=Task {
            defer { self.captureWork[row.id]=nil }
            if let deadline=store.undoDeadline(row.record),deadline>Date() {
                try? await Task.sleep(for:.seconds(deadline.timeIntervalSinceNow+0.1))
            }
            guard !Task.isCancelled, self.notes.contains(where:{ $0.id==row.id }),
                  FileManager.default.fileExists(atPath:store.file(row.record,"record.json").path) else { return }
            do {
                let updated=try await self.read(row,store:store,vision:false,reader:reader,localOnly:!allowLinks || self.state.autoReadLinks != true)
                guard !Task.isCancelled else { return }
                refresh()
                if send && self.state.analyzeSources==true && self.state.automatic && updated.copy.warning==nil && !updated.unread && !updated.note.text.isEmpty {
                    self.captured(row.id)
                }
            } catch { if !Task.isCancelled { self.issue="Could not save extracted text. Retry from Library." } }
        }
    }
}

private extension SourceRun {
    func targets(in row: LibraryRow) -> [SourceFile] {
        if linksOnly == true { return row.linkFiles }
        if localOnly == true { return row.localFiles }
        return row.sources
    }

    func issue(in row: LibraryRow) -> String? {
        if let issue = row.copy.loadIssue { return issue }
        let scope = targets(in: row)
        if let warning = scope.compactMap({ row.copy.errors[$0.id] }).first { return warning }
        return scope.contains(where: row.needsReading) ? "Some sources still need reading." : nil
    }
}
