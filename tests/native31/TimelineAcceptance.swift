import Foundation

// Exercise the real on-disk queue and search engine in two independent temporary stores.
// There is no app process, device, network access, default library or UI session.
@main
enum TimelineAcceptance {
    static func main() throws {
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: parent) }
        let a = try LocalStore(root: parent.appendingPathComponent("A"))
        let b = try LocalStore(root: parent.appendingPathComponent("B"))
        var checks = 0
        func expect(_ condition: Bool, _ name: String) throws {
            guard condition else { throw LocalFailure("Failed: " + name) }
            checks += 1
        }
        func add(_ text: String, _ store: LocalStore, id: String = UUID().uuidString.lowercased()) throws -> LocalRecord {
            let part = ItemPart(id: UUID().uuidString.lowercased(),kind:"text",position:0,text:text)
            return try store.item([ItemPartDraft(part: part,file:nil)],source:"Offline test",id:id)
        }

        let samples: [(String, TimelineKind)] = [
            ("\u{300A}Distant Peaks\u{300B}", .reading), ("\u{300A}Distant Peaks\u{300B} and \u{300A}Distant Peaks\u{300B}", .reading),
            ("\u{300A}Distant Peaks\u{300B} and \u{300A}Still Water\u{300B}", .pending), ("\u{60F3}\u{6CD5}\u{FF1A}Read it again", .idea), ("Idea: new sketch", .idea),
            ("\u{8BA1}\u{5212}\u{FF1A}Discuss on Wednesday", .plan), ("PLAN: Sunday", .plan), ("https://example.org", .reference),
            ("See https://example.org for context", .pending), ("Tomorrow", .pending), ("\u{300A}\u{300B}", .pending)
        ]
        for (sample,kind) in samples {
            try expect(TimelineFact(raw:sample).category == kind, "category " + sample)
        }
        try expect(TimelineFact(raw:"",candidates:["Distant Peaks"]).book == "Distant Peaks", "OCR title")
        try expect(TimelineFact(raw:"",candidates:["Still Water","Distant Peaks"]).book == nil, "multiple candidates")
        try expect(TimelineFact(raw:"\u{300A}Still Water\u{300B}",ocr:"\u{300A}Distant Peaks\u{300B}").category == .pending, "raw and OCR conflict")
        try expect(TimelineFact(raw:"",file:"photo.png").category == .reference, "attachment")
        try expect(TimelineFact(raw:String(repeating:"x",count:90)).summary.count == 40, "summary cap")

        let raw = "  Freedom in \u{300A}Distant Peaks\u{300B}, keep all spaces.\nSecond paragraph.  "
        let first = try add(raw,a)
        let same = try add("Read \u{300A}Distant Peaks\u{300B} yesterday",a)
        let ambiguous = try add("\u{300A}Distant Peaks\u{300B} and \u{300A}Still Water\u{300B}",a)
        let hint = try add("Discuss freedom and order",a)
        let unrelated = try add("Freedom and \u{300A}Still Water\u{300B}",a)
        _ = try add("\u{300A}Distant Peaks\u{300B}",b,id:first.id)
        let foreign = try add("\u{300A}Distant Peaks\u{300B}",b)
        let original = try a.itemCommit(first)
        let fact = TimelineFact(first, store:a)
        try expect(fact.summary == "Freedom in \u{300A}Distant Peaks\u{300B}", "first meaningful clause")
        var current = try TimelineState.read(a,first.id)
        var racing = current
        try a.acknowledge(hint,"commit")
        let links = try TimelineState.nearby(a,first.id,fact,current)
        try expect(links.filter { $0.relation == "exact" }.map(\.id) == [same.id], "unique title only")
        try expect(!links.contains { $0.id == ambiguous.id && $0.relation == "exact" }, "ambiguous title")
        try expect(!links.contains { $0.id == foreign.id || $0.id == unrelated.id }, "scope and unrelated books")
        guard let weak = links.first(where: { $0.id == hint.id && $0.relation == "suggested" }) else {
            throw LocalFailure("missing phrase suggestion")
        }
        current.assign(weak,"link")
        current.starred = true
        current.assign(.idea)
        try current.save(a,first.id)
        let change = try current.requestChanges(revision: 0)
        try expect(change["category"] as? String == "idea", "category wire value")
        let target = change["target"] as? [String:String]
        try expect(target?["kind"] == "items" && target?["id"] == hint.id && target?["action"] == "link", "association payload")
        let response = Data(#"{"category":"reading","manual":true,"summary":"Title","reason":"Book","revision":2,"related":[]}"#.utf8)
        let reply = try JSONDecoder().decode(TimelineReply.self,from:response)
        var otherDevice = TimelineState()
        otherDevice.synced = reply
        try expect(!otherDevice.resolved(links).contains { $0.id == hint.id }, "remote hidden link stays hidden")
        try expect(otherDevice.resolved(links).contains { $0.id == same.id }, "offline originals remain available")
        if let offline = links.first(where: { $0.id == same.id }) {
            otherDevice.assign(offline,"hide")
            try expect(!otherDevice.dirty && !otherDevice.resolved(links).contains { $0.id == same.id }, "device-only target")
        }
        try expect(current.conflicts(with: reply), "do not overwrite remote edits")
        var previous = current
        previous.synced = reply
        try expect(!previous.conflicts(with: reply), "same revision")
        try expect(previous.category(fact) == .idea, "pending manual edit wins until resolved")
        let persisted = try TimelineState.read(a,first.id)
        try expect(persisted.starred && persisted.category(fact) == .idea, "manual and starred persist")
        try expect(persisted.resolved(links).contains { $0.id == hint.id && $0.relation == "confirmed" }, "confirm")
        try expect(try TimelineState.read(b,first.id).manual == nil, "no cross-store edit")
        try expect(try !TimelineState.read(b,first.id).starred, "no cross-store star")
        var rejected = false
        do { try racing.save(a,first.id) } catch { rejected = true }
        try expect(rejected, "stale writer")
        let rows = try LocalSearch.search(a, query:"Idea")
        try expect(rows.contains { $0.id == first.id && $0.starred && $0.category == .idea }, "search category")
        try expect(try LocalSearch.search(a, query:"Second paragraph").first?.id == first.id, "verbatim searchable")
        current.assign(weak,"hide")
        try expect(!current.resolved(links).contains { $0.id == hint.id }, "hide")
        current.assign(weak,nil)
        current.assign(nil)
        try current.save(a,first.id)
        try expect(current.resolved(links).contains { $0.id == hint.id && $0.relation == "suggested" }, "undo link")
        try expect(current.category(fact) == .reading, "undo category")
        let reset = try current.requestChanges(revision: 3)
        try expect(reset["category"] is NSNull, "undo restores automatic category")
        try expect((reset["target"] as? [String:String])?["action"] == "reset", "undo restores automatic link")
        try expect(reset["revision"] as? Int == 3, "revision on reset")
        try expect(JSONSerialization.isValidJSONObject(reset), "valid edit JSON")
        try expect(TimelineFact(raw:"Idea: North shore, take the scenic route").summary == "North shore", "strip classifier from headline")
        try expect(try a.itemCommit(first).operationId == original.operationId, "same queue operation")
        try expect(try a.itemManifest(first).first?.text == raw && a.pending(first), "original bytes intact")
        try expect(try a.records().count == 5 && b.records().count == 2, "sidecars do not enter queue")
        do { _ = try TimelineState.read(a,"../bad"); rejected = false } catch { rejected = true }
        try expect(rejected, "traversal")
        print("NATIVE_TIMELINE_OK \(checks) checks")
    }
}
