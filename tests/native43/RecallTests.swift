import Foundation
import CoreGraphics

private final class OfflineVault: PersonalKeyStore {
    func read() throws -> String? { nil }
    func replace(_ input:String) throws { fatalError("Unexpected credential write") }
    func remove() throws { fatalError("Unexpected credential removal") }
}

@main enum RecallTests {
    @MainActor static func main() async throws {
        let store = try LocalStore.open()
        precondition(store.root.path.hasPrefix(ProcessInfo.processInfo.environment["JX_ACCEPT_CONTAINER"]!))
        var count = 0
        func check(_ condition:Bool, _ label:String) throws {
            guard condition else { throw LocalFailure("Check failed: " + label) }
            count += 1
            print("PASS",label)
            fflush(stdout)
        }
        let marker = "琥珀航标"
        let long = String(repeating:"a ",count:6100) + marker
        let plain = NoteInput(id:"long",date:nil,title:"A page", text:long)
        let decoy = NoteInput(id:"decoy",date:nil,title:"",text:"如何使用铅笔？")
        let index = ThoughtIndex([decoy,plain])
        for q in [marker,marker+"如何使用",marker+"怎么用？","关于琥珀航标的笔记","请解释“琥珀航标”可以做什么？"] {
            let found = index.search(q,in:Inquiry()).first
            try check(found?.id == plain.id && found?.passage.hasSuffix(marker) == true,"Long text · " + q)
        }
        try check(index.search("  ",in:Inquiry()).isEmpty, "Blank queries are ignored")
        try check(index.search(marker,in:Inquiry(topic:"unrelated")).isEmpty,"Topic boundary")
        try check(plain.excerpt.count == 12000 && !plain.excerpt.contains(marker),"Analysis input is still capped")
        let image = URL(fileURLWithPath:CommandLine.arguments[1])
        let text = ItemPart(id:ShareImport.newPartID(),kind:"text",position:0,text:"Coastal survey · 🪶")
        func photo(_ n:Int) -> ItemPart {
            ItemPart(id:ShareImport.newPartID(),kind:"image",position:n,filename:"scan-\(n).png",mime:"image/png")
        }
        let a=photo(1), b=photo(2)
        let record = try ShareImport.save([.init(part:text,file:nil),.init(part:a,file:image),.init(part:b,file:image)],note:"",store:store)
        func row(_ r:LocalRecord) -> LibraryRow { LibraryRow(record:r,store:store) }
        let manifest = store.file(record,"commit.json")
        let original = try Data(contentsOf:manifest)
        var copy = SourceCopy()
        copy.setOrder(row(record).sources)
        copy.pages[a.id] = SourcePage("", "Repeat in both scans. First scan only.", "Image text")
        copy.pages[b.id] = SourcePage("", "Repeat in both scans. 👩🏽‍🔬 Café\ncompass along the coast. " + long, "Image text", clipped:true)
        try copy.save(record,in:store)
        let mixed = row(record)
        try check(mixed.note.text == mixed.originalText + "\n\n" + mixed.copy.text,"Unchanged combined note")
        try check(mixed.match(marker)?.partID == b.id && mixed.match("scan-2")?.partID == b.id,"Correct image by OCR or filename")
        let passage = LocalSearchField(label:"text",value:"End of another sentence. Look for the amber light.\nhttps://example.org",partID:nil)
        try check(RecallQuery("amber").hit(in:[passage])?.value == "Look for the amber light.","Readable snippet without broken words or the next URL")
        try check(mixed.match("Coastal survey")?.partID == text.id,"Original text part")
        let sharedHit = mixed.match("Repeat in both scans")!
        let inspection = NoteInspection(noteID:record.id,in:[mixed],part:a.id,hit:sharedHit)!
        try check(inspection.passage?.field.partID == a.id && inspection.detailPart == a.id
                  && inspection.others.map(\.passage.field.partID) == [b.id],"Same quote in two images can reach either")
        try check(NoteInspection(noteID:record.id,in:[],part:a.id,hit:sharedHit) == nil,
                  "A removed note cannot restore Library actions from its old hit")
        try check(NoteInspection(noteID:record.id,in:[mixed])?.row.id == record.id,
                  "A current note still opens directly without a search hit")
        try check(RecallQuery.locate("琥珀航标",in:"琥珀\n航标") != nil,"Chinese OCR line break")
        try check(mixed.match("first scan")?.partID == a.id,"First of two images")
        try check(mixed.match("only.\n\nRepeat") == nil,"Parts never form a false quotation")
        try check(mixed.match("cafe")?.matched == "Café","Original spelling preserved")
        try check(mixed.match("Café compass")?.matched == "Café\ncompass","OCR line wrap preserved")
        try check(mixed.sourceCoverage?.contains("Partial extraction") == true
                  && mixed.sourceCoverage?.contains("12,000") == false
                  && mixed.noteAnalysisLimit?.contains("AI note analysis uses the first 12,000 characters") == true,
                  "Extraction coverage and note analysis limit stay separate")
        let wrapped = mixed.match("Café compass")!
        let wrappedField = mixed.locate(wrapped)!
        let context = wrappedField.contextRange(for:wrapped)!
        try check((wrappedField.value as NSString).substring(with:context) == "Café\ncompass",
                  "Saved context highlights the verbatim match at its UTF-16 offset")
        try check(mixed.locate(wrapped)?.partID == b.id
                  && mixed.sources[1].url.isFileURL && mixed.sources[1].livePageURL == nil,
                  "Image text points to its local attachment")
        let onlyText = LocalSearchField(label:"Added text",value:"Entire short extract",partID:nil)
        try check(onlyText.contextRange(for:onlyText) == nil, "No extra reader for an entire saved field")
        let repeating = LocalSearchField(label:"Saved text",value:"ababa",partID:nil)
        try check(repeating.uniqueRange(of:"aba") == nil, "Overlapping repetitions cannot choose a highlight")
        let repeatedWord = LocalSearchField(label:"Saved text",value:"Start. Beacon and Beacon. End.",partID:nil)
        let uniqueQuote = LocalSearchField(label:"Saved text",value:"Beacon and Beacon.",partID:nil,matched:"Beacon")
        let quoteRange = repeatedWord.contextRange(for:uniqueQuote)!
        try check((repeatedWord.value as NSString).substring(with:quoteRange) == uniqueQuote.value,
                  "A unique saved quote with repeated words highlights the whole quote")
        let found = ThoughtIndex([mixed.note]).search(marker+"如何使用",in:Inquiry()).first!
        try check(found.partID == b.id && mixed.locate(found)?.partID == b.id, "Ask opens the same image")
        try check(found.passage.count <= 640 && mixed.copy.pages[b.id]!.body.contains(found.passage),"Verbatim passage in send budget")
        let snapshot = try JSONDecoder().decode(Evidence.self,from:JSONEncoder().encode(found))
        try check(snapshot == found && row(record).locate(snapshot)?.partID == b.id,"Reopen new quotation")
        let old = try JSONDecoder().decode(Evidence.self,from:Data("""
            {"id":"\(record.id)","title":"old","passage":"First scan only."}
            """.utf8))
        try check(mixed.locate(old)?.partID == a.id, "Unambiguous 4.2 quotation")
        let ambiguous = Evidence(id:record.id,title:"old",passage:"Repeat in both scans.",date:nil)
        try check(mixed.locate(ambiguous) == nil,"Ambiguous history cannot jump to the wrong scan")
        try check(NoteInspection(noteID:record.id,in:[mixed],evidence:old)?.detailPart == a.id
                  && NoteInspection(noteID:record.id,in:[mixed],evidence:ambiguous)?.detailPart == nil,
                  "Note details honor unique and ambiguous legacy evidence")
        let partialIdentity = Evidence(id:record.id,title:"old",passage:found.passage,date:nil,partID:b.id)
        var failed=copy
        failed.errors[b.id] = "Synthetic extraction failure"
        try failed.save(record,in:store,replacing:copy)
        try check(row(record).coverage?.contains("Check failed sources") == true
                  && row(record).locate(found)?.partID == b.id,"Failed refresh keeps verified saved context and a warning")
        let resultRow = row(record).forSearchResult()
        try check(resultRow.coverage?.contains("Check failed sources") == true
                  && resultRow.coverage?.contains("Partial extraction") == true
                  && resultRow.coverage?.contains("12,000") == false && resultRow.noteAnalysisLimit != nil,
                  "Search results retain extraction warnings and reserve the AI limit for details")
        var changed=failed
        changed.pages[a.id] = changed.pages[b.id]
        changed.pages[b.id] = SourcePage("","Updated copy","Image text")
        try changed.save(record,in:store,replacing:failed)
        try check(row(record).locate(found) == nil,"Stale quote cannot change source")
        try check(row(record).locate(partialIdentity) == nil,"Old evidence with a part ID keeps that source boundary")
        try check(row(record).locate(wrapped) == nil,"A stale Library hit cannot change attachments")
        let stale = NoteInspection(noteID:record.id,in:[row(record)],part:b.id,hit:wrapped)!
        try check(stale.passage == nil && stale.detailPart == nil && stale.others.isEmpty,
                  "An expired hit cannot borrow the same text from another attachment")

        var repeated = changed
        let duplicateLines = "Harbor bell\nHarbor bell"
        repeated.pages[a.id] = SourcePage("",duplicateLines,"Image text")
        repeated.pages[b.id] = SourcePage("","Harbor bell\nOnly the second scan has this context.","Image text")
        try repeated.save(record,in:store,replacing:changed)
        let twoScans = row(record)
        let bell = twoScans.match("Harbor bell")!
        let repeatedInspection = NoteInspection(noteID:record.id,in:[twoScans],part:a.id,hit:bell)!
        try check(bell.partID == a.id && bell.value == "Harbor bell"
                  && repeatedInspection.passage?.repeated == true && repeatedInspection.passage?.range == nil
                  && repeatedInspection.detailPart == nil,
                  "Repeated first scan offers no guessed passage or detail highlight")
        let first = repeatedInspection.passage!
        try check(first.file?.id == a.id && first.file?.url == twoScans.sources[0].url
                  && first.file?.kind == "Image" && first.field.value == duplicateLines,
                  "Repeated image text keeps the correct original and unpositioned saved text")
        try check(repeatedInspection.others.map(\.passage.field.partID) == [b.id],
                  "The inspector still offers the uniquely matched second scan")
        let second = repeatedInspection.others[0]
        let secondRange = second.passage.range!
        try check(second.hit.partID == b.id && second.passage.file?.id == b.id && !second.passage.repeated
                  && (second.passage.field.value as NSString).substring(with:secondRange) == "Harbor bell"
                  && second.passage.field.value.contains("Only the second scan"),
                  "The second card opens its own saved text at the verified words")
        let priorBell = bell.evidence(in:twoScans.note)
        let historic = NoteInspection(noteID:record.id,in:[twoScans],evidence:priorBell)!
        try check(twoScans.locate(priorBell) == nil && historic.passage == nil && historic.detailPart == nil,
                  "An old Ask quote never inherits the current Library fallback")
        let wrongPart = NoteInspection(noteID:record.id,in:[twoScans],part:b.id,hit:bell)!
        let wrongLabel = LocalSearchField(label:"PDF",value:bell.value,partID:a.id,matched:bell.matched)
        let wrongField = NoteInspection(noteID:record.id,in:[twoScans],part:a.id,hit:wrongLabel)!
        try check(wrongPart.passage == nil && wrongPart.others.isEmpty && wrongField.passage == nil
                  && wrongField.others.isEmpty, "Conflicting part or field cannot open either file")
        var bothRepeated = repeated
        bothRepeated.pages[b.id] = SourcePage("",duplicateLines,"Image text")
        try bothRepeated.save(record,in:store,replacing:repeated)
        let noPosition = NoteInspection(noteID:record.id,in:[row(record)],part:a.id,hit:bell)!
        try check(noPosition.passage?.file?.id == a.id && noPosition.passage?.range == nil
                  && noPosition.others.isEmpty && noPosition.detailPart == nil,
                  "Two repeated extracts cannot create a false second destination")
        var ambiguousCopy = bothRepeated
        ambiguousCopy.pages[a.id] = SourcePage("",duplicateLines,"Added text")
        ambiguousCopy.additions = [a.id:duplicateLines]
        try ambiguousCopy.save(record,in:store,replacing:bothRepeated)
        let ambiguousRow = row(record)
        let ambiguousHit = ambiguousRow.match("Harbor bell")!
        let unresolved = NoteInspection(noteID:record.id,in:[ambiguousRow],part:a.id,hit:ambiguousHit)!
        try check(ambiguousHit.label == "Added text" && unresolved.passage == nil && unresolved.detailPart == nil,
                  "Two matching fields with the same label and part cannot choose an original")
        try check(try original == Data(contentsOf:manifest),"Manifest unchanged")
        try check(try Data(contentsOf:image) == Data(contentsOf:mixed.sources[1].url),"Original image unchanged")

        let pdfURL = store.root.appendingPathComponent("repeated.pdf")
        var box = CGRect(x:0,y:0,width:200,height:200)
        let pdf = CGContext(pdfURL as CFURL,mediaBox:&box,nil)!
        pdf.beginPDFPage(nil)
        pdf.endPDFPage()
        pdf.closePDF()
        let doc = ItemPart(id:ShareImport.newPartID(),kind:"pdf",position:0,filename:"repeated.pdf",mime:"application/pdf")
        let document = try ShareImport.save([.init(part:doc,file:pdfURL)],note:"",store:store)
        var pdfCopy = SourceCopy()
        pdfCopy.setOrder(row(document).sources)
        pdfCopy.pages[doc.id] = SourcePage("","朝花夕拾\n朝花夕拾","PDF")
        try pdfCopy.save(document,in:store)
        let pdfRow = row(document)
        let pdfHit = pdfRow.match("朝花夕拾")!
        let pdfInspection = NoteInspection(noteID:document.id,in:[pdfRow],part:doc.id,hit:pdfHit)!
        try check(pdfInspection.passage?.file?.kind == "PDF" && pdfInspection.passage?.file?.id == doc.id
                  && pdfInspection.passage?.repeated == true && pdfInspection.passage?.range == nil
                  && pdfInspection.detailPart == nil, "Repeated Chinese excerpt permits its PDF without a position")
        try FileManager.default.moveItem(at:pdfRow.sources[0].url,to:store.root.appendingPathComponent("unavailable.pdf"))
        let missing = NoteInspection(noteID:document.id,in:[row(document)],part:doc.id,hit:pdfHit)!
        try check(missing.passage == nil && missing.detailPart == nil,
                  "Missing original disables the repeated-source fallback")

        var draft=PhoneDraft()
        draft.edit("Field log\nhttps://example.org/harbor\nhttps://example.org/dunes\nhttps://example.org/unread")
        let links = try draft.commit(to:store)
        let files = row(links).linkFiles
        try check(files.count == 3,"Mixed web note")
        var pages=SourceCopy()
        pages.setOrder(files)
        pages.additions=[files[0].id:"Lightkeeper's route ends at the pier."]
        pages.pages[files[1].id]=SourcePage("Dunes",String(repeating:"Sand. ",count:2400)+"Use the Amber Beacon at sunset.","Article")
        pages.confirmed=[files[1].id]
        pages.supplement="Old general comment"
        try pages.save(links,in:store)
        let web=row(links)
        try check(web.match("lightkeeper")?.partID == files[0].id,"Per-source manual addition")
        try check(web.match("general comment")?.partID == nil,"Whole-note addition stays unassigned")
        try check(web.unread && web.sourceLabel.contains("2 of 3"),"Unread source remains visible")
        try check(web.forSearchResult().coverage?.contains("Partly read") == true
                  && web.forSearchResult().coverage?.contains("12,000") == false,
                  "Unread parts remain visible on long web search results")
        try check(web.match("Amber Beacon")?.label == "Confirmed import","Confirmed article label")
        let api=PersonalGPT(vault:OfflineVault(),transport:{ _ in fatalError("Unexpected model request") })
        let mind=ThinkingSession(root:store.root,api:api)
        try check(!mind.configured,"Synthetic library starts without AI credentials")
        mind.sync([web.note])
        mind.ask("What did I write about Amber Beacon?")
        try check(mind.current?.rounds.last?.sources.first?.partID == files[1].id, "Fresh text searchable during background indexing")
        mind.start()
        for _ in 0..<100 where mind.index.documents.isEmpty { try await Task.sleep(for:.milliseconds(20)) }
        for question in ["What did I write about Amber Beacon?","How do I use the Amber Beacon?", "Find my notes about Amber Beacon", "Tell me about “Amber Beacon”"] {
            mind.start()
            mind.ask(question)
            let hit=mind.current?.rounds.last?.sources.first
            try check(hit?.partID == files[1].id && hit?.passage.hasSuffix("at sunset.") == true,"Ask · " + question)
            try check(web.match(question)?.partID == files[1].id,"Library agrees · " + question)
        }
        let reloaded = try ThoughtState.read(store.root).threads.first!.rounds.last!.sources.first!
        try check(web.locate(reloaded)?.partID == files[1].id && files[1].url.path == "/dunes","Link destination survives reopen")
        try check(web.locate(reloaded)?.value.hasSuffix("at sunset.") == true
                  && files[1].livePageURL?.absoluteString == "https://example.org/dunes",
                  "Saved quote and live URL are independently available")
        try check(SourceFile(id:"malformed",url:URL(string:"file:///tmp/example")!,kind:"Link").livePageURL == nil,
                  "A local URL is never presented as a live page")
        try check(!web.note.excerpt.contains("Amber Beacon"), "Search never expands analysis")
        let localRound = mind.current!.rounds.last!
        let blocked = await refineRequiresSetup(mind,round:localRound)
        try check(blocked, "Ask refinement requires configured AI")
        mind.keep(localRound)
        try check(mind.current?.rounds.last?.saved == true && mind.current?.rounds.last?.revision == nil,
                  "Ask can retain local evidence without generating an answer")

        var updated = pages
        updated.pages[files[1].id] = SourcePage("Dunes", "This edition describes a different route.", "Article")
        updated.pages[files[2].id] = pages.pages[files[1].id]
        try updated.save(links,in:store,replacing:pages)
        let updatedWeb = row(links)
        try check(updatedWeb.locate(reloaded) == nil && reloaded.passage.contains("at sunset."),
                  "A changed web copy leaves the old Ask excerpt readable and unlocated")
        try check(NoteInspection(noteID:web.id,in:[web],evidence:reloaded)?.detailPart == files[1].id
                  && NoteInspection(noteID:web.id,in:[updatedWeb],evidence:reloaded)?.detailPart == nil,
                  "Ask note details recheck the current link after a refresh")
        try check(NoteInspection(noteID:web.id,in:[mixed],evidence:reloaded) == nil,
                  "A removed Ask note cannot resurrect old web or attachment actions")
        let refreshed = updated
        let repeatedText = reloaded.passage + "\n" + reloaded.passage
        updated.pages[files[1].id] = SourcePage("",repeatedText,"Article")
        try updated.save(links,in:store,replacing:refreshed)
        try check(row(links).locate(reloaded) == nil, "Repeated copies in the same web field cannot choose a location")
        let currentWeb = row(links)
        let currentHit = currentWeb.match("Amber Beacon")!
        let savedWeb = NoteInspection(noteID:links.id,in:[currentWeb],part:files[1].id,hit:currentHit)!
        try check(savedWeb.passage?.repeated == true && savedWeb.passage?.range == nil
                  && savedWeb.passage?.field.value == repeatedText && savedWeb.detailPart == nil,
                  "Current repeated web text is readable without jumping to an occurrence")

        var timeline = try TimelineState.read(store,links.id)
        timeline.starred = true
        timeline.assign(.pending)
        try timeline.save(store,links.id)
        try Data(#"{"version":1,"digest":"fixture","collections":["Field work"],"annotations":[]}"#.utf8)
            .write(to:store.file(links,"remote-metadata.json"))
        let starred = row(links)
        var selection = LibrarySelection(query:"  \(String(repeating:"遥远的海岸 🌊 ",count:25))  ",
                                         knowledge:true,starsOnly:true,pendingOnly:true,media:.link,
                                         date:.week,collection:"Field work",classification:"Reference")
        try check(selection.activeQuery.hasPrefix("遥远的海岸 🌊") && selection.activeQuery.count > 100
                  && starred.match(selection.activeQuery) == nil,"Long mixed-language query stays intact and can yield no matches")
        var filtersOnly = selection
        try check(filtersOnly.hasFilters && filtersOnly.noMatches(resultCount:0) && !filtersOnly.noMatches(resultCount:1),
                  "An active query distinguishes no matches from a nonempty result")
        filtersOnly.clearFilters()
        try check(filtersOnly.query == selection.query && filtersOnly.knowledge && !filtersOnly.hasFilters
                  && filtersOnly.noMatches(resultCount:0) && filtersOnly.includes(mixed,category:nil,since:nil),
                  "Clear filters preserves the verbatim query and view, then hides itself")
        let blank = LibrarySelection(query:"  \n ")
        try check(!blank.noMatches(resultCount:0) && !blank.hasFilters
                  && LibrarySelection(classification:"Idea").hasFilters && LibrarySelection(starsOnly:true).hasFilters,
                  "Empty library differs from no matches and category or star alone activates filters")
        selection.clearSearch()
        try check(selection.query.isEmpty && selection.knowledge && selection.starsOnly && selection.pendingOnly
                  && selection.media == .link && selection.date == .week && selection.collection == "Field work"
                  && selection.classification == "Reference",
                  "Clear search preserves Notes/Knowledge and every filter")
        try check(selection.includes(starred,category:"Reference",since:selection.date.since)
                  && !selection.includes(starred,category:"Idea",since:selection.date.since)
                  && !selection.includes(mixed,category:"Reference",since:selection.date.since),
                  "The remaining Library filters still limit results after clearing")
        selection.knowledge = false
        selection.query = "Field log"
        selection.clearSearch()
        try check(!selection.knowledge && selection.activeQuery.isEmpty && selection.starsOnly,
                  "Clear search also preserves Notes mode")
        let earlier = NoteInput(id:"older",date:nil,title:"",text:"Amber Beacon lights the northern approach.")
        let later = "We could photograph the Amber Beacon tomorrow."
        var workingDraft = PhoneDraft()
        workingDraft.edit(later + "\n草稿 🪶")
        try workingDraft.persist(in:store)
        let suggestion=RelatedPassage.find(for:later,notes:[earlier])
        try check(suggestion?.term == "Amber Beacon" && suggestion?.hit.value.contains("northern") == true,"A single attributable draft suggestion")
        try check(RelatedPassage.find(for:later,notes:[web.note])?.hit.partID == files[1].id,"Long-tail related article")
        try check(try PhoneDraft.read(from:store) == workingDraft,"Related lookup leaves the saved draft verbatim")
        try check(RelatedPassage.find(for:later,excluding:"older",notes:[earlier]) == nil,"Self suppressed")
        try check(RelatedPassage.find(for:earlier.text,notes:[earlier]) == nil,"Duplicate suppressed")
        try check(RelatedPassage.find(for:later,excluding:"new",notes:[earlier],hiddenPairs:["new/older"]) == nil,"Hidden pair suppressed")
        try check(RelatedPassage.find(for:"https://example.org/amber-beacon",notes:[earlier]) == nil,"Link-only draft suppressed")
        try check(RelatedPassage.find(for:"Another meeting today",notes:[earlier]) == nil,"No forced suggestion")
        print("RECALL_OK",count)
    }

    @MainActor private static func refineRequiresSetup(_ mind:ThinkingSession,round:Round) async -> Bool {
        do {
            try await mind.refine(round,selected:Set(round.sources.map(\.id)),includePrevious:false)
            return false
        } catch let error as ThinkingError {
            return error.localizedDescription == "Check Settings first."
        } catch {
            return false
        }
    }
}
