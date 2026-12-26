import Foundation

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
        try check(mixed.otherMatches(for:mixed.match("Repeat in both scans")!).map(\.partID) == [b.id],"Same quote in two images can reach either")
        try check(RecallQuery.locate("琥珀航标",in:"琥珀\n航标") != nil,"Chinese OCR line break")
        try check(mixed.match("first scan")?.partID == a.id,"First of two images")
        try check(mixed.match("only.\n\nRepeat") == nil,"Parts never form a false quotation")
        try check(mixed.match("cafe")?.matched == "Café","Original spelling preserved")
        try check(mixed.match("Café compass")?.matched == "Café\ncompass","OCR line wrap preserved")
        try check(mixed.coverage?.contains("12,000") == true && mixed.coverage?.contains("Partial") == true,"Both extraction and analysis limits")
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
        var changed=copy
        changed.pages[a.id] = changed.pages[b.id]
        changed.pages[b.id] = SourcePage("","Updated copy","Image text")
        try changed.save(record,in:store,replacing:copy)
        try check(row(record).locate(found) == nil,"Stale quote cannot change source")
        try check(try original == Data(contentsOf:manifest),"Manifest unchanged")
        try check(try Data(contentsOf:image) == Data(contentsOf:mixed.sources[1].url),"Original image unchanged")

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
        try check(web.match("Amber Beacon")?.label == "Confirmed import","Confirmed article label")
        let api=PersonalGPT(vault:OfflineVault(),transport:{ _ in fatalError("Unexpected model request") })
        let mind=ThinkingSession(root:store.root,api:api)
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
        try check(!web.note.excerpt.contains("Amber Beacon"), "Search never expands analysis")
        let earlier = NoteInput(id:"older",date:nil,title:"",text:"Amber Beacon lights the northern approach.")
        let later = "We could photograph the Amber Beacon tomorrow."
        let suggestion=RelatedPassage.find(for:later,notes:[earlier])
        try check(suggestion?.term == "Amber Beacon" && suggestion?.hit.value.contains("northern") == true,"A single attributable draft suggestion")
        try check(RelatedPassage.find(for:later,notes:[web.note])?.hit.partID == files[1].id,"Long-tail related article")
        try check(RelatedPassage.find(for:later,excluding:"older",notes:[earlier]) == nil,"Self suppressed")
        try check(RelatedPassage.find(for:earlier.text,notes:[earlier]) == nil,"Duplicate suppressed")
        try check(RelatedPassage.find(for:later,excluding:"new",notes:[earlier],hiddenPairs:["new/older"]) == nil,"Hidden pair suppressed")
        try check(RelatedPassage.find(for:"https://example.org/amber-beacon",notes:[earlier]) == nil,"Link-only draft suppressed")
        try check(RelatedPassage.find(for:"Another meeting today",notes:[earlier]) == nil,"No forced suggestion")
        print("RECALL_OK",count)
    }
}
